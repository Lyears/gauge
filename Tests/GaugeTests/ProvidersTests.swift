import CryptoKit
import Foundation
@testable import GaugeCore
@testable import GaugeProviders
import Testing

@Suite("Providers")
struct ProvidersTests {

    // MARK: - Antigravity Local Hub Discovery & Version Floor

    @Test("AntigravityLocal discovers hub_*.json, enforces lsVersion >= 2.33.0, and deprioritizes Gemini.app")
    func antigravityHubDiscoveryAndVersionFloor() throws {
        let dir = try makeTempDir(prefix: "gauge-hub")
        defer { try? FileManager.default.removeItem(at: dir) }

        func writeHub(_ name: String, json: String, mtimeOffset: TimeInterval) throws {
            let url = dir.appendingPathComponent(name)
            try Data(json.utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(mtimeOffset)],
                ofItemAtPath: url.path
            )
        }

        // Only low version present -> falls back to 2.33.0
        try writeHub("hub_100.json", json: #"{"pid":100,"httpPort":4100,"lsVersion":"2.12.0","csrfToken":"tok-100"}"#, mtimeOffset: -30)
        #expect(AntigravityLocal.computeHubClientVersion(roots: [dir.path]) == "2.33.0")

        // Add newer IDE hub, Gemini.app hub, dead hub, and malformed/non-hub files
        try writeHub("hub_200.json", json: #"{"pid":200,"httpsPort":4200,"lsVersion":"2.41.5","csrfToken":"tok-200"}"#, mtimeOffset: -20)
        try writeHub("hub_300.json", json: #"{"pid":300,"httpPort":4300,"lsVersion":"2.50.0","csrfToken":"tok-300"}"#, mtimeOffset: -5)
        try writeHub("hub_400.json", json: #"{"pid":400,"httpPort":4400,"lsVersion":"9.9.9","csrfToken":""}"#, mtimeOffset: -1) // missing csrf ignored
        try writeHub("other.json", json: #"{"pid":500,"httpPort":4500,"lsVersion":"8.0.0","csrfToken":"x"}"#, mtimeOffset: 0) // non-hub prefix ignored

        #expect(AntigravityLocal.computeHubClientVersion(roots: [dir.path]) == "2.50.0")

        // liveHubs filters dead PIDs (100 dead) and puts Antigravity IDE (200) ahead of Gemini.app (300) despite older mtime
        let live = AntigravityLocal.liveHubs(
            roots: [dir.path],
            isAlive: { $0 == 200 || $0 == 300 },
            pathForPID: { $0 == 300 ? "/Applications/Gemini.app/Contents/MacOS/Gemini" : "/Applications/Antigravity.app/Contents/MacOS/Antigravity" }
        )
        #expect(live.map(\.pid) == [200, 300])
    }

    // MARK: - Antigravity 3-Host Fallback Rules

    @Test("Antigravity 3-host fallback falls back on 503/404, stops immediately on 401/403 (expiredAuth) and 429 (rateLimited)")
    func antigravityThreeHostFallback() async throws {
        let dir = try makeTempDir(prefix: "gauge-ag-hosts")
        defer { try? FileManager.default.removeItem(at: dir) }

        let visitedHosts = LockedArray<String>()
        let modeBox = LockedValue<String>("fallback-to-3")

        let matcher: MockHTTPRegistry.Matcher = { req in
            guard let url = req.url else { return false }
            if url.path.contains("/exa.language_server_pb.LanguageServerService/") { return true }
            let host = url.host?.lowercased() ?? ""
            return host.contains("googleapis.com")
        }

        try await withMockHTTP(matching: matcher, handler: { req in
            let host = req.url.host?.lowercased() ?? ""
            let path = req.url.path
            if path.contains("/exa.language_server_pb.LanguageServerService/") {
                return MockHTTPResponse(statusCode: 503, json: "{}")
            }
            if host == "oauth2.googleapis.com" {
                return MockHTTPResponse(json: #"{"access_token":"ya29.mock","expires_in":3600}"#)
            }
            if host == "www.googleapis.com" && path.contains("userinfo") {
                return MockHTTPResponse(json: #"{"email":"alice@example.com","name":"Alice","picture":""}"#)
            }
            if host.contains("cloudcode-pa") {
                if path.contains("loadCodeAssist") { visitedHosts.append(host) }
                switch modeBox.get() {
                case "fallback-to-3":
                    if host == "daily-cloudcode-pa.googleapis.com" {
                        return MockHTTPResponse(statusCode: 503, json: #"{"error":"unavailable"}"#)
                    }
                    if host == "daily-cloudcode-pa.sandbox.googleapis.com" {
                        return MockHTTPResponse(statusCode: 404, json: #"{"error":"not found"}"#)
                    }
                    if path.contains("loadCodeAssist") {
                        return MockHTTPResponse(json: #"{"cloudaicompanionProject":"p1","paidTier":{"id":"g1-pro-tier"}}"#)
                    }
                    if path.contains("fetchAvailableModels") {
                        return MockHTTPResponse(json: #"{"models":{"models/gemini-2.5-pro":{"displayName":"Gemini 2.5 Pro","quotaInfo":{"remainingFraction":0.75,"resetTime":"2026-12-06T12:00:00Z"}}}}"#)
                    }
                    return MockHTTPResponse(json: #"{"groups":[]}"#)
                case "401":
                    return MockHTTPResponse(statusCode: 401, json: #"{"error":"unauthorized"}"#)
                case "429":
                    return MockHTTPResponse(statusCode: 429, json: #"{"error":"rate limit"}"#)
                default:
                    return MockHTTPResponse(statusCode: 500, json: "{}")
                }
            }
            return MockHTTPResponse(statusCode: 404, json: "{}")
        }) {
            let store = try await makeTestStore(in: dir)
            defer { Task { await store.close() } }
            try await store.set("antigravity_refresh_token", value: "1//0g_slot1")
            let deps = ProviderDeps(store: store)
            let provider = AntigravityProvider()

            // Case A: 503 -> 404 -> 200 succeeds across all 3 Cloud Code hosts
            modeBox.set("fallback-to-3")
            visitedHosts.clear()
            let snaps = try await provider.collect(deps: deps, manual: true)
            #expect(visitedHosts.all == [
                "daily-cloudcode-pa.googleapis.com",
                "daily-cloudcode-pa.sandbox.googleapis.com",
                "cloudcode-pa.googleapis.com",
            ])
            #expect(snaps.first(where: { $0.metric == "gemini_models" })?.remaining == 75)

            // Case B: 401 aborts immediately on host 1 -> ProviderError.expiredAuth (no fallback to host 2/3)
            modeBox.set("401")
            visitedHosts.clear()
            do {
                _ = try await provider.collect(deps: deps, manual: true)
                Issue.record("Expected expiredAuth on 401")
            } catch let err as ProviderError {
                #expect(err.isExpiredAuth)
            }
            #expect(visitedHosts.all == ["daily-cloudcode-pa.googleapis.com"])

            // Case C: 429 aborts immediately on host 1 -> ProviderError.rateLimited (no fallback to host 2/3)
            modeBox.set("429")
            visitedHosts.clear()
            do {
                _ = try await provider.collect(deps: deps, manual: true)
                Issue.record("Expected rateLimited on 429")
            } catch let err as ProviderError {
                #expect(err.isRateLimited)
            }
            #expect(visitedHosts.all == ["daily-cloudcode-pa.googleapis.com"])
        }
    }

    // MARK: - Antigravity Argon Attachment, Family Rules & Multi-Slot Routing

    @Test("Antigravity Argon pool attaches without dragging down primary Gemini quota; poolsStale and familyOf filter noise")
    func antigravityArgonPoolAndFamilyRules() throws {
        let now = Date()
        let future = now.addingTimeInterval(3600)
        let pools = [
            PoolSeries(family: "gemini", label: "5-hour", remaining: 80, reset: future),
            PoolSeries(family: "argon", label: "5-hour", remaining: 10, reset: future),
        ]
        #expect(!AntigravityProvider.poolsStale(pools, now: now))
        #expect(AntigravityProvider.poolsStale([PoolSeries(family: "gemini", label: "5-hour", remaining: 80, reset: now.addingTimeInterval(-300))], now: now))

        let merged = AntigravityProvider.mergeFamilies(models: [], pools: pools, credits: [])
        let gemini = try #require(merged.first { $0.metric == "gemini_models" })
        #expect(gemini.remaining == 80)
        #expect(gemini.status == .ok)
        #expect(gemini.series.count == 2)
        #expect(gemini.series[0].label == "5-hour")
        #expect(gemini.series[1].label == "Argon · 5-hour")
        #expect(gemini.series[1].remaining == 10)

        #expect(AntigravityProvider.familyOf("gemini-2.5-pro") == "gemini")
        #expect(AntigravityProvider.familyOf("claude-sonnet-4") == "claude")
        #expect(AntigravityProvider.familyOf("gpt-5") == "claude")
        #expect(AntigravityProvider.familyOf("chat_20706").isEmpty)
        #expect(AntigravityProvider.familyOf("tab_autocomplete").isEmpty)
        #expect(AntigravityProvider.familyOf("image_gen").isEmpty)
    }

    @Test("Antigravity multi-slot promoteSignIn, adoptSignIn, and staleProviderSlot isolate slots cleanly")
    func antigravityMultiSlotPromoteAdoptAndStale() async throws {
        let dir = try makeTempDir(prefix: "gauge-ag-slots")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)

        // Seed slot 1 OAuth identity for alice@example.com with matching cred fingerprint
        let aliceToken = "1//0g_alice"
        let aliceFP = CryptoHelper.shortFingerprint(aliceToken, AntigravityConstants.clientID, "", "")
        try await store.set(AntigravityConstants.refreshKey(slot: 1), value: aliceToken)
        try await store.set(
            AntigravityConstants.accountKey(slot: 1),
            value: try JSONCoding.encodeString(StoredIdentity(account: QuotaAccount(email: "alice@example.com", name: "Alice"), fp: aliceFP))
        )

        // IDE signs in as bob@example.com -> promoteSignIn moves alice from slot 1 to slot 2!
        await deps.promoteSignIn(ideEmail: "bob@example.com")
        #expect(await store.get(AntigravityConstants.refreshKey(slot: 1)) == nil)
        #expect(await store.get(AntigravityConstants.refreshKey(slot: 2)) == aliceToken)

        // IDE switches back to alice@example.com while slot 1 is empty -> adoptSignIn moves alice back to slot 1!
        await deps.adoptSignIn(ideEmail: "alice@example.com")
        #expect(await store.get(AntigravityConstants.refreshKey(slot: 1)) == aliceToken)
        #expect(await store.get(AntigravityConstants.refreshKey(slot: 2)) == nil)

        // staleProviderSlot isolates slot 1 vs slot 2 snapshots
        try await store.putSnapshots(provider: "antigravity", snapshots: [
            QuotaSnapshot(provider: "antigravity", metric: "gemini_models", label: "Gemini", remaining: 80, total: 100),
            QuotaSnapshot(provider: "antigravity", metric: "gemini_models@2", label: "Gemini", remaining: 60, total: 100),
            QuotaSnapshot(provider: "antigravity", metric: "claude_models@2", label: "Claude", remaining: 50, total: 100),
        ])
        let staleSlot1 = await deps.staleProviderSlot(provider: "antigravity", slot: 1, status: .error)
        #expect(staleSlot1.map(\.metric) == ["gemini_models"])
        #expect(staleSlot1.allSatisfy { $0.status == .error })

        let staleSlot2 = await deps.staleProviderSlot(provider: "antigravity", slot: 2, status: .expiredAuth)
        #expect(Set(staleSlot2.map(\.metric)) == ["gemini_models@2", "claude_models@2"])
        #expect(staleSlot2.allSatisfy { $0.status == .expiredAuth })
    }

    // MARK: - Colab & GoogleFlow (SAPISIDHASH, 401/403 Short-Circuit, hasFreshCredentials)

    @Test("Colab & GoogleFlow compute SAPISIDHASH, short-circuit after 401/403 until cookie rotates, and recover")
    func colabAndFlowAuthShortCircuitAndRecovery() async throws {
        // 1. Verify exact SAPISIDHASH / SAPISID1PHASH / SAPISID3PHASH calculation
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let origin = "https://colab.research.google.com"
        let cookie = "SID=abc; SAPISID=sapi_main; __Secure-1PAPISID=sapi_1p; __Secure-3PAPISID=sapi_3p"
        let authHeader = try GoogleWebSession.sapisidAuth(cookieHeader: cookie, origin: origin, now: fixedDate)

        func sha1Hex(_ s: String) -> String {
            Insecure.SHA1.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let expected = [
            "SAPISIDHASH 1700000000_\(sha1Hex("1700000000 sapi_main \(origin)"))",
            "SAPISID1PHASH 1700000000_\(sha1Hex("1700000000 sapi_1p \(origin)"))",
            "SAPISID3PHASH 1700000000_\(sha1Hex("1700000000 sapi_3p \(origin)"))",
        ].joined(separator: " ")
        #expect(authHeader == expected)

        #expect(throws: ProviderError.self) {
            _ = try GoogleWebSession.sapisidAuth(cookieHeader: "SID=only_sid", origin: origin, now: fixedDate)
        }

        // 2. End-to-end 401 -> fingerprint short-circuit -> cookie rotation -> hasFreshCredentials -> recovery
        let dir = try makeTempDir(prefix: "gauge-web-session")
        defer { try? FileManager.default.removeItem(at: dir) }

        let colabHits = AtomicCounter()
        let flowHits = AtomicCounter()
        let statusCodeBox = LockedValue<Int>(401)

        try await withMockHTTP(handler: { req in
            let host = req.url.host?.lowercased() ?? ""
            if host == "accounts.google.com" {
                return MockHTTPResponse(json: #"["gaia.l.a.r",[["gaia.l.a",1,"Alice","alice@example.com","",null,null,0]]]"#)
            }
            if host == "colab.clients6.google.com" {
                colabHits.increment()
                if statusCodeBox.get() != 200 {
                    return MockHTTPResponse(statusCode: statusCodeBox.get(), json: #"{"error":"expired"}"#)
                }
                return MockHTTPResponse(json: #"[null, 84.5, [[["T4", "A100"]]]]"#)
            }
            if host == "aisandbox-pa.clients6.google.com" {
                flowHits.increment()
                if statusCodeBox.get() != 200 {
                    return MockHTTPResponse(statusCode: statusCodeBox.get(), json: #"{"error":"forbidden"}"#)
                }
                return MockHTTPResponse(json: #"[1000, 620, ["1765100000"]]"#)
            }
            return MockHTTPResponse(statusCode: 404, json: "{}")
        }) {
            let store = try await makeTestStore(in: dir)
            defer { Task { await store.close() } }
            let cookies = MockCookieSource(cookie: "SID=v1; SAPISID=sapi_v1")
            let deps = ProviderDeps(store: store, browserCookies: cookies)
            let colab = ColabProvider()
            let flow = GoogleFlowProvider()

            // First call gets 401 (Colab) / 403 (Flow) -> writes *_auth_state & *_cookie_fp
            statusCodeBox.set(401)
            do {
                _ = try await colab.collect(deps: deps, manual: false)
                Issue.record("Expected Colab expiredAuth")
            } catch let err as ProviderError {
                #expect(err.isExpiredAuth)
            }
            #expect(await store.get("colab_auth_state") == "expired")
            #expect(await store.get("colab_cookie_fp") == CryptoHelper.shortFingerprint("SID=v1; SAPISID=sapi_v1"))
            #expect(colabHits.value == 1)

            statusCodeBox.set(403)
            do {
                _ = try await flow.collect(deps: deps, manual: false)
                Issue.record("Expected Flow expiredAuth")
            } catch let err as ProviderError {
                #expect(err.isExpiredAuth)
            }
            #expect(await store.get("flow_auth_state") == "expired")
            #expect(flowHits.value == 1)

            // Same cookie: hasFreshCredentials == false and non-manual collect short-circuits WITHOUT network calls!
            #expect(await colab.hasFreshCredentials(deps: deps) == false)
            #expect(await flow.hasFreshCredentials(deps: deps) == false)

            _ = try? await colab.collect(deps: deps, manual: false)
            _ = try? await flow.collect(deps: deps, manual: false)
            #expect(colabHits.value == 1, "Colab must short-circuit without HTTP call")
            #expect(flowHits.value == 1, "Flow must short-circuit without HTTP call")

            // Rotate cookie -> hasFreshCredentials becomes true and non-manual collect recovers!
            cookies.setCookie("SID=v2; SAPISID=sapi_v2")
            #expect(await colab.hasFreshCredentials(deps: deps) == true)
            #expect(await flow.hasFreshCredentials(deps: deps) == true)

            statusCodeBox.set(200)
            let colabSnaps = try await colab.collect(deps: deps, manual: false)
            let flowSnaps = try await flow.collect(deps: deps, manual: false)
            #expect(colabHits.value == 2)
            #expect(flowHits.value == 2)
            #expect(await store.get("colab_auth_state") == nil)
            #expect(await store.get("flow_auth_state") == nil)

            let units = try #require(colabSnaps.first { $0.metric == "compute_units" })
            #expect(units.remaining == 84.5)
            #expect(units.account == "alice@example.com")
            #expect(colabSnaps.first { $0.metric == "available_accelerators" }?.note == "T4 · A100")

            let credits = try #require(flowSnaps.first { $0.metric == "flow_credits" })
            #expect(credits.total == 1000)
            #expect(credits.remaining == 620)
            #expect(credits.resetAt == Date(timeIntervalSince1970: 1_765_100_000))
            #expect(credits.account == "alice@example.com")
        }
    }

    // MARK: - CommandCode & OpenDesign (3-Slot, PlanNumber String/Number, Stale Preservation)

    @Test("CommandCode & OpenDesign collect 3 slots, handle string/number PlanNumber, and preserve stale on single-slot failure")
    func commandCodeAndOpenDesignThreeSlotsAndStale() async throws {
        let dir = try makeTempDir(prefix: "gauge-plans")
        defer { try? FileManager.default.removeItem(at: dir) }

        try await withMockHTTP(handler: { req in
            let auth = req.headers["Authorization"] ?? ""
            let host = req.url.host?.lowercased() ?? ""
            let path = req.url.path

            if host == "api.commandcode.ai" {
                switch auth {
                case "Bearer cc_key_1":
                    // Mix numeric strings, numbers, and null to verify PlanNumber compatibility
                    return MockHTTPResponse(json: """
                        {
                          "credits": {"monthlyCredits": "40.5", "purchasedCredits": 9.5},
                          "windowLimits": {
                            "fiveHour": {"used": "25", "cap": 100, "resetAt": "1765100000000"},
                            "weekly": {"used": 10, "cap": "200", "resetAt": null}
                          }
                        }
                        """)
                case "Bearer cc_key_2":
                    return MockHTTPResponse(statusCode: 500, json: #"{"error":"slot 2 boom"}"#)
                case "Bearer cc_key_3":
                    return MockHTTPResponse(json: #"{"windowLimits":{"fiveHour":{"used":0,"cap":50}}}"#)
                default:
                    return MockHTTPResponse(statusCode: 401, json: "{}")
                }
            }

            if host == "amr-api.open-design.ai" {
                if path.hasSuffix("/workspaces/current") {
                    if auth == "Bearer od_key_2" {
                        return MockHTTPResponse(statusCode: 502, json: #"{"error":"slot 2 down"}"#)
                    }
                    return MockHTTPResponse(json: #"{"activeWorkspaceId":"ws-1"}"#)
                }
                if path.hasSuffix("/billing/preflight") {
                    let bal = auth == "Bearer od_key_1" ? #""12.75""# : "30.0"
                    return MockHTTPResponse(json: """
                        {
                          "balanceUsd": \(bal),
                          "codingPlan": {
                            "windows": [
                              {"durationSeconds": "18000", "usedCredits": "20", "limitCredits": 100, "resetsAt": "2026-12-06T12:00:00Z"},
                              {"durationSeconds": 604800, "usedCredits": 50, "limitCredits": "200"}
                            ]
                          }
                        }
                        """)
                }
            }
            return MockHTTPResponse(statusCode: 404, json: "{}")
        }) {
            let store = try await makeTestStore(in: dir)
            defer { Task { await store.close() } }
            let deps = ProviderDeps(store: store)

            // Configure 3 slots for CommandCode + seed pre-existing slot 2 snapshot
            try await store.set("commandcode_api_key", value: "cc_key_1")
            try await store.set("commandcode_api_key_2", value: "cc_key_2")
            try await store.set("commandcode_account_2", value: "Team B")
            try await store.set("commandcode_api_key_3", value: "cc_key_3")
            try await store.set("commandcode_account_3", value: "Team C")
            try await store.putSnapshots(provider: "commandcode", snapshots: [
                QuotaSnapshot(provider: "commandcode", metric: "plan@2", label: "Plan", remaining: 66, total: 100, account: "Team B", status: .ok),
            ])

            let ccSnaps = try await CommandCodeProvider().collect(deps: deps, manual: true)
            let ccPlan1 = try #require(ccSnaps.first { $0.metric == "plan" })
            #expect(ccPlan1.remaining == 75)
            #expect(ccPlan1.series.count == 2)
            #expect(ccSnaps.first { $0.metric == "credits" }?.remaining == 50)
            let ccPlan2 = try #require(ccSnaps.first { $0.metric == "plan@2" })
            #expect(ccPlan2.status == .error)
            #expect(ccPlan2.remaining == 66)
            let ccPlan3 = try #require(ccSnaps.first { $0.metric == "plan@3" })
            #expect(ccPlan3.remaining == 100)
            #expect(ccPlan3.account == "Team C")

            // Configure 3 slots for OpenDesign + seed pre-existing slot 2 snapshot
            try await store.set("opendesign_control_key", value: "od_key_1")
            try await store.set("opendesign_control_key_2", value: "od_key_2")
            try await store.set("opendesign_account_2", value: "Studio B")
            try await store.set("opendesign_control_key_3", value: "od_key_3")
            try await store.set("opendesign_account_3", value: "Studio C")
            try await store.putSnapshots(provider: "opendesign", snapshots: [
                QuotaSnapshot(provider: "opendesign", metric: "plan@2", label: "Design Plan", remaining: 42, total: 100, account: "Studio B", status: .ok),
            ])

            let odSnaps = try await OpenDesignProvider().collect(deps: deps, manual: true)
            let odPlan1 = try #require(odSnaps.first { $0.metric == "plan" })
            #expect(odPlan1.remaining == 75) // min(80% 5-hour, 75% Weekly)
            #expect(odPlan1.series.map(\.label) == ["5-hour", "Weekly"])
            #expect(odSnaps.first { $0.metric == "balance" }?.remaining == 12.75)
            let odPlan2 = try #require(odSnaps.first { $0.metric == "plan@2" })
            #expect(odPlan2.status == .error)
            #expect(odPlan2.remaining == 42)
            let odPlan3 = try #require(odSnaps.first { $0.metric == "plan@3" })
            #expect(odPlan3.account == "Studio C")
            #expect(odSnaps.first { $0.metric == "balance@3" }?.remaining == 30)
        }
    }

    // MARK: - GCP Billing (SQL Injection Rejection & Incremental Accumulation)

    @Test("GCPBillingProvider rejects SQL-injection table names and accumulates incremental BigQuery credits")
    func gcpBillingTableValidationAndAccumulation() async throws {
        let dir = try makeTempDir(prefix: "gauge-gcp-bq")
        defer { try? FileManager.default.removeItem(at: dir) }

        let bqRun = AtomicCounter()

        try await withMockHTTP(handler: { req in
            let host = req.url.host?.lowercased() ?? ""
            if host == "oauth2.googleapis.com" {
                return MockHTTPResponse(json: #"{"access_token":"ya29.gcp","expires_in":3600}"#)
            }
            if host == "bigquery.googleapis.com" {
                let n = bqRun.increment()
                if n == 1 {
                    return MockHTTPResponse(json: #"{"rows":[{"f":[{"v":"50.25"},{"v":"60.50"},{"v":"HKD"}]}]}"#)
                }
                return MockHTTPResponse(json: #"{"rows":[{"f":[{"v":"20.00"},{"v":"25.00"},{"v":"HKD"}]}]}"#)
            }
            return MockHTTPResponse(statusCode: 404, json: "{}")
        }) {
            let store = try await makeTestStore(in: dir)
            defer { Task { await store.close() } }
            try await store.set("gcp_adc_path", value: dir.appendingPathComponent("missing-adc.json").path)
            try await store.set("gcp_project_id", value: "demo-proj")
            try await store.set("gcp_initial_credits", value: "400")
            try await store.set("gcp_refresh_token", value: "1//0g_gcp")
            try await store.set("gcp_client_id", value: "cid")
            try await store.set("gcp_client_secret", value: "csec")
            let deps = ProviderDeps(store: store)
            let billing = GCPBillingProvider()

            // 1. Reject SQL injection patterns before touching BigQuery
            for badTable in [
                "proj.ds.tbl; DROP TABLE users",
                "proj.ds.tbl` UNION SELECT 1",
                "proj.ds.tbl -- comment",
                "proj.ds.tbl$(whoami)",
            ] {
                try await store.set("gcp_billing_table", value: badTable)
                do {
                    _ = try await billing.collect(deps: deps, manual: true)
                    Issue.record("Expected notConfigured rejection for table: \(badTable)")
                } catch let err as ProviderError {
                    #expect(err.isNotConfigured)
                }
            }
            #expect(bqRun.value == 0)

            // 2. Valid table -> incremental accumulation across two runs
            try await store.set("gcp_billing_table", value: "demo-proj.billing_ds.gcp_billing_export_v1_01AB23")
            let first = try await billing.collect(deps: deps, manual: true)
            #expect(first.first { $0.metric == "credits_remaining" }?.remaining == 349.75)
            #expect(first.first { $0.metric == "month_to_date_cost" }?.remaining == 60.50)
            #expect(await store.get("gcp_billing_cursor") != nil)

            let second = try await billing.collect(deps: deps, manual: true)
            #expect(second.first { $0.metric == "credits_remaining" }?.remaining == 329.75)
            #expect(second.first { $0.metric == "month_to_date_cost" }?.remaining == 85.50)
            #expect(bqRun.value == 2)
        }
    }

    // MARK: - GCP Monitoring (PT Midnight Bounds & Request Count Sum)

    @Test("GCPMonitoringProvider calculates America/Los_Angeles PT midnight bounds and sums timeSeries points")
    func gcpMonitoringPTWindowAndAggregation() async throws {
        // 1. PST (winter, UTC-8): 2026-01-15T10:30:00Z -> PT 2026-01-15 02:30:00
        let winter = try #require(JSONCoding.parseRFC3339("2026-01-15T10:30:00Z"))
        let winterBounds = GCPMonitoringProvider.pacificDayBounds(for: winter)
        #expect(winterBounds.start == JSONCoding.parseRFC3339("2026-01-15T08:00:00Z"))
        #expect(winterBounds.nextMidnight == JSONCoding.parseRFC3339("2026-01-16T08:00:00Z"))

        // 2. PDT (summer, UTC-7): 2026-07-15T05:00:00Z -> PT 2026-07-14 22:00:00 (previous PT calendar day!)
        let summer = try #require(JSONCoding.parseRFC3339("2026-07-15T05:00:00Z"))
        let summerBounds = GCPMonitoringProvider.pacificDayBounds(for: summer)
        #expect(summerBounds.start == JSONCoding.parseRFC3339("2026-07-14T07:00:00Z"))
        #expect(summerBounds.nextMidnight == JSONCoding.parseRFC3339("2026-07-15T07:00:00Z"))

        // 3. End-to-end collection sums int64Value & doubleValue points
        let dir = try makeTempDir(prefix: "gauge-gcp-mon")
        defer { try? FileManager.default.removeItem(at: dir) }

        try await withMockHTTP(handler: { req in
            let host = req.url.host?.lowercased() ?? ""
            if host == "oauth2.googleapis.com" {
                return MockHTTPResponse(json: #"{"access_token":"ya29.mon","expires_in":3600}"#)
            }
            if host == "monitoring.googleapis.com" {
                let query = req.url.query ?? ""
                if query.contains("cloudaicompanion.googleapis.com") {
                    return MockHTTPResponse(json: #"{"timeSeries":[{"points":[{"value":{"int64Value":"120"}},{"value":{"int64Value":"30"}}]}]}"#)
                }
                return MockHTTPResponse(json: #"{"timeSeries":[{"points":[{"value":{"doubleValue":7.5}},{"value":{"int64Value":"2"}}]}]}"#)
            }
            return MockHTTPResponse(statusCode: 404, json: "{}")
        }) {
            let store = try await makeTestStore(in: dir)
            defer { Task { await store.close() } }
            try await store.set("gcp_adc_path", value: dir.appendingPathComponent("missing-adc.json").path)
            try await store.set("gcp_project_id", value: "demo-proj")
            try await store.set("gcp_refresh_token", value: "1//0g_gcp")
            try await store.set("gcp_client_id", value: "cid")
            try await store.set("gcp_client_secret", value: "csec")
            let deps = ProviderDeps(store: store)

            let snaps = try await GCPMonitoringProvider().collect(deps: deps, manual: true)
            let cli = try #require(snaps.first { $0.metric == "gemini_cli_requests" })
            #expect(cli.remaining == 150)
            #expect(cli.resetAt != nil)
            let paid = try #require(snaps.first { $0.metric == "paid_api_requests_10m" })
            #expect(paid.remaining == 9.5)
        }
    }
}

// MARK: - Small Thread-Safe Test Boxes

private final class LockedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []
    func append(_ item: Element) { lock.withLock { items.append(item) } }
    func clear() { lock.withLock { items.removeAll() } }
    var all: [Element] { lock.withLock { items } }
}

private final class LockedValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var val: Value
    init(_ initial: Value) { self.val = initial }
    func get() -> Value { lock.withLock { val } }
    func set(_ newValue: Value) { lock.withLock { val = newValue } }
}

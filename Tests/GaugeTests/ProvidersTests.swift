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

    // MARK: - Colab OAuth (/tun/m/ccu-info, XSSI, Notes, 401/403 Token Flush, Validation)

    @Test("ColabProvider parses /tun/m/ccu-info with XSSI prefixes, note variants, warning threshold, and error paths")
    func colabProviderOAuthAndCCUInfo() async throws {
        // 1. Registry exposes only the 4 active providers
        #expect(ProviderRegistry.allProviders().map(\.name) == ["antigravity", "colab", "gcp-billing", "gcp-monitoring"])

        // 2. XSSI prefix stripping & note formatting branches
        #expect(String(decoding: ColabProvider.stripXSSIPrefix(Data(")]}'\r\n{\"a\":1}".utf8)), as: UTF8.self) == "{\"a\":1}")
        #expect(String(decoding: ColabProvider.stripXSSIPrefix(Data(")]}'\n{\"a\":1}".utf8)), as: UTF8.self) == "{\"a\":1}")
        #expect(String(decoding: ColabProvider.stripXSSIPrefix(Data(")]}'{\"a\":1}".utf8)), as: UTF8.self) == "{\"a\":1}")
        #expect(String(decoding: ColabProvider.stripXSSIPrefix(Data("{\"a\":1}".utf8)), as: UTF8.self) == "{\"a\":1}")

        #expect(ColabProvider.formatNote(rateHourly: 1.96, assignmentsCount: 1) == "1.96/hr · 1 active")
        #expect(ColabProvider.formatNote(rateHourly: 2.5, assignmentsCount: 0) == "2.50/hr")
        #expect(ColabProvider.formatNote(rateHourly: nil, assignmentsCount: 3) == "3 active")
        #expect(ColabProvider.formatNote(rateHourly: 0, assignmentsCount: 0) == "")
        #expect(ColabProvider.formatNote(rateHourly: nil, assignmentsCount: nil) == "")

        // 3. End-to-end HTTP collection (headers, endpoint override, XSSI, <=0 warning, 401/403 flush, 429, missing balance)
        let dir = try makeTempDir(prefix: "gauge-colab-oauth")
        defer { try? FileManager.default.removeItem(at: dir) }

        let tokenCalls = AtomicCounter()
        let modeBox = LockedValue<String>("ok-active")
        let lastAgentHeader = LockedValue<String>("")
        let lastAuthHeader = LockedValue<String>("")

        try await withMockHTTP(handler: { req in
            let host = req.url.host?.lowercased() ?? ""
            let path = req.url.path
            if host == "oauth2.googleapis.com" {
                let n = tokenCalls.increment()
                return MockHTTPResponse(json: #"{"access_token":"ya29.colab_\#(n)","expires_in":3600}"#)
            }
            if host == "www.googleapis.com" && path.contains("userinfo") {
                return MockHTTPResponse(json: #"{"email":"colab-user@example.com","name":"Colab User","picture":""}"#)
            }
            if host == "colab.research.google.com" || host == "colab-test.example.org" {
                lastAgentHeader.set(req.headers["X-Colab-Client-Agent"] ?? "")
                lastAuthHeader.set(req.headers["Authorization"] ?? "")
                switch modeBox.get() {
                case "ok-active":
                    return MockHTTPResponse(body: Data(")]}'\n{\"currentBalance\":42.75,\"consumptionRateHourly\":1.96,\"assignmentsCount\":1}".utf8))
                case "zero-balance":
                    return MockHTTPResponse(body: Data(")]}'\r\n{\"currentBalance\":0,\"consumptionRateHourly\":0,\"assignmentsCount\":0}".utf8))
                case "missing-balance":
                    return MockHTTPResponse(body: Data(")]}'\n{\"consumptionRateHourly\":1.5}".utf8))
                case "401":
                    return MockHTTPResponse(statusCode: 401, json: #"{"error":"unauthorized"}"#)
                case "403":
                    return MockHTTPResponse(statusCode: 403, json: #"{"error":"forbidden"}"#)
                case "429":
                    return MockHTTPResponse(statusCode: 429, json: #"{"error":"too many requests"}"#)
                default:
                    return MockHTTPResponse(statusCode: 500, json: #"{"error":"server error"}"#)
                }
            }
            return MockHTTPResponse(statusCode: 404, json: "{}")
        }) {
            let store = try await makeTestStore(in: dir)
            defer { Task { await store.close() } }
            let deps = ProviderDeps(store: store)
            let provider = ColabProvider()

            // Unconfigured before refresh token is saved
            do {
                _ = try await provider.collect(deps: deps, manual: false)
                Issue.record("Expected notConfigured without colab_refresh_token")
            } catch let err as ProviderError {
                #expect(err.isNotConfigured)
            }

            try await store.set(ColabConstants.refreshKey, value: "1//0g_colab_refresh")
            try await store.set("colab_endpoint", value: "https://colab-test.example.org/tun/m/ccu-info?authuser=0")
            #expect(await deps.hasColabSignIn())

            // Active balance with XSSI prefix
            modeBox.set("ok-active")
            let snaps = try await provider.collect(deps: deps, manual: false)
            #expect(lastAgentHeader.get() == "colab-cli")
            #expect(lastAuthHeader.get() == "Bearer ya29.colab_1")
            let snap = try #require(snaps.first)
            #expect(snap.provider == "colab")
            #expect(snap.metric == "compute_units")
            #expect(snap.label == "Compute units")
            #expect(snap.remaining == 42.75)
            #expect(snap.total == 0)
            #expect(snap.unit == "units")
            #expect(snap.note == "1.96/hr · 1 active")
            #expect(snap.account == "colab-user@example.com")
            #expect(snap.status == .ok)
            #expect(tokenCalls.value == 1)

            // Zero balance -> .warning, empty note, reuses cached token
            modeBox.set("zero-balance")
            let zeroSnaps = try await provider.collect(deps: deps, manual: false)
            let zeroSnap = try #require(zeroSnaps.first)
            #expect(zeroSnap.remaining == 0)
            #expect(zeroSnap.note == "")
            #expect(zeroSnap.status == .warning)
            #expect(tokenCalls.value == 1)

            // 401 -> flushes token cache and throws .expiredAuth; next request mints a new token
            modeBox.set("401")
            do {
                _ = try await provider.collect(deps: deps, manual: false)
                Issue.record("Expected expiredAuth on 401")
            } catch let err as ProviderError {
                #expect(err.isExpiredAuth)
            }

            modeBox.set("403")
            do {
                _ = try await provider.collect(deps: deps, manual: false)
                Issue.record("Expected expiredAuth on 403")
            } catch let err as ProviderError {
                #expect(err.isExpiredAuth)
            }
            #expect(tokenCalls.value == 2, "401 must have flushed cached access token before next call")

            // 429 -> .rateLimited (and 403 flushed cache so tokenCalls increments to 3)
            modeBox.set("429")
            do {
                _ = try await provider.collect(deps: deps, manual: false)
                Issue.record("Expected rateLimited on 429")
            } catch let err as ProviderError {
                #expect(err.isRateLimited)
            }
            #expect(tokenCalls.value == 3)

            // Missing currentBalance -> .invalidResponse
            modeBox.set("missing-balance")
            do {
                _ = try await provider.collect(deps: deps, manual: false)
                Issue.record("Expected invalidResponse when currentBalance is missing")
            } catch let err as ProviderError {
                if case .invalidResponse = err { } else { Issue.record("Expected invalidResponse, got \(err)") }
            }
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

import AppKit
import CryptoKit
import Foundation
@testable import GaugeCore
import GaugeUI
import SQLite3
import Testing

@Suite("QuotaEngine, LayoutBuilder & OAuthBroker")
struct EngineLayoutOAuthTests {

    // MARK: - QuotaEngine Unconfigured Idle Suspension

    @Test("QuotaEngine suspends unconfigured providers after first run without spinning or DB churn")
    func engineUnconfiguredIdleSuspension() async throws {
        let dir = try makeTempDir(prefix: "gauge-engine-idle")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("quota.db").path
        let store = try SQLiteStore(path: dbPath, key: makeTestKey())
        try await store.set(ProxyResolver.proxySettingKey, value: "direct")
        defer { Task { await store.close() } }

        let stub = StubProvider(name: "stub", defaultInterval: 0.05) { _, _ in
            throw ProviderError.notConfigured("credentials missing")
        }
        let deps = ProviderDeps(store: store)
        let engine = QuotaEngine(store: store, deps: deps, providers: [stub])

        await engine.start()
        defer { Task { await engine.stop() } }

        // Wait until first run finishes and records .unconfigured
        for _ in 0..<40 {
            if let run = await store.runs().first(where: { $0.provider == "stub" }), run.status == .unconfigured { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let firstRun = try #require(await store.runs().first { $0.provider == "stub" })
        #expect(firstRun.status == .unconfigured)
        #expect(firstRun.nextRun == nil)
        #expect(stub.callCount == 1)

        // Observe SQLite PRAGMA data_version over 250ms (> 5x defaultInterval): must stay completely idle!
        var obs: OpaquePointer?
        #expect(sqlite3_open_v2(dbPath, &obs, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        let ro = try #require(obs)
        defer { sqlite3_close(ro) }
        let vBefore = try RawSQLite.queryInt64(db: ro, sql: "PRAGMA data_version;")
        try await Task.sleep(for: .milliseconds(250))
        let vAfter = try RawSQLite.queryInt64(db: ro, sql: "PRAGMA data_version;")
        #expect(stub.callCount == 1, "Unconfigured provider must remain suspended")
        #expect(vAfter == vBefore, "Suspended provider must not write to SQLite")

        // Once configured, trigger() wakes it immediately
        stub.setHandler { _, _ in
            [QuotaSnapshot(provider: "stub", metric: "m1", label: "M1", remaining: 90, total: 100, status: .ok)]
        }
        await engine.trigger(["stub"])
        for _ in 0..<40 {
            if let run = await store.runs().first(where: { $0.provider == "stub" }), run.status == .ok { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let recovered = try #require(await store.runs().first { $0.provider == "stub" })
        #expect(recovered.status == .ok)
        #expect(stub.callCount >= 2)
    }

    // MARK: - QuotaEngine Backoff Curve & collectWithRetry

    @Test("QuotaEngine backoffDelay matches curve and collectWithRetry retries transient errors once")
    func engineBackoffAndTransientRetry() async throws {
        // 1. Backoff curve checks (base = 300s)
        let base: TimeInterval = 300
        #expect(QuotaEngine.backoffDelay(base: base, failures: 1, error: nil) == base)
        #expect(QuotaEngine.backoffDelay(base: base, failures: 3, error: ProviderError.notConfigured("x")) == base)
        #expect(QuotaEngine.backoffDelay(base: base, failures: 3, error: EngineError.cooldown) == base)

        // expiredAuth -> min(max(base * 6, 3600), max(base, 6 * 3600)) = 3600
        #expect(QuotaEngine.backoffDelay(base: base, failures: 1, error: ProviderError.expiredAuth("401")) == 3600)
        #expect(QuotaEngine.backoffDelay(base: 7200, failures: 1, error: ProviderError.expiredAuth("401")) == 21600)

        // rateLimited -> base * 2, base * 4, base * 8 (capped at max(base, 6h))
        #expect(QuotaEngine.backoffDelay(base: base, failures: 1, error: ProviderError.rateLimited("429")) == 600)
        #expect(QuotaEngine.backoffDelay(base: base, failures: 2, error: ProviderError.rateLimited("429")) == 1200)
        #expect(QuotaEngine.backoffDelay(base: base, failures: 3, error: ProviderError.rateLimited("429")) == 2400)
        #expect(QuotaEngine.backoffDelay(base: base, failures: 8, error: ProviderError.rateLimited("429")) == 2400)
        #expect(QuotaEngine.backoffDelay(base: 5000, failures: 3, error: ProviderError.rateLimited("429")) == 21600)

        // Generic / network errors -> base * 1, base * 2, base * 4, base * 8 (capped at max(base, 2h))
        let netErr = ProviderError.network("connection reset")
        #expect(QuotaEngine.backoffDelay(base: base, failures: 1, error: netErr) == 300)
        #expect(QuotaEngine.backoffDelay(base: base, failures: 2, error: netErr) == 600)
        #expect(QuotaEngine.backoffDelay(base: base, failures: 3, error: netErr) == 1200)
        #expect(QuotaEngine.backoffDelay(base: base, failures: 4, error: netErr) == 2400)
        #expect(QuotaEngine.backoffDelay(base: 2000, failures: 4, error: netErr) == 7200)

        // 2. collectWithRetry: transient network error retried once and succeeds; non-transient expiredAuth NOT retried
        let dir = try makeTempDir(prefix: "gauge-engine-retry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)

        let transientStub = StubProvider(name: "flaky", defaultInterval: 300) { attempt, _ in
            if attempt == 1 { throw ProviderError.network("connection reset by peer") }
            return [QuotaSnapshot(provider: "flaky", metric: "m", label: "M", remaining: 100, total: 100)]
        }
        let authStub = StubProvider(name: "authfail", defaultInterval: 300) { _, _ in
            throw ProviderError.expiredAuth("HTTP 401")
        }

        let engine = QuotaEngine(store: store, deps: deps, providers: [transientStub, authStub])
        let (flakyRun, flakyErr) = await engine.runOnce(name: "flaky", manual: false)
        #expect(flakyErr == nil)
        #expect(flakyRun.status == .ok)
        #expect(transientStub.callCount == 2)

        let (authRun, authErr) = await engine.runOnce(name: "authfail", manual: false)
        #expect((authErr as? ProviderError)?.isExpiredAuth == true)
        #expect(authRun.status == .expiredAuth)
        #expect(authStub.callCount == 1)
    }

    // MARK: - LayoutBuilder & StoredLayout.validated()

    @Test("AppState.updateDisplayLayout applies edits optimistically so rapid consecutive layout toggles never clobber each other")
    @MainActor
    func rapidLayoutEditsDoNotClobber() async throws {
        let dir = try makeTempDir(prefix: "gauge-layout-race")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await makeTestStore(in: dir)
        let deps = ProviderDeps(store: store)
        let engine = QuotaEngine(store: store, deps: deps, providers: [
            StubProvider(name: "antigravity", defaultInterval: 300) { _, _ in [] },
            StubProvider(name: "colab", defaultInterval: 1800) { _, _ in [] },
        ])
        let app = AppState(store: store, deps: deps, engine: engine, oauth: OAuthBroker(store: store, deps: deps, engine: engine))
        await app.start()
        defer { Task { await app.shutdown() } }

        // Wait briefly for initial overview emission with google + colab + gcp groups
        for _ in 0..<20 where app.overview.layout.count < 3 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(app.overview.layout.map(\.id).contains("google"))
        #expect(app.overview.layout.map(\.id).contains("colab"))

        // Fire two back-to-back layout mutations without awaiting the first:
        // First hides "colab", second reads app.overview.layout synchronously and hides "gcp".
        func stored(from groups: [LayoutGroup]) -> StoredLayout {
            StoredLayout(groups: groups.map {
                StoredGroup(id: $0.id, hidden: $0.hidden, items: $0.items.map { StoredItem(id: $0.id, hidden: $0.hidden) })
            })
        }
        let edit1 = app.overview.layout.map { g -> LayoutGroup in
            var c = g; if c.id == "colab" { c.hidden = true }; return c
        }
        let t1 = app.scheduleDisplayLayoutUpdate(stored(from: edit1))
        // Immediately on the same turn without yielding, read app.overview.layout and hide "gcp"
        let edit2 = app.overview.layout.map { g -> LayoutGroup in
            var c = g; if c.id == "gcp" { c.hidden = true }; return c
        }
        let t2 = app.scheduleDisplayLayoutUpdate(stored(from: edit2))
        await t1.value
        await t2.value

        let colab = try #require(app.overview.layout.first { $0.id == "colab" })
        let gcp = try #require(app.overview.layout.first { $0.id == "gcp" })
        #expect(colab.hidden == true)
        #expect(gcp.hidden == true)

        let rawSaved = try #require(await store.get(LayoutBuilder.layoutKey))
        let persisted = try JSONCoding.decode(StoredLayout.self, from: rawSaved)
        #expect(persisted.groups.first { $0.id == "colab" }?.hidden == true)
        #expect(persisted.groups.first { $0.id == "gcp" }?.hidden == true)
    }

    @Test("LayoutBuilder builds standalone Colab group, splits Google accounts, and ignores legacy DB leftovers")
    func layoutBuilderStandaloneColabAndLegacyCompat() async throws {
        let accounts = [
            QuotaAccount(slot: 1, email: "alice@example.com", name: "Alice", tier: "Ultra 20x", primary: true),
            QuotaAccount(slot: 2, email: "bob@example.com", name: "Bob", tier: "Pro", oauth: true),
        ]
        let providers = [
            ProviderMeta(name: "antigravity", title: "Antigravity", intervalSeconds: 300),
            ProviderMeta(name: "colab", title: "Google Colab", intervalSeconds: 1800),
            ProviderMeta(name: "gcp-monitoring", title: "GCP Monitoring", intervalSeconds: 600),
            ProviderMeta(name: "gcp-billing", title: "GCP Billing", intervalSeconds: 3600),
        ]
        let snaps = [
            QuotaSnapshot(provider: "antigravity", metric: "gemini_models", label: "Gemini", remaining: 80, total: 100),
            QuotaSnapshot(provider: "antigravity", metric: "other_models", label: "Other", remaining: 50, total: 100),
            QuotaSnapshot(provider: "antigravity", metric: "gemini_models@2", label: "Gemini", remaining: 90, total: 100, account: "bob@example.com"),
            QuotaSnapshot(provider: "colab", metric: "compute_units", label: "Compute units", remaining: 40, total: 0, unit: "units", note: "1.96/hr · 1 active", account: "charlie@example.com"),
        ]
        let colabIdentity = try JSONCoding.encodeString(
            StoredIdentity(account: QuotaAccount(email: "charlie@example.com", name: "Charlie", picture: "data:image/png;base64,AA=="), fp: "fp")
        )

        // 1. Signed-in Colab populates email/accountName/hasPicture/avatarSlotKey; Google accounts stay isolated
        let signedInLayout = LayoutBuilder.build(
            snapshots: snaps, accounts: accounts, providers: providers,
            storeSnapshot: [
                ColabConstants.refreshKey: "1//0g_colab",
                ColabConstants.accountKey: colabIdentity,
                "browser_cookies": "chrome",
                "commandcode_api_key": "legacy-cc",
                "opendesign_control_key": "legacy-od",
                "flow_cookie": "SID=legacy",
            ]
        )
        #expect(signedInLayout.map(\.id) == ["google", "google-2", "colab", "gcp"])
        let g1 = try #require(signedInLayout.first { $0.id == "google" })
        let g2 = try #require(signedInLayout.first { $0.id == "google-2" })
        let colab = try #require(signedInLayout.first { $0.id == "colab" })
        #expect(g1.title == "Google AI Ultra")
        #expect(g1.detail == "Ultra 20x")
        #expect(g1.providers == ["antigravity"])
        #expect(g2.title == "Google AI Pro")
        #expect(g2.providers == ["antigravity"])
        #expect(colab.title == "Google Colab")
        #expect(colab.providers == ["colab"])
        #expect(colab.email == "charlie@example.com")
        #expect(colab.accountName == "Charlie")
        #expect(colab.hasPicture == true)
        #expect(colab.avatarSlotKey == ColabConstants.avatarSlotKey)
        #expect(colab.items.first?.label == "Compute units")

        // antigravity/other_models is hidden by default when no StoredLayout exists
        #expect(g1.items.first { $0.id == "antigravity/other_models" }?.hidden == true)
        #expect(g1.items.first { $0.id == "antigravity/gemini_models" }?.hidden == false)

        // 2. Without colab_refresh_token, colab identity fields stay empty even if colab_account lingers
        let legacyStoredLayout = try JSONCoding.encodeString(StoredLayout(groups: [
            StoredGroup(id: "flow-colab", hidden: false, items: []),
            StoredGroup(id: "commandcode", hidden: false, items: []),
            StoredGroup(id: "opendesign", hidden: false, items: []),
            StoredGroup(id: "colab", hidden: false, items: []),
        ]))
        let signedOutLayout = LayoutBuilder.build(
            snapshots: snaps, accounts: accounts, providers: providers,
            storeSnapshot: [
                ColabConstants.accountKey: colabIdentity,
                LayoutBuilder.layoutKey: legacyStoredLayout,
            ]
        )
        #expect(signedOutLayout.map(\.id) == ["colab", "google", "google-2", "gcp"])
        let signedOutColab = try #require(signedOutLayout.first { $0.id == "colab" })
        #expect(signedOutColab.email.isEmpty)
        #expect(signedOutColab.accountName.isEmpty)
        #expect(signedOutColab.hasPicture == false)
        #expect(signedOutColab.avatarSlotKey.isEmpty)

        // 3. SettingsCatalog exposes only the 4 slimmed sections and ignores legacy keys
        let sections = SettingsCatalog.buildSections(storeSnapshot: ["browser_cookies": "chrome", "commandcode_api_key": "legacy"])
        #expect(sections.map(\.id) == ["google", "colab", "gcp", "general"])
        #expect(sections.first { $0.id == "google" }?.fields.map(\.spec.key) == ["refresh_antigravity_minutes"])
        #expect(sections.first { $0.id == "colab" }?.fields.map(\.spec.key) == ["refresh_colab_minutes"])
        #expect(sections.first { $0.id == "colab" }?.fields.first?.spec.minValue == 30)
        #expect(SettingsCatalog.fieldSpec(for: "browser_cookies") == nil)

        // 4. QuotaEngine.overview filters unregistered legacy providers AND legacy cookie-era colab snapshots (when no colab_refresh_token) without deleting them from SQLite
        let dir = try makeTempDir(prefix: "gauge-legacy-overview")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        try await store.set("empty_setting", value: "")
        try await store.putSnapshots(provider: "commandcode", snapshots: [
            QuotaSnapshot(provider: "commandcode", metric: "plan", label: "Plan", remaining: 50, total: 100),
        ])
        try await store.putSnapshots(provider: "colab", snapshots: [
            QuotaSnapshot(provider: "colab", metric: "compute_units", label: "Compute units", remaining: 12, total: 0, unit: "units"),
        ])
        try await store.putRun(ProviderRunState(provider: "commandcode", status: .ok))
        try await store.putRun(ProviderRunState(provider: "colab", status: .ok))

        let colabStub = StubProvider(name: "colab", defaultInterval: 1800) { _, _ in [] }
        let deps = ProviderDeps(store: store)
        let activeEngine = QuotaEngine(store: store, deps: deps, providers: [colabStub])

        // Without colab_refresh_token, legacy colab snapshot is hidden in memory but preserved on disk
        let unsignedOv = await activeEngine.overview()
        #expect(unsignedOv.quotas.isEmpty)
        #expect(unsignedOv.runs.map(\.provider) == ["colab"])
        #expect(unsignedOv.settings["empty_setting"] == false)
        #expect(unsignedOv.settings[ProxyResolver.proxySettingKey] == true)
        #expect(await store.snapshots().map(\.provider).sorted() == ["colab", "commandcode"], "Legacy rows must remain untouched in DB")

        // With colab_refresh_token present, registered colab snapshot becomes visible while commandcode stays filtered
        try await store.set(ColabConstants.refreshKey, value: "1//0g_colab")
        let signedOv = await activeEngine.overview()
        #expect(signedOv.quotas.map(\.provider) == ["colab"])
        #expect(signedOv.runs.map(\.provider) == ["colab"])

        // Screenshot mode (providers: []) keeps all seeded snapshots
        let screenshotEngine = QuotaEngine(store: store, deps: deps, providers: [])
        #expect(await screenshotEngine.overview().quotas.count == 2)
    }

    @Test("StoredLayout.validated enforces 50-group/200-item caps, deduplicates IDs, and drops malformed entries")
    func storedLayoutValidatedBounds() {
        var groups: [StoredGroup] = [
            StoredGroup(id: "", hidden: false, items: []), // invalid empty id
            StoredGroup(id: String(repeating: "g", count: 65), hidden: false, items: []), // > 64 bytes
            StoredGroup(id: "google", hidden: false, items: [
                StoredItem(id: "no-slash"), // invalid
                StoredItem(id: "/missing-provider"), // invalid
                StoredItem(id: "missing-metric/"), // invalid
                StoredItem(id: "antigravity/" + String(repeating: "x", count: 200)), // > 200 bytes
                StoredItem(id: "antigravity/gemini_models", hidden: false),
                StoredItem(id: "antigravity/gemini_models", hidden: true), // duplicate in same group
            ]),
            StoredGroup(id: "google", hidden: true, items: []), // duplicate group id
        ]

        // Group with 210 unique valid items (plus cross-group duplicate of antigravity/gemini_models)
        var manyItems = [StoredItem(id: "antigravity/gemini_models")] // duplicate across groups
        manyItems += (1...210).map { StoredItem(id: "p/metric_\($0)") }
        groups.append(StoredGroup(id: "bulk", hidden: false, items: manyItems))

        // Add 60 more groups to exceed 50-group cap
        groups += (1...60).map { StoredGroup(id: "extra-\($0)", hidden: false, items: []) }

        let cleaned = StoredLayout(groups: groups).validated()
        #expect(cleaned.groups.count == 50)
        #expect(cleaned.groups[0].id == "google")
        #expect(cleaned.groups[0].items == [StoredItem(id: "antigravity/gemini_models", hidden: false)])
        #expect(cleaned.groups[1].id == "bulk")
        #expect(cleaned.groups[1].items.count == 200)
        #expect(!cleaned.groups[1].items.contains { $0.id == "antigravity/gemini_models" })
    }

    // MARK: - OAuthBroker (Real 127.0.0.1:0 + PKCE S256 & placeSignIn IDE Slot Protection)

    @Test("OAuthBroker binds 127.0.0.1:0 and completes PKCE S256 callback end-to-end")
    func oauthBrokerLoopbackPKCECallback() async throws {
        let dir = try makeTempDir(prefix: "gauge-oauth")
        defer { try? FileManager.default.removeItem(at: dir) }

        let capturedVerifier = LockedOptional<String>()
        let stateWaiter = FlowStateWaiter()

        try await withMockHTTP(handler: { req in
            let host = req.url.host?.lowercased() ?? ""
            if host == "oauth2.googleapis.com" {
                let form = String(decoding: req.body, as: UTF8.self)
                let items = URLComponents(string: "http://x?\(form)")?.queryItems ?? []
                if let v = items.first(where: { $0.name == "code_verifier" })?.value {
                    capturedVerifier.set(v)
                }
                return MockHTTPResponse(json: #"{"refresh_token":"1//0g_pkce_ok","access_token":"ya29.pkce","expires_in":3600}"#)
            }
            if host == "www.googleapis.com" && req.url.path.contains("userinfo") {
                return MockHTTPResponse(json: #"{"email":"alice@example.com","name":"Alice","picture":""}"#)
            }
            return MockHTTPResponse(statusCode: 404, json: "{}")
        }) {
            let store = try await makeTestStore(in: dir)
            defer { Task { await store.close() } }
            let deps = ProviderDeps(store: store)
            let engine = QuotaEngine(store: store, deps: deps, providers: [])
            let broker = OAuthBroker(store: store, deps: deps, engine: engine) { state in
                stateWaiter.record(state)
            }
            defer { Task { await broker.cancel() } }

            // 1. Start loopback listener on 127.0.0.1:0 and inspect consent URL
            let (authURL, state) = try await broker.start(slot: 1)
            let comps = try #require(URLComponents(url: authURL, resolvingAgainstBaseURL: false))
            let q = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, latest in latest })
            #expect(q["code_challenge_method"] == "S256")
            #expect(q["state"] == state)
            let challenge = try #require(q["code_challenge"])
            let redirectURI = try #require(q["redirect_uri"])
            #expect(redirectURI.hasPrefix("http://127.0.0.1:"))
            #expect(redirectURI.hasSuffix("/oauth-callback"))

            // 2. Hit the real local 127.0.0.1:<port>/oauth-callback over loopback TCP
            let callbackURL = try #require(URL(string: "\(redirectURI)?code=auth_code_123&state=\(state)"))
            let (htmlData, httpResp) = try await deps.localDirectSession().data(from: callbackURL)
            #expect((httpResp as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: htmlData, as: UTF8.self).contains("Connected"))

            // 3. Verify PKCE S256: base64url(SHA256(verifier)) == code_challenge
            let verifier = try #require(capturedVerifier.get())
            let recomputedChallenge = CryptoHelper.base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8))))
            #expect(recomputedChallenge == challenge)

            // 4. Verify token & account persisted and succeeded state emitted
            #expect(await store.get(AntigravityConstants.refreshKey(slot: 1)) == "1//0g_pkce_ok")
            #expect(stateWaiter.sawSucceeded(email: "alice@example.com", target: .antigravity(slot: 1)))
        }
    }

    @Test("OAuthBroker completes Colab PKCE S256 callback end-to-end and AppState.signOutColab clears state")
    func oauthBrokerColabPKCEAndSignOut() async throws {
        let dir = try makeTempDir(prefix: "gauge-oauth-colab")
        defer { try? FileManager.default.removeItem(at: dir) }

        let capturedVerifier = LockedOptional<String>()
        let capturedClientID = LockedOptional<String>()
        let stateWaiter = FlowStateWaiter()

        try await withMockHTTP(handler: { req in
            let host = req.url.host?.lowercased() ?? ""
            if host == "oauth2.googleapis.com" {
                let form = String(decoding: req.body, as: UTF8.self)
                let items = URLComponents(string: "http://x?\(form)")?.queryItems ?? []
                if let v = items.first(where: { $0.name == "code_verifier" })?.value { capturedVerifier.set(v) }
                if let c = items.first(where: { $0.name == "client_id" })?.value { capturedClientID.set(c) }
                return MockHTTPResponse(json: #"{"refresh_token":"1//0g_colab_pkce","access_token":"ya29.colab_pkce","expires_in":3600}"#)
            }
            if host == "www.googleapis.com" && req.url.path.contains("userinfo") {
                return MockHTTPResponse(json: #"{"email":"colab@example.com","name":"Colab Dev","picture":""}"#)
            }
            return MockHTTPResponse(statusCode: 404, json: "{}")
        }) {
            let store = try await makeTestStore(in: dir)
            defer { Task { await store.close() } }
            let deps = ProviderDeps(store: store)
            let engine = QuotaEngine(store: store, deps: deps, providers: [])
            let broker = OAuthBroker(store: store, deps: deps, engine: engine) { state in
                stateWaiter.record(state)
            }
            defer { Task { await broker.cancel() } }

            let (authURL, state) = try await broker.start(target: .colab)
            let comps = try #require(URLComponents(url: authURL, resolvingAgainstBaseURL: false))
            let q = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, latest in latest })
            #expect(q["client_id"] == ColabConstants.clientID)
            #expect(q["scope"]?.contains("https://www.googleapis.com/auth/colaboratory") == true)
            let challenge = try #require(q["code_challenge"])
            let redirectURI = try #require(q["redirect_uri"])

            let callbackURL = try #require(URL(string: "\(redirectURI)?code=colab_code_456&state=\(state)"))
            let (htmlData, httpResp) = try await deps.localDirectSession().data(from: callbackURL)
            #expect((httpResp as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: htmlData, as: UTF8.self).contains("Google Colab connected"))

            let verifier = try #require(capturedVerifier.get())
            #expect(CryptoHelper.base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8)))) == challenge)
            #expect(capturedClientID.get() == ColabConstants.clientID)
            #expect(await store.get(ColabConstants.refreshKey) == "1//0g_colab_pkce")
            #expect(await deps.colabIdentity().email == "colab@example.com")
            #expect(stateWaiter.sawSucceeded(email: "colab@example.com", target: .colab))

            // rememberColabAccount with empty email removes accountKey
            await deps.rememberColabAccount(QuotaAccount(), refreshToken: "1//0g_colab_pkce")
            #expect(await store.get(ColabConstants.accountKey) == nil)
            await deps.rememberColabAccount(QuotaAccount(email: "colab@example.com", name: "Colab Dev"), refreshToken: "1//0g_colab_pkce")
            #expect(await store.get(ColabConstants.accountKey) != nil)

            // Seed a colab snapshot and sign out via AppState.signOutColab()
            try await store.putSnapshots(provider: "colab", snapshots: [
                QuotaSnapshot(provider: "colab", metric: "compute_units", label: "Compute units", remaining: 50, total: 0, unit: "units"),
            ])
            let appState = await MainActor.run { AppState(store: store, deps: deps, engine: engine, oauth: broker) }
            try await appState.signOutColab()
            #expect(await store.get(ColabConstants.refreshKey) == nil)
            #expect(await store.get(ColabConstants.accountKey) == nil)
            #expect(await store.snapshots().filter { $0.provider == "colab" }.isEmpty)
        }
    }

    @Test("OAuthBroker isolates switched sessions, ignores mismatched state, and handles Colab callback failures")
    func oauthBrokerSessionIsolationAndFailurePaths() async throws {
        let dir = try makeTempDir(prefix: "gauge-oauth-iso")
        defer { try? FileManager.default.removeItem(at: dir) }

        let tokenMode = LockedOptional<String>()
        let stateWaiter = FlowStateWaiter()

        try await withMockHTTP(handler: { req in
            let host = req.url.host?.lowercased() ?? ""
            if host == "oauth2.googleapis.com" {
                if tokenMode.get() == "missing-refresh" {
                    return MockHTTPResponse(json: #"{"access_token":"ya29.only_access","expires_in":3600}"#)
                }
                return MockHTTPResponse(json: #"{"refresh_token":"1//0g_switched","access_token":"ya29.sw","expires_in":3600}"#)
            }
            if host == "www.googleapis.com" && req.url.path.contains("userinfo") {
                return MockHTTPResponse(json: #"{"email":"switch@example.com","name":"Switch","picture":""}"#)
            }
            return MockHTTPResponse(statusCode: 404, json: "{}")
        }) {
            let store = try await makeTestStore(in: dir)
            defer { Task { await store.close() } }
            let deps = ProviderDeps(store: store)
            let engine = QuotaEngine(store: store, deps: deps, providers: [])
            let broker = OAuthBroker(store: store, deps: deps, engine: engine) { state in
                stateWaiter.record(state)
            }
            defer { Task { await broker.cancel() } }

            // 1. Start .colab then immediately switch to .antigravity(slot: 1)
            let (colabURL, colabState) = try await broker.start(target: .colab)
            let (agURL, agState) = try await broker.start(target: .antigravity(slot: 1))
            let colabRedirect = try #require(URLComponents(url: colabURL, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "redirect_uri" }?.value)
            let agRedirect = try #require(URLComponents(url: agURL, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "redirect_uri" }?.value)
            #expect(colabRedirect != agRedirect)

            // Mismatched state (even with error=access_denied) returns 400 and must NOT kill the active .antigravity session
            let rogueURL = try #require(URL(string: "\(agRedirect)?state=\(colabState)&error=access_denied"))
            let (_, rogueResp) = try await deps.localDirectSession().data(from: rogueURL)
            #expect((rogueResp as? HTTPURLResponse)?.statusCode == 400)
            #expect(!stateWaiter.sawFailed())

            // Real .antigravity callback still completes cleanly on the surviving listener
            let realAG = try #require(URL(string: "\(agRedirect)?code=ag_ok&state=\(agState)"))
            let (_, agResp) = try await deps.localDirectSession().data(from: realAG)
            #expect((agResp as? HTTPURLResponse)?.statusCode == 200)
            #expect(stateWaiter.sawSucceeded(email: "switch@example.com", target: .antigravity(slot: 1)))

            // 2. Colab callback with error=access_denied transitions to .failed
            stateWaiter.clear()
            let (deniedURL, deniedState) = try await broker.start(target: .colab)
            let deniedRedirect = try #require(URLComponents(url: deniedURL, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "redirect_uri" }?.value)
            let (_, deniedResp) = try await deps.localDirectSession().data(from: try #require(URL(string: "\(deniedRedirect)?state=\(deniedState)&error=access_denied")))
            #expect((deniedResp as? HTTPURLResponse)?.statusCode == 200)
            #expect(stateWaiter.sawFailed(containing: "cancelled"))

            // 3. Colab callback where token response omits refresh_token transitions to .failed without saving credentials
            stateWaiter.clear()
            tokenMode.set("missing-refresh")
            let (noRefURL, noRefState) = try await broker.start(target: .colab)
            let noRefRedirect = try #require(URLComponents(url: noRefURL, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "redirect_uri" }?.value)
            let (_, noRefResp) = try await deps.localDirectSession().data(from: try #require(URL(string: "\(noRefRedirect)?code=c1&state=\(noRefState)")))
            #expect((noRefResp as? HTTPURLResponse)?.statusCode == 200)
            #expect(stateWaiter.sawFailed(containing: "Token exchange failed"))
            #expect(await store.get(ColabConstants.refreshKey) == nil)
        }
    }

    @Test("AppState.signOutColab invalidates in-flight Colab collection so stale snapshots cannot overwrite unconfigured state")
    func signOutColabDiscardsInFlightRun() async throws {
        let dir = try makeTempDir(prefix: "gauge-signout-race")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        try await store.set(ColabConstants.refreshKey, value: "1//0g_colab_race")

        let entered = AsyncSignal()
        let release = AsyncSignal()
        let colabStub = StubProvider(name: "colab", defaultInterval: 1800) { attempt, _ in
            if attempt == 1 {
                await entered.signal()
                await release.wait()
                return [QuotaSnapshot(provider: "colab", metric: "compute_units", label: "Compute units", remaining: 99, total: 0, unit: "units", status: .ok)]
            }
            throw ProviderError.notConfigured("signed out")
        }

        let deps = ProviderDeps(store: store)
        let engine = QuotaEngine(store: store, deps: deps, providers: [colabStub])
        let broker = OAuthBroker(store: store, deps: deps, engine: engine)
        let appState = await MainActor.run { AppState(store: store, deps: deps, engine: engine, oauth: broker) }

        // Kick off in-flight collection and wait until it is inside collect()
        let inFlightTask = Task { await engine.runOnce(name: "colab", manual: false) }
        await entered.wait()

        // Sign out while the first run is still in flight
        try await appState.signOutColab()

        // Unblock the stale run and wait for it to settle
        await release.signal()
        _ = await inFlightTask.value

        // Stale snapshot must be discarded; both DB and overview remain unconfigured with zero Colab snapshots
        #expect(await store.get(ColabConstants.refreshKey) == nil)
        #expect(await store.snapshots().filter { $0.provider == "colab" }.isEmpty)
        let run = try #require(await store.runs().first { $0.provider == "colab" })
        #expect(run.status == .unconfigured)
        let ov = await engine.overview()
        #expect(ov.quotas.filter { $0.provider == "colab" }.isEmpty)
        #expect(ov.runs.first { $0.provider == "colab" }?.status == .unconfigured)
    }

    @Test("OAuthBroker.placeSignIn protects IDE slot 1 from being overwritten by another account")
    func oauthBrokerPlaceSignInProtectsIDESlot() async throws {
        let dir = try makeTempDir(prefix: "gauge-place-signin")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)

        await deps.rememberIDEAccount(QuotaAccount(slot: 1, email: "ide-owner@example.com", name: "IDE Owner", primary: true))

        // Asking slot 1 with a different email routes to slot 2 so slot 1 stays with IDE
        let placed = await OAuthBroker.placeSignIn(store: store, askedSlot: 1, email: "extra@example.com")
        #expect(placed.slot == 2)
        #expect(placed.note.contains("account 2"))

        // Asking slot 2 with the IDE email routes back to slot 1
        let ideReauth = await OAuthBroker.placeSignIn(store: store, askedSlot: 2, email: "ide-owner@example.com")
        #expect(ideReauth.slot == 1)

        // When slots 2 & 3 are both occupied, asking slot 1 with a new email falls back to slot 1 with warning note
        try await store.set(AntigravityConstants.refreshKey(slot: 2), value: "tok2")
        try await store.set(AntigravityConstants.refreshKey(slot: 3), value: "tok3")
        let fullFallback = await OAuthBroker.placeSignIn(store: store, askedSlot: 1, email: "fourth@example.com")
        #expect(fullFallback.slot == 1)
        #expect(fullFallback.note.contains("IDE is closed"))
    }

    @Test("AppState.shutdown completes off MainActor without deadlocking blocking main-thread wait")
    @MainActor
    func appStateShutdownDoesNotDeadlockMainActor() async throws {
        let dir = try makeTempDir(prefix: "gauge-shutdown")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await makeTestStore(in: dir)
        let deps = ProviderDeps(store: store)
        let engine = QuotaEngine(store: store, deps: deps, providers: [])
        let state = AppState(store: store, deps: deps, engine: engine, oauth: OAuthBroker(store: store, deps: deps, engine: engine))
        await state.start()

        let (result, elapsed) = Self.blockingShutdownWait(state)
        #expect(result == .success)
        #expect(elapsed < .seconds(1))
        await #expect(throws: SQLiteStoreError.self) {
            try await store.set("after_shutdown", value: "fail")
        }
    }

    @Test("Menu bar template icons render centered 44x44 retina bitmaps without clipping")
    func menuBarTemplateIconBounds() throws {
        for choice in [AppIconChoice.gauge, .classic] {
            let img = GaugeArtwork.trayTemplateImage(choice: choice)
            #expect(img.isTemplate)
            #expect(img.size == NSSize(width: 22, height: 22))
            let rep = try #require(img.representations.first as? NSBitmapImageRep)
            #expect(rep.pixelsWide == 44 && rep.pixelsHigh == 44)
            var minX = 44, maxX = -1, minY = 44, maxY = -1, nz = 0
            for y in 0..<44 {
                for x in 0..<44 where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 {
                    nz += 1
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
            #expect(nz > 250)
            #expect(minX >= 6 && maxX <= 38)
            #expect(minY >= 4 && maxY <= 40)
        }
    }

    @MainActor
    private static func blockingShutdownWait(_ state: AppState) -> (DispatchTimeoutResult, Duration) {
        let sem = DispatchSemaphore(value: 0)
        let started = ContinuousClock.now
        Task.detached {
            await state.shutdown()
            sem.signal()
        }
        return (sem.wait(timeout: .now() + 1), ContinuousClock.now - started)
    }
}

// MARK: - Local Test Helpers

private final class StubProvider: QuotaProvider, @unchecked Sendable {
    let name: String
    let title: String
    let defaultInterval: TimeInterval
    private let lock = NSLock()
    private var calls = 0
    private var handler: @Sendable (Int, Bool) async throws -> [QuotaSnapshot]

    init(name: String, defaultInterval: TimeInterval, handler: @escaping @Sendable (Int, Bool) async throws -> [QuotaSnapshot]) {
        self.name = name
        self.title = name
        self.defaultInterval = defaultInterval
        self.handler = handler
    }

    var callCount: Int { lock.withLock { calls } }

    func setHandler(_ newHandler: @escaping @Sendable (Int, Bool) async throws -> [QuotaSnapshot]) {
        lock.withLock { handler = newHandler }
    }

    func collect(deps: ProviderDeps, manual: Bool) async throws -> [QuotaSnapshot] {
        let (attempt, fn) = lock.withLock { () -> (Int, @Sendable (Int, Bool) async throws -> [QuotaSnapshot]) in
            calls += 1
            return (calls, handler)
        }
        return try await fn(attempt, manual)
    }
}

private final class LockedOptional<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ v: T) { lock.withLock { value = v } }
    func get() -> T? { lock.withLock { value } }
}

private final class FlowStateWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [OAuthFlowState] = []
    func record(_ s: OAuthFlowState) { lock.withLock { states.append(s) } }
    func clear() { lock.withLock { states.removeAll() } }
    func sawSucceeded(email: String, target: OAuthTarget) -> Bool {
        lock.withLock {
            states.contains {
                if case .succeeded(let t, let e, _) = $0 { return t == target && e == email }
                return false
            }
        }
    }
    func sawFailed(containing substring: String? = nil) -> Bool {
        lock.withLock {
            states.contains {
                guard case .failed(let msg) = $0 else { return false }
                return substring.map { msg.localizedCaseInsensitiveContains($0) } ?? true
            }
        }
    }
}

private actor AsyncSignal {
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func signal() {
        fired = true
        let list = waiters
        waiters.removeAll()
        list.forEach { $0.resume() }
    }
    func wait() async {
        guard !fired else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

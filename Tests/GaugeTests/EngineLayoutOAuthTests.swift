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

    @Test("LayoutBuilder splits Google accounts with Tier titles, merges or isolates flow-colab, and hides other_models by default")
    func layoutBuilderMultiAccountAndFlowColab() throws {
        let accounts = [
            QuotaAccount(slot: 1, email: "alice@example.com", name: "Alice", tier: "Ultra 20x", primary: true),
            QuotaAccount(slot: 2, email: "bob@example.com", name: "Bob", tier: "Pro", oauth: true),
        ]
        let providers = [
            ProviderMeta(name: "antigravity", title: "Antigravity", intervalSeconds: 300),
            ProviderMeta(name: "google-flow", title: "Google Flow", intervalSeconds: 1800),
            ProviderMeta(name: "colab", title: "Colab", intervalSeconds: 1800),
        ]

        // Case A: Flow matches Alice (slot 1), Colab matches Bob (slot 2) -> both merged, NO standalone flow-colab
        let mergedSnaps = [
            QuotaSnapshot(provider: "antigravity", metric: "gemini_models", label: "Gemini", remaining: 80, total: 100),
            QuotaSnapshot(provider: "antigravity", metric: "other_models", label: "Other", remaining: 50, total: 100),
            QuotaSnapshot(provider: "antigravity", metric: "gemini_models@2", label: "Gemini", remaining: 90, total: 100, account: "bob@example.com"),
            QuotaSnapshot(provider: "google-flow", metric: "flow_credits", label: "Flow", remaining: 500, total: 1000, account: "alice@example.com"),
            QuotaSnapshot(provider: "colab", metric: "compute_units", label: "Colab", remaining: 40, total: 100, account: "bob@example.com"),
        ]
        let mergedLayout = LayoutBuilder.build(snapshots: mergedSnaps, accounts: accounts, providers: providers, storeSnapshot: [:])
        let g1 = try #require(mergedLayout.first { $0.id == "google" })
        let g2 = try #require(mergedLayout.first { $0.id == "google-2" })
        #expect(g1.title == "Google AI Ultra")
        #expect(g1.detail == "Ultra 20x")
        #expect(g1.providers == ["antigravity", "google-flow"])
        #expect(g2.title == "Google AI Pro")
        #expect(g2.providers == ["antigravity", "colab"])
        #expect(!mergedLayout.contains { $0.id == LayoutBuilder.sessionGroupID })

        // antigravity/other_models is hidden by default when no StoredLayout exists
        let otherItem = try #require(g1.items.first { $0.id == "antigravity/other_models" })
        let geminiItem = try #require(g1.items.first { $0.id == "antigravity/gemini_models" })
        #expect(otherItem.hidden == true)
        #expect(geminiItem.hidden == false)

        // Case B: Flow belongs to unmatched charlie@example.com -> standalone flow-colab group created
        let splitSnaps = [
            QuotaSnapshot(provider: "antigravity", metric: "gemini_models", label: "Gemini", remaining: 80, total: 100),
            QuotaSnapshot(provider: "google-flow", metric: "flow_credits", label: "Flow", remaining: 500, total: 1000, account: "charlie@example.com"),
            QuotaSnapshot(provider: "colab", metric: "compute_units", label: "Colab", remaining: 40, total: 100, account: "alice@example.com"),
        ]
        let sessionIdentity = try JSONCoding.encodeString(
            StoredIdentity(account: QuotaAccount(email: "charlie@example.com", name: "Charlie", picture: "data:image/png;base64,AA=="), fp: "fp")
        )
        let splitLayout = LayoutBuilder.build(
            snapshots: splitSnaps, accounts: accounts, providers: providers,
            storeSnapshot: [AntigravityConstants.sessionAccountKey(provider: "google-flow"): sessionIdentity]
        )
        let standalone = try #require(splitLayout.first { $0.id == LayoutBuilder.sessionGroupID })
        #expect(standalone.title == "Flow & Colab")
        #expect(standalone.providers == ["google-flow"])
        #expect(standalone.email == "charlie@example.com")
        #expect(standalone.avatarSlotKey == AntigravityConstants.sessionAvatarSlot)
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
            #expect(stateWaiter.sawSucceeded(email: "alice@example.com", slot: 1))
        }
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
    func sawSucceeded(email: String, slot: Int) -> Bool {
        lock.withLock {
            states.contains {
                if case .succeeded(let s, let e, _) = $0 { return s == slot && e == email }
                return false
            }
        }
    }
}

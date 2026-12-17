import CryptoKit
import Foundation
@testable import GaugeCore
import Testing

@Suite("ProxyResolver & UpdateManager")
struct ProxyAndUpdaterTests {

    // MARK: - ProxyResolver Resolution & Validation

    @Test("ProxyResolver resolves empty/env/off/direct/host:port and validates URLs")
    func proxyResolveAndValidate() async throws {
        // off / none / direct -> explicit direct
        for raw in ["off", "OFF", "none", "direct", "  direct  "] {
            let cfg = ProxyResolver.resolve(setting: raw)
            #expect(cfg.direct)
            #expect(cfg.url.isEmpty)
            #expect(cfg.source == "setting")
        }

        // Auto-prepends http:// when scheme is omitted
        let normalized = ProxyResolver.resolve(setting: "127.0.0.1:7890")
        #expect(!normalized.direct)
        #expect(normalized.url == "http://127.0.0.1:7890")
        #expect(normalized.source == "setting")

        let socks = ProxyResolver.resolve(setting: "socks5://127.0.0.1:1080")
        #expect(!socks.direct)
        #expect(socks.url == "socks5://127.0.0.1:1080")

        // Empty setting checks environment first, then system or none
        let envResolved = await withEnvironment([
            "HTTPS_PROXY": "127.0.0.1:7897",
            "https_proxy": nil,
            "ALL_PROXY": nil,
            "all_proxy": nil,
            "HTTP_PROXY": nil,
            "http_proxy": nil,
        ]) {
            ProxyResolver.resolve(setting: "")
        }
        #expect(!envResolved.direct)
        #expect(envResolved.source == "environment")
        #expect(envResolved.url == "http://127.0.0.1:7897")

        let autoResolved = await withEnvironment([
            "HTTPS_PROXY": nil, "https_proxy": nil,
            "ALL_PROXY": nil, "all_proxy": nil,
            "HTTP_PROXY": nil, "http_proxy": nil,
        ]) {
            ProxyResolver.resolve(setting: "")
        }
        if let sys = ProxyResolver.systemProxy() {
            #expect(autoResolved.source == "system")
            #expect(autoResolved.url == sys)
            #expect(!autoResolved.direct)
        } else {
            #expect(autoResolved.source == "none")
            #expect(autoResolved.direct)
        }

        // Valid inputs pass validate()
        for valid in ["", "off", "none", "direct", "127.0.0.1:7890", "http://127.0.0.1:7890", "https://proxy.local:8443", "socks5://127.0.0.1:1080", "socks5h://127.0.0.1:1080"] {
            try ProxyResolver.validate(valid)
        }

        // Invalid inputs throw ProxyError
        for invalid in ["ftp://127.0.0.1:21", "http://127.0.0.1", "http://:7890", "not a url", "http://127.0.0.1:70000"] {
            #expect(throws: ProxyError.self, "Expected invalid proxy: \(invalid)") {
                try ProxyResolver.validate(invalid)
            }
        }
    }

    @Test("connectionProxyDictionary configures HTTP+HTTPS dual keys, SOCKS5, explicit all-zero direct, and loopback exceptions")
    func connectionProxyDictionarySemantics() throws {
        // 1. Direct explicitly zeroes all proxy keys so system proxy is never inherited
        let directDict = ProxyResolver.connectionProxyDictionary(for: ProxyConfig(setting: "direct", url: "", source: "setting", direct: true))
        #expect((directDict[kCFNetworkProxiesHTTPEnable] as? Int) == 0)
        #expect((directDict[kCFNetworkProxiesHTTPSEnable] as? Int) == 0)
        #expect((directDict[kCFNetworkProxiesSOCKSEnable] as? Int) == 0)
        #expect((directDict[kCFNetworkProxiesProxyAutoConfigEnable] as? Int) == 0)
        #expect((directDict[kCFNetworkProxiesProxyAutoDiscoveryEnable] as? Int) == 0)

        // 2. HTTP proxy populates BOTH HTTP and HTTPS keys + loopback exceptions
        let httpCfg = ProxyConfig(setting: "http://127.0.0.1:7890", url: "http://127.0.0.1:7890", source: "setting", direct: false)
        let httpDict = ProxyResolver.connectionProxyDictionary(for: httpCfg)
        #expect((httpDict[kCFNetworkProxiesHTTPEnable] as? Int) == 1)
        #expect((httpDict[kCFNetworkProxiesHTTPProxy] as? String) == "127.0.0.1")
        #expect((httpDict[kCFNetworkProxiesHTTPPort] as? Int) == 7890)
        #expect((httpDict[kCFNetworkProxiesHTTPSEnable] as? Int) == 1)
        #expect((httpDict[kCFNetworkProxiesHTTPSProxy] as? String) == "127.0.0.1")
        #expect((httpDict[kCFNetworkProxiesHTTPSPort] as? Int) == 7890)
        #expect((httpDict[kCFNetworkProxiesSOCKSEnable] as? Int) == 0)
        let httpExceptions = try #require(httpDict[kCFNetworkProxiesExceptionsList] as? [String])
        #expect(httpExceptions.contains("127.0.0.1"))
        #expect(httpExceptions.contains("localhost"))
        #expect(httpExceptions.contains("::1"))

        // 3. SOCKS5 sets SOCKSEnable and keeps HTTP/HTTPS disabled + loopback exceptions
        let socksCfg = ProxyConfig(setting: "socks5://127.0.0.1:1080", url: "socks5://127.0.0.1:1080", source: "setting", direct: false)
        let socksDict = ProxyResolver.connectionProxyDictionary(for: socksCfg)
        #expect((socksDict[kCFNetworkProxiesSOCKSEnable] as? Int) == 1)
        #expect((socksDict[kCFNetworkProxiesSOCKSProxy] as? String) == "127.0.0.1")
        #expect((socksDict[kCFNetworkProxiesSOCKSPort] as? Int) == 1080)
        #expect((socksDict[kCFNetworkProxiesHTTPEnable] as? Int) == 0)
        #expect((socksDict[kCFNetworkProxiesHTTPSEnable] as? Int) == 0)
        let socksExceptions = try #require(socksDict[kCFNetworkProxiesExceptionsList] as? [String])
        #expect(socksExceptions.contains("127.0.0.1"))
    }

    @Test("ProxyResolver routes traffic and probe handshake through local mock TCP proxy port while bypassing 127.0.0.1")
    func localMockTCPProxyProbe() async throws {
        try await TestLocks.http.withLock {
            // Mock TCP proxy that handles plain HTTP proxy GET and rejects CONNECT for probe inspection
            let proxyServer = try await LoopbackHTTPServer.start { req in
                if req.method == "CONNECT" {
                    return LoopbackResponse(statusLine: "502 Bad Gateway", headers: [:], body: Data("mock-connect-seen".utf8))
                }
                return LoopbackResponse(statusLine: "204 No Content", headers: [:], body: Data())
            }
            defer { proxyServer.stop() }

            let directServer = try await LoopbackHTTPServer.start { _ in
                LoopbackResponse(statusLine: "200 OK", headers: ["Content-Type": "text/plain"], body: Data("direct-hit".utf8))
            }
            defer { directServer.stop() }

            let proxyURL = "http://127.0.0.1:\(proxyServer.port)"
            let proxyCfg = ProxyConfig(setting: proxyURL, url: proxyURL, source: "setting", direct: false)
            let session = ProxyResolver.makeSession(for: proxyCfg, requestTimeout: 5, resourceTimeout: 5)
            defer { session.finishTasksAndInvalidate() }

            // 1. Non-loopback HTTP request goes through the local mock TCP proxy
            let (_, resp) = try await session.data(from: URL(string: "http://mock.example.test/generate_204")!)
            #expect((resp as? HTTPURLResponse)?.statusCode == 204)
            #expect(proxyServer.requests.contains { $0.method == "GET" && $0.target.contains("mock.example.test/generate_204") })

            // 2. 127.0.0.1 request bypasses proxy via ExceptionsList and hits directServer
            let (directBody, directResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(directServer.port)/ping")!)
            #expect((directResp as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: directBody, as: UTF8.self) == "direct-hit")
            #expect(directServer.requests.count == 1)

            // 3. ProxyResolver.probe sends HTTPS CONNECT www.google.com:443 to our local mock TCP proxy port
            do {
                _ = try await ProxyResolver.probe(config: proxyCfg, timeout: 3)
                Issue.record("Expected probe to fail when mock proxy returns 502 on CONNECT")
            } catch {
                // Expected failure
            }
            #expect(proxyServer.requests.contains { $0.method == "CONNECT" && $0.target.contains("www.google.com:443") })
        }
    }

    @Test("ProxyResolver.session replacement keeps previously vended URLSession usable for in-flight callers")
    func proxyInvalidateDoesNotCrashOldSession() async throws {
        try await TestLocks.http.withLock {
            let dir = try makeTempDir(prefix: "gauge-proxy-rot")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = try await makeTestStore(in: dir)
            defer { Task { await store.close() } }
            let server = try await LoopbackHTTPServer.start { _ in
                LoopbackResponse(statusLine: "200 OK", headers: ["Content-Type": "text/plain"], body: Data("still-alive".utf8))
            }
            defer { server.stop() }

            let proxy = ProxyResolver(store: store)
            let oldSession = await proxy.session()
            try await store.set(ProxyResolver.proxySettingKey, value: "http://127.0.0.1:7890")
            await proxy.invalidate()
            let newSession = await proxy.session()
            #expect(oldSession !== newSession)

            let (data, resp) = try await oldSession.data(from: URL(string: "http://127.0.0.1:\(server.port)/after-rotate")!)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self) == "still-alive")
        }
    }

    // MARK: - UpdateManager Crypto & URL Security

    @Test("UpdateManager embedded public key is valid 32-byte Ed25519 and canonical v1:gauge asset signature rejects tampering")
    func updatePubKeyAndCanonicalAssetSigning() throws {
        // Embedded production public key is valid 32-byte Ed25519
        let embedded = try CryptoHelper.decodeEd25519PublicKey(UpdateManager.updatePubKeyB64)
        #expect(embedded.rawRepresentation.count == 32)

        // Ephemeral Ed25519 signing of canonical asset string
        let priv = Curve25519.Signing.PrivateKey()
        let pub = priv.publicKey
        let sha = String(repeating: "a", count: 64)
        let size: Int64 = 1_234_567
        let canonical = "v1:\(UpdateManager.appSlug):1.5.0:darwin-aarch64:\(sha):\(size)"
        let sig = try priv.signature(for: Data(canonical.utf8))
        let sigB64 = sig.base64EncodedString()

        // Valid signature passes
        try CryptoHelper.verifyEd25519(publicKey: pub, message: Data(canonical.utf8), signatureBase64: sigB64)

        // Tampered SHA-256 fails
        let badSHA = "v1:\(UpdateManager.appSlug):1.5.0:darwin-aarch64:\(String(repeating: "b", count: 64)):\(size)"
        #expect(throws: GaugeCryptoError.self) {
            try CryptoHelper.verifyEd25519(publicKey: pub, message: Data(badSHA.utf8), signatureBase64: sigB64)
        }

        // Tampered size fails
        let badSize = "v1:\(UpdateManager.appSlug):1.5.0:darwin-aarch64:\(sha):\(size + 1)"
        #expect(throws: GaugeCryptoError.self) {
            try CryptoHelper.verifyEd25519(publicKey: pub, message: Data(badSize.utf8), signatureBase64: sigB64)
        }

        // Tampered signature byte fails
        var corrupted = Data(sig)
        corrupted[0] ^= 0xFF
        #expect(throws: GaugeCryptoError.self) {
            try CryptoHelper.verifyEd25519(publicKey: pub, message: Data(canonical.utf8), signatureBase64: corrupted.base64EncodedString())
        }

        // Download URL allowlist enforcement (scoped to Lyears/gauge)
        #expect(UpdateManager.defaultRepo == "Lyears/gauge")
        try UpdateManager.validateDownloadURL("https://github.com/Lyears/gauge/releases/download/v1.5.0/Gauge.zip")
        try UpdateManager.validateDownloadURL("https://objects.githubusercontent.com/github-production-release-asset/foo")
        try UpdateManager.validateDownloadURL("https://release-assets.githubusercontent.com/bar")
        try UpdateManager.validateDownloadURL("http://127.0.0.1:8080/latest.json", allowLocalhost: true)

        for untrusted in [
            "https://evil.example.com/Gauge.zip",
            "http://github.com/Lyears/gauge/releases/latest/download/latest.json",
            "https://github.com/abcdlsj/gauge/releases/download/v1.0.0/Gauge.zip",
            "https://github.com/other/repo/releases/download/v1.0.0/Gauge.zip",
            "http://127.0.0.1:8080/latest.json",
        ] {
            #expect(throws: UpdaterError.self, "Expected rejection for \(untrusted)") {
                try UpdateManager.validateDownloadURL(untrusted, allowLocalhost: false)
            }
        }
    }

    @Test("UpdateManager.check verifies Ed25519 manifest, rejects tampered sig/untrusted redirect/invalid semver")
    func updateManagerCheckEndToEnd() async throws {
        let dir = try makeTempDir(prefix: "gauge-updater")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let proxy = ProxyResolver(store: store)

        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()

        let validManifestJSON = """
            {
              "schema_version": 1,
              "app": "gauge",
              "version": "2.1.0",
              "notes": "Native Swift release",
              "platforms": {
                "darwin-universal": {
                  "url": "https://github.com/Lyears/gauge/releases/download/v2.1.0/Gauge.zip",
                  "signature": "\(Data(repeating: 1, count: 64).base64EncodedString())",
                  "sha256": "\(String(repeating: "0", count: 64))",
                  "size": 1024
                }
              }
            }
            """
        let validManifestData = Data(validManifestJSON.utf8)
        let validSig = try priv.signature(for: validManifestData).base64EncodedString()

        let badVerManifestData = Data(validManifestJSON.replacingOccurrences(of: "2.1.0", with: "not-a-semver").utf8)
        let badVerSig = try priv.signature(for: badVerManifestData).base64EncodedString()

        let server = try await LoopbackHTTPServer.start { req in
            switch req.target {
            case "/valid/latest.json":
                return LoopbackResponse(body: validManifestData)
            case "/valid/latest.json.sig":
                return LoopbackResponse(headers: ["Content-Type": "text/plain"], body: Data(validSig.utf8))
            case "/tampered/latest.json":
                return LoopbackResponse(body: Data(validManifestJSON.replacingOccurrences(of: "Native Swift", with: "Tampered").utf8))
            case "/tampered/latest.json.sig":
                return LoopbackResponse(headers: ["Content-Type": "text/plain"], body: Data(validSig.utf8))
            case "/redirect/latest.json":
                return LoopbackResponse(statusLine: "302 Found", headers: ["Location": "https://evil.example.com/latest.json"], body: Data())
            case "/badver/latest.json":
                return LoopbackResponse(body: badVerManifestData)
            case "/badver/latest.json.sig":
                return LoopbackResponse(headers: ["Content-Type": "text/plain"], body: Data(badVerSig.utf8))
            default:
                return LoopbackResponse(statusLine: "404 Not Found", body: Data())
            }
        }
        defer { server.stop() }

        func makeUpdater(path: String, currentVersion: String) async -> UpdateManager {
            await withEnvironment([
                "GAUGE_UPDATE_MANIFEST_URL": "http://127.0.0.1:\(server.port)\(path)",
                "GAUGE_UPDATE_TEST_PUBKEY": pubB64,
                "GAUGE_UPDATE_CURRENT_VERSION": nil,
            ]) {
                UpdateManager(
                    config: .init(currentVersion: currentVersion, dataDir: dir, cacheDir: dir.appendingPathComponent("cache"), enableApply: false),
                    proxy: proxy
                )
            }
        }

        // 1. Valid signed manifest -> available
        let okUpdater = await makeUpdater(path: "/valid/latest.json", currentVersion: "1.0.0")
        let okStatus = await okUpdater.check(manual: true)
        #expect(okStatus.available)
        #expect(okStatus.state == .available)
        #expect(okStatus.latest == "2.1.0")
        #expect(okStatus.notes == "Native Swift release")

        // 2. Tampered manifest body -> Ed25519 signature mismatch error
        let tamperedUpdater = await makeUpdater(path: "/tampered/latest.json", currentVersion: "1.0.0")
        let tamperedStatus = await tamperedUpdater.check(manual: true)
        #expect(!tamperedStatus.available)
        #expect(tamperedStatus.state == .error)
        #expect(tamperedStatus.error.localizedCaseInsensitiveContains("signature"))

        // 3. Untrusted redirect URL -> refused by UpdateRedirectDelegate
        let redirectUpdater = await makeUpdater(path: "/redirect/latest.json", currentVersion: "1.0.0")
        let redirectStatus = await redirectUpdater.check(manual: true)
        #expect(!redirectStatus.available)
        #expect(redirectStatus.state == .error)
        #expect(redirectStatus.error.contains("refusing untrusted"))

        // 4. Invalid current semver ("dev", "1", "1.2.3.4") -> ignored without fetching
        let reqCountBefore = server.requests.count
        for badCur in ["dev", "1", "abc", "1.2.3.4"] {
            let u = await makeUpdater(path: "/valid/latest.json", currentVersion: badCur)
            let st = await u.check(manual: true)
            #expect(!st.available)
            #expect(st.state == .idle)
        }
        #expect(server.requests.count == reqCountBefore)

        // 5. Invalid manifest semver -> safely ignored (available == false)
        let badVerUpdater = await makeUpdater(path: "/badver/latest.json", currentVersion: "1.0.0")
        let badVerStatus = await badVerUpdater.check(manual: true)
        #expect(!badVerStatus.available)
        #expect(badVerStatus.state == .idle)

        // 6. Auto-download starts when canApply && autoDownload, and falls back quietly to .available on download failure
        let autoManifestJSON = """
            {
              "schema_version": 1,
              "app": "gauge",
              "version": "2.2.0",
              "notes": "Auto download test",
              "platforms": {
                "darwin-universal": {
                  "url": "http://127.0.0.1:\(server.port)/missing-auto.zip",
                  "signature": "\(Data(repeating: 1, count: 64).base64EncodedString())",
                  "sha256": "\(String(repeating: "0", count: 64))",
                  "size": 1024
                }
              }
            }
            """
        let autoManifestData = Data(autoManifestJSON.utf8)
        let autoSig = try priv.signature(for: autoManifestData).base64EncodedString()
        let autoServer = try await LoopbackHTTPServer.start { req in
            switch req.target {
            case "/latest.json": return LoopbackResponse(body: autoManifestData)
            case "/latest.json.sig": return LoopbackResponse(headers: ["Content-Type": "text/plain"], body: Data(autoSig.utf8))
            default: return LoopbackResponse(statusLine: "404 Not Found", body: Data())
            }
        }
        defer { autoServer.stop() }

        let autoUpdater: UpdateManager = await withEnvironment([
            "GAUGE_UPDATE_MANIFEST_URL": "http://127.0.0.1:\(autoServer.port)/latest.json",
            "GAUGE_UPDATE_TEST_PUBKEY": pubB64,
            "GAUGE_UPDATE_CURRENT_VERSION": nil,
        ]) {
            var cfg = UpdateManager.Config(currentVersion: "1.0.0", dataDir: dir, cacheDir: dir.appendingPathComponent("cache-auto"), enableApply: true, autoDownload: true)
            cfg.targetAppOverride = "/Applications/Gauge.app"
            return UpdateManager(config: cfg, proxy: proxy)
        }
        let firstAuto = await autoUpdater.check(manual: false)
        #expect(firstAuto.available)
        #expect(firstAuto.state == .downloading)
        // Wait briefly for the 404 background download task to settle silently back to .available
        for _ in 0..<40 {
            if await autoUpdater.currentStatus().state != .downloading { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let settled = await autoUpdater.currentStatus()
        #expect(settled.state == .available)
        #expect(settled.error.isEmpty)
        let dlCountAfterFirst = server.requests.filter { $0.target == "/missing-auto.zip" }.count
        #expect(dlCountAfterFirst == 1)

        // Repeated background check for same version does not re-trigger auto-download loop
        _ = await autoUpdater.check(manual: false)
        try await Task.sleep(for: .milliseconds(50))
        #expect(server.requests.filter { $0.target == "/missing-auto.zip" }.count == 1)
    }

    @Test("UpdateManager handoff file rejects expired payloads and enforces strict single-use consumption")
    func updateHandoffExpiryAndSingleUse() async throws {
        let dir = try makeTempDir(prefix: "gauge-handoff")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let proxy = ProxyResolver(store: store)
        let handoffURL = dir.appendingPathComponent("update-handoff.json")

        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)

        // 1. Expired handoff file is rejected and deleted on disk
        let expired = HandoffPayload(
            schemaVersion: 1, fromVersion: "1.0.0", toVersion: "1.1.0",
            createdAtMS: nowMS - 300_000, ttlMS: 120_000, appState: ["tab": .string("settings")]
        )
        try JSONCoding.encode(expired, pretty: true).write(to: handoffURL)
        let expiredMgr = UpdateManager(config: .init(currentVersion: "1.1.0", dataDir: dir, cacheDir: dir.appendingPathComponent("cache"), enableApply: false), proxy: proxy)
        #expect(await expiredMgr.takeStartupHandoff() == nil)
        #expect(!FileManager.default.fileExists(atPath: handoffURL.path))

        // 2. Valid handoff file is consumed once from disk and once from memory
        let valid = HandoffPayload(
            schemaVersion: 1, fromVersion: "1.0.0", toVersion: "1.1.0",
            createdAtMS: nowMS, ttlMS: 120_000, appState: ["tab": .string("overview"), "reopen": .bool(true)]
        )
        try JSONCoding.encode(valid, pretty: true).write(to: handoffURL)
        let validMgr = UpdateManager(config: .init(currentVersion: "1.1.0", dataDir: dir, cacheDir: dir.appendingPathComponent("cache"), enableApply: false), proxy: proxy)
        #expect(!FileManager.default.fileExists(atPath: handoffURL.path))

        let firstTake = await validMgr.takeStartupHandoff()
        #expect(firstTake == valid)
        #expect(await validMgr.takeStartupHandoff() == nil)

        // Subsequent UpdateManager instance sees no file and returns nil
        let secondMgr = UpdateManager(config: .init(currentVersion: "1.1.0", dataDir: dir, cacheDir: dir.appendingPathComponent("cache"), enableApply: false), proxy: proxy)
        #expect(await secondMgr.takeStartupHandoff() == nil)

        // Apply script retains STAGE_DIR and persists gauge-updater.log if relaunch fails
        let script = UpdateManager.applyScript
        #expect(script.contains(#"if ! /usr/bin/open "$TARGET_APP"; then"#))
        #expect(script.contains(#"Library/Logs/gauge-updater.log"#))
        let openIdx = try #require(script.range(of: #"/usr/bin/open "$TARGET_APP""#)?.lowerBound)
        let rmStageIdx = try #require(script.range(of: #"/bin/rm -rf "$STAGE_DIR""#)?.lowerBound)
        #expect(rmStageIdx > openIdx)
    }

    @Test("LaunchAgentManager enables/disables plist atomically, rejects missing executables, and ignores transient bundle paths")
    func launchAgentManagerLifecycle() throws {
        let dir = try makeTempDir(prefix: "launch-agent")
        defer { try? FileManager.default.removeItem(at: dir) }

        let agentsDir = dir.appendingPathComponent("LaunchAgents", isDirectory: true)
        let fakeBin = dir.appendingPathComponent("Gauge", isDirectory: false)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)

        let mgr = LaunchAgentManager(launchAgentsDirectory: agentsDir, executablePath: fakeBin.path)
        #expect(!mgr.isEnabled())

        try mgr.setEnabled(true)
        #expect(mgr.isEnabled())
        let data = try Data(contentsOf: mgr.plistURL)
        let rawPlist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let plist = try #require(rawPlist as? [String: Any])
        #expect(plist["Label"] as? String == LaunchAgentManager.label)
        #expect(plist["ProgramArguments"] as? [String] == [fakeBin.path])
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["KeepAlive"] as? Bool == false)
        #expect(plist["ProcessType"] as? String == "Interactive")

        // Mismatched executable path reports disabled
        let otherMgr = LaunchAgentManager(launchAgentsDirectory: agentsDir, executablePath: "/Applications/Other.app/Contents/MacOS/Other")
        #expect(!otherMgr.isEnabled())

        // Disable removes plist cleanly and is idempotent
        try mgr.setEnabled(false)
        #expect(!mgr.isEnabled())
        #expect(!FileManager.default.fileExists(atPath: mgr.plistURL.path))
        try mgr.setEnabled(false)

        // Missing executable throws without creating a dangling plist
        let missingPath = dir.appendingPathComponent("MissingGauge").path
        let missingMgr = LaunchAgentManager(launchAgentsDirectory: agentsDir, executablePath: missingPath)
        #expect(throws: LaunchAgentError.executableNotFound(missingPath)) {
            try missingMgr.setEnabled(true)
        }
        #expect(!FileManager.default.fileExists(atPath: missingMgr.plistURL.path))

        // Transient paths (mounted DMG, AppTranslocation, /tmp) fall back to /Applications/Gauge.app
        let dmgURL = URL(fileURLWithPath: "/Volumes/Gauge 0.11.4/Gauge.app")
        #expect(LaunchAgentManager.preferredExecutablePath(
            bundleURL: dmgURL,
            bundleExecutablePath: "/Volumes/Gauge 0.11.4/Gauge.app/Contents/MacOS/Gauge"
        ) == LaunchAgentManager.defaultExecutablePath)
        let translocatedURL = URL(fileURLWithPath: "/private/var/folders/xx/AppTranslocation/abc/d/Gauge.app")
        #expect(LaunchAgentManager.preferredExecutablePath(
            bundleURL: translocatedURL,
            bundleExecutablePath: "/private/var/folders/xx/AppTranslocation/abc/d/Gauge.app/Contents/MacOS/Gauge"
        ) == LaunchAgentManager.defaultExecutablePath)
    }
}

import CryptoKit
import Foundation
@testable import GaugeCore
import Security
import SQLite3
import Testing

@Suite("Crypto & SQLiteStore")
struct CryptoAndStoreTests {

    // MARK: - KeyStore

    @Test("KeyStore derives SHA-256 from GAUGE_SECRET_KEY and writes 0600 32-byte key file")
    func keyStoreEnvAndFilePermissions() async throws {
        let dir = try makeTempDir(prefix: "gauge-keystore")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keyURL = dir.appendingPathComponent("nested/gauge.key")

        // 1. GAUGE_SECRET_KEY takes precedence and hashes via SHA-256
        let envKey = try await withEnvironment(["GAUGE_SECRET_KEY": "my-secret-passphrase"]) {
            try KeyStore.loadKey(at: keyURL)
        }
        let expectedHash = Data(SHA256.hash(data: Data("my-secret-passphrase".utf8)))
        let envKeyBytes = envKey.withUnsafeBytes { Data($0) }
        #expect(envKeyBytes == expectedHash)
        #expect(!FileManager.default.fileExists(atPath: keyURL.path))

        // 2. Without env, generates 32-byte key with 0700 dir & 0600 file perms
        let generatedKey = try await withEnvironment(["GAUGE_SECRET_KEY": nil]) {
            try KeyStore.loadKey(at: keyURL)
        }
        let rawOnDisk = try Data(contentsOf: keyURL)
        #expect(rawOnDisk.count == 32)
        #expect(generatedKey.withUnsafeBytes { Data($0) } == rawOnDisk)

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: keyURL.path)
        let fileMode = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((fileMode & 0o777) == 0o600)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: keyURL.deletingLastPathComponent().path)
        let dirMode = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((dirMode & 0o777) == 0o700)

        // 3. Reloading existing key (even with trailing bytes) returns first 32 bytes
        var extended = rawOnDisk
        extended.append(contentsOf: [0xAA, 0xBB, 0xCC, 0xDD])
        try extended.write(to: keyURL)
        let reloaded = try await withEnvironment(["GAUGE_SECRET_KEY": nil]) {
            try KeyStore.loadKey(at: keyURL)
        }
        #expect(reloaded.withUnsafeBytes { Data($0) } == rawOnDisk)

        // 4. Truncated or unreadable existing key path must fail without overwriting
        let shortURL = dir.appendingPathComponent("short.key")
        let shortOrig = Data("too-short".utf8)
        try shortOrig.write(to: shortURL)
        _ = await withEnvironment(["GAUGE_SECRET_KEY": nil]) {
            #expect(throws: Error.self) { _ = try KeyStore.loadKey(at: shortURL) }
        }
        #expect(try Data(contentsOf: shortURL) == shortOrig)

        let dirPath = dir.appendingPathComponent("dir-not-file", isDirectory: true)
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
        _ = await withEnvironment(["GAUGE_SECRET_KEY": nil]) {
            #expect(throws: Error.self) { _ = try KeyStore.loadKey(at: dirPath) }
        }
    }

    // MARK: - SecretBox & Sensitive Key Boundary

    @Test("SecretBox AES-256-GCM uses enc1 nonce||ct||tag wire layout and sensitive key rules")
    func secretBoxWireLayoutAndSensitiveKeys() throws {
        let keyBytes = Data(SHA256.hash(data: Data("gauge-secret-seed".utf8)))
        let key = SymmetricKey(data: keyBytes)
        let box = SecretBox(key: key)

        // Roundtrip + wire layout check: enc1:<base64(nonce12 || ciphertext || tag16)>
        let plaintext = "1//0g_refresh_token_测试_🔐"
        let sealed = try box.seal(plaintext)
        #expect(sealed.hasPrefix("enc1:"))
        let decoded = try #require(Data(base64Encoded: String(sealed.dropFirst(5))))
        let plainBytes = Data(plaintext.utf8)
        #expect(decoded.count == 12 + plainBytes.count + 16)

        // Explicitly slice nonce(12) || ct || tag(16) wire layout
        let nonce = try AES.GCM.Nonce(data: decoded.prefix(12))
        let ct = decoded.dropFirst(12).dropLast(16)
        let tag = decoded.suffix(16)
        let reopened = try AES.GCM.open(AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag), using: key)
        #expect(reopened == plainBytes)
        #expect(try box.open(sealed) == plaintext)

        // Independent AES-GCM sealed payload with fixed 12B nonce
        let fixedNonce = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c])
        let gcmSealed = try AES.GCM.seal(Data("from-external-store".utf8), using: key, nonce: AES.GCM.Nonce(data: fixedNonce))
        var wire = Data()
        wire.append(fixedNonce)
        wire.append(gcmSealed.ciphertext)
        wire.append(gcmSealed.tag)
        let stored = "enc1:" + wire.base64EncodedString()
        #expect(try box.open(stored) == "from-external-store")

        // Plaintext passthrough & error paths
        #expect(try box.open("plain_unencrypted_value") == "plain_unencrypted_value")
        #expect(throws: Error.self) { _ = try box.open("enc1:not-valid-base64!!!") }
        #expect(throws: Error.self) { _ = try box.open("enc1:" + Data(repeating: 0, count: 16).base64EncodedString()) }
        let wrongBox = SecretBox(key: makeTestKey(seed: "wrong-key"))
        #expect(throws: Error.self) { _ = try wrongBox.open(sealed) }

        // Sensitive key boundary: all 7 keywords encrypted vs plaintext settings
        let sensitiveKeys = [
            "antigravity_refresh_token",
            "colab_refresh_token",
            "colab_cookie",
            "browser_cookies",
            "antigravity_client_secret",
            "commandcode_api_key",
            "GCP_SA_JSON",
            "db_password",
            "webhook_url",
        ]
        for k in sensitiveKeys {
            #expect(isSensitiveKey(k), "Expected sensitive: \(k)")
        }
        let plainKeys = ["app_icon", "proxy_url", "gcp_project_id", "display_layout", "gcp_currency", "antigravity_source"]
        for k in plainKeys {
            #expect(!isSensitiveKey(k), "Expected non-sensitive: \(k)")
        }
    }

    // MARK: - RS256 JWT Signing (PKCS#8 & PKCS#1)

    @Test("CryptoHelper.signRS256JWT signs valid RS256 JWTs for both PKCS#1 and PKCS#8 RSA PEM keys")
    func signRS256JWTPKCS1AndPKCS8() throws {
        // Generate an ephemeral 2048-bit RSA keypair via Security.framework
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048,
        ]
        var cfErr: Unmanaged<CFError>?
        let privateKey = try #require(SecKeyCreateRandomKey(attrs as CFDictionary, &cfErr))
        let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
        let pkcs1DER = try #require(SecKeyCopyExternalRepresentation(privateKey, &cfErr) as Data?)

        let pkcs1PEM = pemWrap(label: "RSA PRIVATE KEY", der: pkcs1DER)
        let pkcs8DER = wrapPKCS1InPKCS8(pkcs1DER)
        // Use JSON-escaped literal \n to verify service-account JSON handling too
        let pkcs8PEM = pemWrap(label: "PRIVATE KEY", der: pkcs8DER).replacingOccurrences(of: "\n", with: "\\n")

        let header = Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8)
        let payload = Data(#"{"iss":"sa@proj.iam.gserviceaccount.com","scope":"https://www.googleapis.com/auth/bigquery.readonly","aud":"https://oauth2.googleapis.com/token","iat":1700000000,"exp":1700003600}"#.utf8)

        for (name, pem) in [("PKCS#1", pkcs1PEM), ("PKCS#8", pkcs8PEM)] {
            let jwt = try CryptoHelper.signRS256JWT(headerJSON: header, payloadJSON: payload, pemPrivateKey: pem)
            let segments = jwt.split(separator: ".")
            #expect(segments.count == 3, "\(name) JWT must have 3 segments")

            let signingInput = Data("\(segments[0]).\(segments[1])".utf8)
            let sigBytes = try #require(base64URLDecode(String(segments[2])))
            var verifyErr: Unmanaged<CFError>?
            let valid = SecKeyVerifySignature(
                publicKey,
                .rsaSignatureMessagePKCS1v15SHA256,
                signingInput as CFData,
                sigBytes as CFData,
                &verifyErr
            )
            #expect(valid, "\(name) RS256 signature failed SecKeyVerifySignature")
        }

        // Reject malformed PEM
        #expect(throws: GaugeCryptoError.self) {
            _ = try CryptoHelper.signRS256JWT(headerJSON: header, payloadJSON: payload, pemPrivateKey: "not-a-pem")
        }
    }

    // MARK: - SQLiteStore Schema Compatibility & Migrations

    @Test("SQLiteStore opens existing 4-table quota.db losslessly, drops retired keys, and prunes events to 200")
    func sqliteStoreSchemaCompatibility() async throws {
        let dir = try makeTempDir(prefix: "gauge-compat-db")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("quota.db").path
        let key = makeTestKey(seed: "compat-db-key")
        let box = SecretBox(key: key)
        let sealedToken = try box.seal("1//0g_persisted_token")

        let seriesJSON = #"[{"label":"5-hour","remaining":72.5,"total":100,"unit":"%","reset_at":"2026-12-06T12:00:00Z"}]"#
        let escapedSeries = seriesJSON.replacingOccurrences(of: "'", with: "''")

        // Create existing 4-table schema and seed data directly via sqlite3
        var seedSQL = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE quota_snapshots (
                provider TEXT NOT NULL, metric TEXT NOT NULL, label TEXT NOT NULL,
                remaining REAL NOT NULL DEFAULT 0, total REAL NOT NULL DEFAULT 0,
                unit TEXT NOT NULL DEFAULT '', note TEXT NOT NULL DEFAULT '',
                kind TEXT NOT NULL DEFAULT '', account TEXT NOT NULL DEFAULT '',
                series TEXT NOT NULL DEFAULT '', reset_at INTEGER,
                status TEXT NOT NULL DEFAULT 'ok', updated_at INTEGER NOT NULL,
                PRIMARY KEY (provider, metric)
            );
            CREATE TABLE provider_runs (
                provider TEXT PRIMARY KEY, status TEXT NOT NULL DEFAULT 'idle',
                error TEXT NOT NULL DEFAULT '', last_run INTEGER, next_run INTEGER, duration_ms INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE events (
                id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER NOT NULL,
                provider TEXT NOT NULL, level TEXT NOT NULL, message TEXT NOT NULL
            );
            CREATE TABLE kv_store (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at INTEGER NOT NULL);
            INSERT INTO quota_snapshots VALUES
                ('antigravity', 'gemini_models', 'Gemini models', 72.5, 100, '%', '2 models sharing one pool', '', 'alice@example.com', '\(escapedSeries)', NULL, 'ok', 1733443200),
                ('colab', 'compute_units', 'Compute units', 48.0, 100, 'units', '', '', 'alice@example.com', '', 1733529600, 'ok', 1733443200);
            INSERT INTO provider_runs VALUES ('antigravity', 'ok', '', 1733443200, NULL, 123);
            INSERT INTO kv_store VALUES
                ('antigravity_refresh_token', '\(sealedToken)', 1733443200),
                ('app_icon', 'classic', 1733443200),
                ('browser_cookies', 'chrome', 1733443200),
                ('commandcode_api_key', 'legacy-cc', 1733443200),
                ('opendesign_control_key', 'legacy-od', 1733443200),
                ('antigravity_tier', 'legacy-tier', 1733443200),
                ('antigravity_switch', '1', 1733443200),
                ('antigravity_switch_previous_token', 'old', 1733443200),
                ('antigravity_switch_token_alice', 'old-a', 1733443200),
                ('antigravity_switch_token_2', 'old-2', 1733443200);
            """
        for i in 1...205 {
            seedSQL += "INSERT INTO events (ts, provider, level, message) VALUES (\(1733400000 + i), 'antigravity', 'info', 'event-\(i)');\n"
        }
        try RawSQLite.exec(path: dbPath, sql: seedSQL)

        let store = try SQLiteStore(path: dbPath, key: key)
        defer { Task { await store.close() } }

        // 1. Lossless read of snapshots (NULL reset_at + series JSON)
        let snaps = await store.snapshots()
        #expect(snaps.count == 2)
        let gemini = try #require(snaps.first { $0.provider == "antigravity" && $0.metric == "gemini_models" })
        #expect(gemini.resetAt == nil)
        #expect(gemini.remaining == 72.5)
        #expect(gemini.series.count == 1)
        #expect(gemini.series[0].label == "5-hour")
        #expect(gemini.series[0].resetAt != nil)

        let colab = try #require(snaps.first { $0.provider == "colab" })
        #expect(colab.resetAt == Date(timeIntervalSince1970: 1733529600))

        // 2. Runs loaded with NULL next_run preserved
        let runs = await store.runs()
        #expect(runs.count == 1)
        #expect(runs[0].provider == "antigravity")
        #expect(runs[0].nextRun == nil)
        #expect(runs[0].durationMS == 123)

        // 3. Retired keys deleted from both cache and SQLite; valid & legacy provider keys decrypted/preserved untouched
        #expect(await store.get("antigravity_refresh_token") == "1//0g_persisted_token")
        #expect(await store.get("app_icon") == "classic")
        #expect(await store.get("browser_cookies") == "chrome")
        #expect(await store.get("commandcode_api_key") == "legacy-cc")
        #expect(await store.get("opendesign_control_key") == "legacy-od")
        let expectedKeys = ["antigravity_refresh_token", "app_icon", "browser_cookies", "commandcode_api_key", "opendesign_control_key"]
        let remainingKeys = await store.keys()
        #expect(remainingKeys == expectedKeys)
        let diskKeys = try RawSQLite.queryStrings(path: dbPath, sql: "SELECT key FROM kv_store ORDER BY key;")
        #expect(diskKeys == expectedKeys)

        // 4. Events capped at 200 on read, and pruned in DB to 200 on addEvent
        let loadedEvents = await store.events(limit: 200)
        #expect(loadedEvents.count == 200)
        #expect(loadedEvents.first?.message == "event-205")
        #expect(loadedEvents.last?.message == "event-6")

        try await store.addEvent(provider: "colab", level: "info", message: "event-206")
        let afterAdd = await store.events(limit: 200)
        #expect(afterAdd.count == 200)
        #expect(afterAdd.first?.message == "event-206")

        var roDB: OpaquePointer?
        #expect(sqlite3_open_v2(dbPath, &roDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { if let roDB { sqlite3_close(roDB) } }
        let diskEventCount = try RawSQLite.queryInt64(db: try #require(roDB), sql: "SELECT COUNT(*) FROM events;")
        #expect(diskEventCount == 200)
    }

    // MARK: - Write-Through Deduplication & Stale Metric Removal

    @Test("SQLiteStore deduplicates identical writes without DB commits and prunes removed metrics")
    func sqliteStoreWriteDedupAndMetricPruning() async throws {
        let dir = try makeTempDir(prefix: "gauge-dedup")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("quota.db").path
        let store = try SQLiteStore(path: dbPath, key: makeTestKey())
        defer { Task { await store.close() } }

        // Open a separate read connection to observe PRAGMA data_version increments on actual commits
        var observer: OpaquePointer?
        #expect(sqlite3_open_v2(dbPath, &observer, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        let obs = try #require(observer)
        defer { sqlite3_close(obs) }

        let now = Date(timeIntervalSince1970: 1733443200)
        let s1 = QuotaSnapshot(provider: "antigravity", metric: "gemini_models", label: "Gemini", remaining: 80, total: 100, unit: "%", updatedAt: now)
        let s2 = QuotaSnapshot(provider: "antigravity", metric: "obsolete_metric", label: "Old", remaining: 50, total: 100, unit: "%", updatedAt: now)
        let other = QuotaSnapshot(provider: "colab", metric: "compute_units", label: "Colab", remaining: 25, total: 100, unit: "units", updatedAt: now)
        let run = ProviderRunState(provider: "antigravity", status: .ok, lastRun: now, nextRun: now.addingTimeInterval(300), durationMS: 42)

        try await store.set("antigravity_refresh_token", value: "tok-secret")
        try await store.set("app_icon", value: "gauge")
        try await store.set("proxy_url", value: "direct")
        try await store.putSnapshots(provider: "antigravity", snapshots: [s1, s2])
        try await store.putSnapshots(provider: "colab", snapshots: [other])
        try await store.putRun(run)

        // Verify sensitive vs plaintext persistence on disk
        let rawToken = try RawSQLite.queryStrings(path: dbPath, sql: "SELECT value FROM kv_store WHERE key='antigravity_refresh_token';").first
        let rawIcon = try RawSQLite.queryStrings(path: dbPath, sql: "SELECT value FROM kv_store WHERE key='app_icon';").first
        let rawProxy = try RawSQLite.queryStrings(path: dbPath, sql: "SELECT value FROM kv_store WHERE key='proxy_url';").first
        #expect(rawToken?.hasPrefix("enc1:") == true)
        #expect(rawIcon == "gauge")
        #expect(rawProxy == "direct")

        // Snapshot baseline data_version, then repeat identical writes (even reversed snapshot order)
        let vBefore = try RawSQLite.queryInt64(db: obs, sql: "PRAGMA data_version;")
        try await store.set("antigravity_refresh_token", value: "tok-secret")
        try await store.set("app_icon", value: "gauge")
        try await store.putSnapshots(provider: "antigravity", snapshots: [s2, s1])
        try await store.putRun(run)
        let vAfterDup = try RawSQLite.queryInt64(db: obs, sql: "PRAGMA data_version;")
        #expect(vAfterDup == vBefore, "Duplicate writes must not trigger SQLite write transactions")

        // putSnapshots omitting obsolete_metric removes it from both cache and SQLite while leaving colab intact
        try await store.putSnapshots(provider: "antigravity", snapshots: [s1])
        let vAfterPrune = try RawSQLite.queryInt64(db: obs, sql: "PRAGMA data_version;")
        #expect(vAfterPrune > vAfterDup)

        let metrics = await store.snapshots().map { "\($0.provider)/\($0.metric)" }
        #expect(metrics == ["antigravity/gemini_models", "colab/compute_units"])
        let diskMetrics = try RawSQLite.queryStrings(path: dbPath, sql: "SELECT provider || '/' || metric FROM quota_snapshots ORDER BY 1;")
        #expect(diskMetrics == ["antigravity/gemini_models", "colab/compute_units"])
    }

    @Test("SQLiteStore markProviderStatus, deleteSnapshots, delete, getInt defaults, and closed handle error path")
    func sqliteStoreStatusDeleteAndClosedError() async throws {
        let dir = try makeTempDir(prefix: "gauge-store-ops")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("quota.db").path
        let store = try SQLiteStore(path: dbPath, key: makeTestKey())

        try await store.putSnapshots(provider: "antigravity", snapshots: [
            QuotaSnapshot(provider: "antigravity", metric: "gemini_models", label: "Gemini", remaining: 80, total: 100, status: .ok),
        ])
        try await store.putSnapshots(provider: "colab", snapshots: [
            QuotaSnapshot(provider: "colab", metric: "compute_units", label: "Compute units", remaining: 10, total: 0, status: .ok),
        ])
        try await store.markProviderStatus(provider: "colab", status: .expiredAuth)
        #expect(await store.snapshots().first { $0.provider == "colab" }?.status == .expiredAuth)

        // deleteSnapshots removes only target provider from both memory cache and SQLite
        try await store.deleteSnapshots(provider: "colab")
        #expect(await store.snapshots().map(\.provider) == ["antigravity"])
        let diskProviders = try RawSQLite.queryStrings(path: dbPath, sql: "SELECT provider FROM quota_snapshots ORDER BY provider;")
        #expect(diskProviders == ["antigravity"])

        try await store.set("refresh_colab_minutes", value: " 45 ")
        #expect(await store.getInt("refresh_colab_minutes", defaultValue: 30) == 45)
        try await store.delete("refresh_colab_minutes")
        #expect(await store.get("refresh_colab_minutes") == nil)
        #expect(await store.getInt("refresh_colab_minutes", defaultValue: 30) == 30)

        await store.close()
        await #expect(throws: SQLiteStoreError.self) {
            try await store.set("after_close", value: "fail")
        }
    }

    // MARK: - Local ASN.1 & PEM Helpers

    private func pemWrap(label: String, der: Data) -> String {
        let b64 = der.base64EncodedString()
        var lines = ["-----BEGIN \(label)-----"]
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let end = b64.index(idx, offsetBy: 64, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[idx..<end]))
            idx = end
        }
        lines.append("-----END \(label)-----")
        return lines.joined(separator: "\n")
    }

    private func derEncode(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        let len = content.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else {
            var lenBytes: [UInt8] = []
            var rem = len
            while rem > 0 {
                lenBytes.insert(UInt8(rem & 0xFF), at: 0)
                rem >>= 8
            }
            out.append(0x80 | UInt8(lenBytes.count))
            out.append(contentsOf: lenBytes)
        }
        out.append(content)
        return out
    }

    private func wrapPKCS1InPKCS8(_ pkcs1: Data) -> Data {
        let version = derEncode(tag: 0x02, content: Data([0x00]))
        let rsaOID = derEncode(tag: 0x06, content: Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]))
        let nullElem = Data([0x05, 0x00])
        let algID = derEncode(tag: 0x30, content: rsaOID + nullElem)
        let privOctet = derEncode(tag: 0x04, content: pkcs1)
        return derEncode(tag: 0x30, content: version + algID + privOctet)
    }

    private func base64URLDecode(_ raw: String) -> Data? {
        var s = raw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem > 0 { s += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: s)
    }
}

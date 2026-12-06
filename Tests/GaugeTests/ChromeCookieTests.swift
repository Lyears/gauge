import CommonCrypto
import CryptoKit
import Foundation
import GaugeCore
@testable import GaugeProviders
import SQLite3
import Testing

@Suite("ChromeCookieReader")
struct ChromeCookieTests {

    @Test("hostKeys matches exact & parent domains and rejects sibling subdomains and TLDs")
    func hostKeysMatchingAndRejection() {
        let keys = ChromeCookieReader.hostKeys(for: "colab.clients6.google.com")
        #expect(keys == [
            "colab.clients6.google.com",
            ".colab.clients6.google.com",
            ".clients6.google.com",
            ".google.com",
        ])
        #expect(!keys.contains(".com"))
        #expect(!keys.contains("com"))
        #expect(!keys.contains("other.clients6.google.com"))
        #expect(!keys.contains(".other.google.com"))

        // Leading dots, spaces, and mixed case are normalized
        #expect(ChromeCookieReader.hostKeys(for: "  ..A.B.Example.COM ") == [
            "a.b.example.com",
            ".a.b.example.com",
            ".b.example.com",
            ".example.com",
        ])
        #expect(ChromeCookieReader.hostKeys(for: "   ").isEmpty)
        #expect(ChromeCookieReader.hostKeys(for: "...").isEmpty)
    }

    @Test("AES-128-CBC v10 decryption strips Chrome 80+ 32-byte SHA256(host_key) prefix")
    func decryptV10AndHostHashStripping() throws {
        let key = try ChromeCookieReader.deriveKey(password: "unit-test-chrome-password")
        #expect(key.count == 16)

        // Legacy v10 payload (no host hash prefix)
        let legacyCipher = try encryptV10(plaintext: Data("legacy-token-123".utf8), key: key)
        #expect(try ChromeCookieReader.decrypt(key: key, payload: legacyCipher, hostKey: ".google.com") == "legacy-token-123")

        // Chrome 80+ / DB v24+ payload: SHA256(host_key) || value
        var modernPlain = Data(SHA256.hash(data: Data(".google.com".utf8)))
        modernPlain.append(Data("modern-sapisid-xyz".utf8))
        let modernCipher = try encryptV10(plaintext: modernPlain, key: key)
        #expect(try ChromeCookieReader.decrypt(key: key, payload: modernCipher, hostKey: ".google.com") == "modern-sapisid-xyz")

        // Mismatched host_key does not strip the 32-byte prefix
        let mismatched = try ChromeCookieReader.decrypt(key: key, payload: modernCipher, hostKey: ".other.com")
        #expect(mismatched != "modern-sapisid-xyz")

        // Non-v1x raw value passes through as UTF-8
        #expect(try ChromeCookieReader.decrypt(key: key, payload: Data("plain-raw".utf8), hostKey: ".google.com") == "plain-raw")

        // Invalid block size throws decryptFailed
        #expect(throws: ChromeCookieError.self) {
            _ = try ChromeCookieReader.decrypt(key: key, payload: Data("v10short".utf8), hostKey: ".google.com")
        }
    }

    @Test("1601 microsecond epoch expiration filtering treats expires_utc == 0 as never expiring")
    func chromium1601EpochExpiry() {
        let now = Date(timeIntervalSince1970: 1_765_000_000) // Dec 2025
        #expect(!ChromeCookieReader.isExpired(0, now: now))

        let pastUnix: Int64 = 1_764_999_900
        let futureUnix: Int64 = 1_765_003_600
        #expect(ChromeCookieReader.isExpired(toChromiumUTC(unixSeconds: pastUnix), now: now))
        #expect(!ChromeCookieReader.isExpired(toChromiumUTC(unixSeconds: futureUnix), now: now))
    }

    @Test("Reads WAL-mode mock Cookies SQLite, decrypts v10+hosthash, filters expired/siblings, prefers deepest host & latest timestamp")
    func mockCookiesSQLiteWALEndToEnd() async throws {
        let dir = try makeTempDir(prefix: "gauge-chrome")
        defer { try? FileManager.default.removeItem(at: dir) }

        let profileDir = dir.appendingPathComponent("Profile 1", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)

        // Write Local State pointing to Profile 1
        let localState = #"{"profile":{"last_used":"Profile 1","info_cache":{"Default":{},"Profile 1":{}}}}"#
        try Data(localState.utf8).write(to: dir.appendingPathComponent("Local State"))

        let dbPath = profileDir.appendingPathComponent("Cookies").path
        let password = "chrome-mock-keychain-pass"
        let key = try ChromeCookieReader.deriveKey(password: password)

        // Open writer in WAL mode and disable auto-checkpoint so rows stay in Cookies-wal!
        var writerDB: OpaquePointer?
        #expect(sqlite3_open_v2(dbPath, &writerDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        let db = try #require(writerDB)
        defer { sqlite3_close(db) }

        execSQL(db, """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE cookies (
                host_key TEXT NOT NULL,
                name TEXT NOT NULL,
                value TEXT NOT NULL DEFAULT '',
                encrypted_value BLOB NOT NULL DEFAULT X'',
                expires_utc INTEGER NOT NULL,
                last_update_utc INTEGER NOT NULL
            );
            """)

        let nowSec = Int64(Date().timeIntervalSince1970)
        let futureExp = toChromiumUTC(unixSeconds: nowSec + 86_400)
        let pastExp = toChromiumUTC(unixSeconds: nowSec - 3_600)

        func insertCookie(host: String, name: String, plainValue: String = "", encrypted: Data = Data(), expires: Int64, updated: Int64) {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "INSERT INTO cookies (host_key, name, value, encrypted_value, expires_utc, last_update_utc) VALUES (?, ?, ?, ?, ?, ?);", -1, &stmt, nil) == SQLITE_OK)
            guard let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, host, -1, transient)
            sqlite3_bind_text(stmt, 2, name, -1, transient)
            sqlite3_bind_text(stmt, 3, plainValue, -1, transient)
            if encrypted.isEmpty {
                sqlite3_bind_zeroblob(stmt, 4, 0)
            } else {
                encrypted.withUnsafeBytes { ptr in
                    _ = sqlite3_bind_blob(stmt, 4, ptr.baseAddress, Int32(encrypted.count), transient)
                }
            }
            sqlite3_bind_int64(stmt, 5, expires)
            sqlite3_bind_int64(stmt, 6, updated)
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }

        // 1. Same domain (.google.com), newer last_update_utc wins for SAPISID (with Chrome 80+ SHA256(host_key))
        insertCookie(host: ".google.com", name: "SAPISID", encrypted: try encryptV10HostPrefixed("old-sapisid", host: ".google.com", key: key), expires: futureExp, updated: 100)
        insertCookie(host: ".google.com", name: "SAPISID", encrypted: try encryptV10HostPrefixed("new-sapisid", host: ".google.com", key: key), expires: futureExp, updated: 200)

        // 2. Deeper domain (colab.clients6.google.com) beats parent (.google.com) even with older timestamp!
        insertCookie(host: ".google.com", name: "SID", encrypted: try encryptV10HostPrefixed("parent-sid", host: ".google.com", key: key), expires: futureExp, updated: 999)
        insertCookie(host: "colab.clients6.google.com", name: "SID", encrypted: try encryptV10HostPrefixed("deep-sid", host: "colab.clients6.google.com", key: key), expires: futureExp, updated: 50)

        // 3. Session cookie (expires_utc == 0) never expires
        insertCookie(host: ".google.com", name: "HSID", encrypted: try encryptV10(plaintext: Data("session-hsid".utf8), key: key), expires: 0, updated: 10)

        // 4. Expired cookie must be filtered out
        insertCookie(host: ".google.com", name: "EXPIRED", encrypted: try encryptV10(plaintext: Data("dead".utf8), key: key), expires: pastExp, updated: 500)

        // 5. Sibling subdomain must be rejected
        insertCookie(host: "other.clients6.google.com", name: "SIBLING", plainValue: "nope", expires: futureExp, updated: 500)

        // 6. Plaintext cookie value (empty encrypted_value)
        insertCookie(host: ".clients6.google.com", name: "APISID", plainValue: "plain-apisid", expires: futureExp, updated: 10)

        // Confirm -wal exists and holds uncheckpointed data
        #expect(FileManager.default.fileExists(atPath: dbPath + "-wal"))

        let reader = ChromeCookieReader(baseDirectory: dir.path, passwordProvider: { password })
        let header = try await reader.header(
            domain: "colab.clients6.google.com",
            names: ["SAPISID", "SID", "HSID", "EXPIRED", "SIBLING", "APISID"]
        )
        #expect(header == "APISID=plain-apisid; HSID=session-hsid; SAPISID=new-sapisid; SID=deep-sid")
    }

    // MARK: - Helpers

    private func toChromiumUTC(unixSeconds: Int64) -> Int64 {
        (unixSeconds + 11_644_473_600) * 1_000_000
    }

    private func encryptV10(plaintext: Data, key: [UInt8]) throws -> Data {
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        let input = [UInt8](plaintext)
        var out = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var outLen = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
            key, key.count, iv, input, input.count, &out, out.count, &outLen
        )
        #expect(status == kCCSuccess)
        var result = Data("v10".utf8)
        result.append(contentsOf: out.prefix(outLen))
        return result
    }

    private func encryptV10HostPrefixed(_ value: String, host: String, key: [UInt8]) throws -> Data {
        var payload = Data(SHA256.hash(data: Data(host.utf8)))
        payload.append(Data(value.utf8))
        return try encryptV10(plaintext: payload, key: key)
    }

    private func execSQL(_ db: OpaquePointer, _ sql: String) {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if let err { sqlite3_free(err) }
        #expect(rc == SQLITE_OK)
    }
}

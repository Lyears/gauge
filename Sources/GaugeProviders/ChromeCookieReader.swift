import CommonCrypto
import CryptoKit
import Foundation
import GaugeCore
import Security
import SQLite3

public enum ChromeCookieError: Error, LocalizedError, Sendable {
    case unavailable(String), decryptFailed(String)
    public var errorDescription: String? {
        switch self {
        case .unavailable(let msg): "chrome cookies unavailable: \(msg)"
        case .decryptFailed(let msg): "chrome cookie decrypt failed: \(msg)"
        }
    }
}

/// Reads and decrypts macOS Chrome cookies using Security.framework, CommonCrypto, and SQLite3 (zero fork/exec).
public final class ChromeCookieReader: BrowserCookieSource, Sendable {
    private struct CookieRow: Sendable { let host, name, value: String, encrypted: Data, expiry, updated: Int64 }
    private struct FileStamp: Equatable, Sendable { let path: String, dbMtime, walMtime: Date?, dbSize, walSize: UInt64 }

    private actor State {
        let baseDirectory: String, profileOverride: String?, passwordProvider: @Sendable () throws -> String
        var derivedKey: [UInt8]?, cachedStamp: FileStamp?, rowCache: [String: (at: Date, rows: [CookieRow])] = [:]

        init(baseDirectory: String, profileOverride: String?, passwordProvider: @escaping @Sendable () throws -> String) {
            self.baseDirectory = baseDirectory
            self.profileOverride = profileOverride
            self.passwordProvider = passwordProvider
        }

        private func storageKey() throws -> [UInt8] {
            if let derivedKey { return derivedKey }
            let key = try ChromeCookieReader.deriveKey(password: try passwordProvider())
            derivedKey = key
            return key
        }

        func header(domain: String, names: [String]) throws -> String {
            let hostKeys = ChromeCookieReader.hostKeys(for: domain)
            guard !hostKeys.isEmpty else { throw ChromeCookieError.unavailable("empty domain") }
            let profile = (profileOverride?.isEmpty == false) ? profileOverride! : ChromeCookieReader.pickProfile(base: baseDirectory)
            let dbPath = (profile as NSString).appendingPathComponent("Cookies")
            guard FileManager.default.fileExists(atPath: dbPath) else { throw ChromeCookieError.unavailable("cookie store not found at \(dbPath)") }
            let stamp = Self.fileStamp(dbPath)
            if cachedStamp != stamp {
                cachedStamp = stamp
                rowCache.removeAll(keepingCapacity: true)
            }
            let byName = !names.isEmpty, terms = byName ? Array(Set(names)).sorted() : hostKeys
            let key = "\(byName ? "n" : "h"):\(terms.joined(separator: "\0"))", now = Date()
            let cachedRows: [CookieRow]
            if let hit = rowCache[key], now.timeIntervalSince(hit.at) < 30 { cachedRows = hit.rows }
            else {
                cachedRows = try ChromeCookieReader.querySQLite(dbPath: dbPath, column: byName ? "name" : "host_key", terms: terms)
                rowCache[key] = (now, cachedRows)
            }
            let hostSet = Set(hostKeys), allow = names.isEmpty ? nil : Set(names)
            var best: [String: CookieRow] = [:]
            for row in cachedRows where hostSet.contains(row.host) && (allow == nil || allow!.contains(row.name)) && !ChromeCookieReader.isExpired(row.expiry, now: now) {
                if let cur = best[row.name], (row.host.utf8.count, row.updated) <= (cur.host.utf8.count, cur.updated) { continue }
                best[row.name] = row
            }
            let parts: [String] = best.keys.sorted().compactMap { name in
                guard let row = best[name] else { return nil }
                let val: String? = if row.encrypted.isEmpty { row.value }
                else if let key = try? storageKey() { try? ChromeCookieReader.decrypt(key: key, payload: row.encrypted, hostKey: row.host) }
                else { nil }
                return val.flatMap { $0.isEmpty ? nil : "\(name)=\($0)" }
            }
            guard !parts.isEmpty else { throw ChromeCookieError.unavailable("no cookies for \(domain)") }
            return parts.joined(separator: "; ")
        }

        private static func fileStamp(_ dbPath: String) -> FileStamp {
            func meta(_ path: String) -> (Date?, UInt64) {
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                return (attrs?[.modificationDate] as? Date, (attrs?[.size] as? NSNumber)?.uint64Value ?? 0)
            }
            let db = meta(dbPath), wal = meta(dbPath + "-wal")
            return FileStamp(path: dbPath, dbMtime: db.0, walMtime: wal.0, dbSize: db.1, walSize: wal.1)
        }
    }

    private let state: State

    public convenience init() {
        let base = (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent("Library/Application Support/Google/Chrome")
        self.init(baseDirectory: base, profileOverride: nil, passwordProvider: Self.keychainPassword)
    }

    public init(baseDirectory: String, profileOverride: String? = nil, passwordProvider: (@Sendable () throws -> String)? = nil) {
        self.state = State(baseDirectory: baseDirectory, profileOverride: profileOverride, passwordProvider: passwordProvider ?? Self.keychainPassword)
    }

    public func header(domain: String, names: [String]) async throws -> String { try await state.header(domain: domain, names: names) }

    /// RFC 6265 exact and parent domain host_keys (rejects sibling subdomains and TLDs).
    public static func hostKeys(for domain: String) -> [String] {
        var h = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while h.hasPrefix(".") { h.removeFirst() }
        guard !h.isEmpty else { return [] }
        var keys = [h, "." + h], rest = Substring(h)
        while let dot = rest.firstIndex(of: ".") {
            rest = rest[rest.index(after: dot)...]
            if !rest.contains(".") { break }
            keys.append("." + rest)
        }
        return keys
    }

    public static func isExpired(_ expiryUTC: Int64, now: Date = Date()) -> Bool {
        expiryUTC != 0 && now > Date(timeIntervalSince1970: TimeInterval(expiryUTC / 1_000_000 - 11_644_473_600))
    }

    public static func deriveKey(password: String) throws -> [UInt8] {
        let salt = Array("saltysalt".utf8), pw = Array(password.utf8).map(Int8.init(bitPattern:))
        var key = [UInt8](repeating: 0, count: 16)
        let rc = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pw, pw.count, salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &key, 16)
        guard rc == kCCSuccess else { throw ChromeCookieError.decryptFailed("PBKDF2 status \(rc)") }
        return key
    }

    public static func decrypt(key: [UInt8], payload: Data, hostKey: String) throws -> String {
        guard payload.count >= 3, payload[payload.startIndex] == UInt8(ascii: "v"),
              payload[payload.index(after: payload.startIndex)] == UInt8(ascii: "1")
        else { return String(decoding: payload, as: UTF8.self) }
        let body = [UInt8](payload.dropFirst(3))
        guard !body.isEmpty, body.count % kCCBlockSizeAES128 == 0 else {
            throw ChromeCookieError.decryptFailed("ciphertext is not a multiple of block size")
        }
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        var out = [UInt8](repeating: 0, count: body.count + kCCBlockSizeAES128), outLen = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding), key, key.count, iv, body, body.count, &out, out.count, &outLen)
        guard status == kCCSuccess else { throw ChromeCookieError.decryptFailed("AES-CBC status \(status)") }
        var plain = Data(out.prefix(outLen))
        if plain.count > 32 && plain.prefix(32) == Data(SHA256.hash(data: Data(hostKey.utf8))) {
            plain = Data(plain.dropFirst(32))
        }
        return String(decoding: plain, as: UTF8.self)
    }

    public static func pickProfile(base: String) -> String {
        let fm = FileManager.default
        if let raw = try? Data(contentsOf: URL(fileURLWithPath: (base as NSString).appendingPathComponent("Local State"))),
           let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
           let profile = root["profile"] as? [String: Any]
        {
            let last = (profile["last_used"] as? String).flatMap { $0.isEmpty ? nil : [$0] } ?? []
            let cached = (profile["info_cache"] as? [String: Any])?.keys.sorted() ?? []
            if let hit = (last + cached).map({ (base as NSString).appendingPathComponent($0) })
                .first(where: { fm.fileExists(atPath: ($0 as NSString).appendingPathComponent("Cookies")) })
            { return hit }
        }
        return (base as NSString).appendingPathComponent("Default")
    }

    private static func keychainPassword() throws -> String {
        let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "Chrome Safe Storage", kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        for query in [base.merging([kSecAttrAccount: "Chrome"]) { _, new in new }, base] {
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data {
                var pw = String(decoding: data, as: UTF8.self)
                while pw.hasSuffix("\n") { pw.removeLast() }
                return pw
            }
        }
        throw ChromeCookieError.unavailable("keychain item not readable")
    }

    private static func querySQLite(dbPath: String, column: String, terms: [String]) throws -> [CookieRow] {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("gauge-cookies-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tmpDir) }
        for suffix in ["", "-wal", "-shm"] {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: dbPath + suffix)) else { continue }
            let dst = tmpDir.appendingPathComponent("Cookies" + suffix)
            try? data.write(to: dst, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
        }
        var db: OpaquePointer?, stmt: OpaquePointer?
        guard sqlite3_open_v2(tmpDir.appendingPathComponent("Cookies").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw ChromeCookieError.unavailable("failed to open copied cookie database")
        }
        defer { sqlite3_close(db) }
        let sql = "SELECT host_key, name, value, encrypted_value, expires_utc, last_update_utc FROM cookies WHERE \(column) IN (\(Array(repeating: "?", count: terms.count).joined(separator: ",")))"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw ChromeCookieError.unavailable(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, term) in terms.enumerated() { sqlite3_bind_text(stmt, Int32(idx + 1), term, -1, transient) }
        func text(_ col: Int32) -> String { sqlite3_column_text(stmt, col).map { String(cString: $0) } ?? "" }
        var rows: [CookieRow] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                let len = Int(sqlite3_column_bytes(stmt, 3))
                let enc = (len > 0 ? sqlite3_column_blob(stmt, 3).map { Data(bytes: $0, count: len) } : nil) ?? Data()
                rows.append(CookieRow(host: text(0), name: text(1), value: text(2), encrypted: enc, expiry: sqlite3_column_int64(stmt, 4), updated: sqlite3_column_int64(stmt, 5)))
            } else if rc == SQLITE_DONE { return rows }
            else { throw ChromeCookieError.unavailable(String(cString: sqlite3_errmsg(db))) }
        }
    }
}

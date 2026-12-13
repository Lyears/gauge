import CryptoKit
import Foundation
import Security

public enum GaugeCryptoError: Error, LocalizedError, Sendable {
    case randomGenerationFailed(OSStatus), invalidCiphertext, truncatedKeyFile(String, Int)
    case invalidPublicKey(String), invalidSignature(String), invalidPEM(String), rsaSigningFailed(String)

    public var errorDescription: String? {
        switch self {
        case .randomGenerationFailed(let st): "random generation failed (\(st))"
        case .invalidCiphertext: "ciphertext is invalid or corrupted"
        case .truncatedKeyFile(let path, let n): "read key \(path): expected at least 32 bytes, got \(n)"
        case .invalidPublicKey(let msg): "invalid public key: \(msg)"
        case .invalidSignature(let msg): "invalid signature: \(msg)"
        case .invalidPEM(let msg): "invalid PEM key: \(msg)"
        case .rsaSigningFailed(let msg): "RSA signing failed: \(msg)"
        }
    }
}

public enum KeyStore {
    /// Resolves the 32-byte at-rest encryption key:
    /// 1. GAUGE_SECRET_KEY (SHA-256)  2. Existing key file (>= 32 bytes)  3. Newly generated 32-byte key (0700/0600) only when file does not exist.
    public static func loadKey(at url: URL) throws -> SymmetricKey {
        if let env = ProcessInfo.processInfo.environment["GAUGE_SECRET_KEY"], !env.isEmpty {
            return SymmetricKey(data: Data(SHA256.hash(data: Data(env.utf8))))
        }
        do {
            let raw = try Data(contentsOf: url)
            guard raw.count >= 32 else { throw GaugeCryptoError.truncatedKeyFile(url.path, raw.count) }
            return SymmetricKey(data: raw.prefix(32))
        } catch let err as GaugeCryptoError {
            throw err
        } catch {
            let nsErr = error as NSError
            let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError
            let isNotFound = (nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFileReadNoSuchFileError)
                || (nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(ENOENT))
                || (underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(ENOENT))
            guard isNotFound else { throw error }
        }
        let keyData = try CryptoHelper.randomBytes(count: 32)
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard fm.createFile(atPath: url.path, contents: keyData, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        return SymmetricKey(data: keyData)
    }
}

/// AES-256-GCM sealer/opener using the `enc1:<base64(nonce12 || ciphertext || tag16)>` wire format.
public struct SecretBox: Sendable {
    public static let encPrefix = "enc1:"
    private let key: SymmetricKey

    public init(key: SymmetricKey) { self.key = key }

    public func seal(_ plain: String) throws -> String {
        guard let combined = try AES.GCM.seal(Data(plain.utf8), using: key).combined else {
            throw GaugeCryptoError.invalidCiphertext
        }
        return Self.encPrefix + combined.base64EncodedString()
    }

    public func open(_ stored: String) throws -> String {
        guard stored.hasPrefix(Self.encPrefix) else { return stored }
        let encoded = String(stored.dropFirst(Self.encPrefix.count))
        guard let raw = Data(base64Encoded: encoded), raw.count >= 28 else { throw GaugeCryptoError.invalidCiphertext }
        return String(decoding: try AES.GCM.open(AES.GCM.SealedBox(combined: raw), using: key), as: UTF8.self)
    }
}

/// Reports whether a kv_store key must be encrypted at rest.
public func isSensitiveKey(_ key: String) -> Bool {
    let lower = key.lowercased()
    return ["token", "cookie", "secret", "key", "json", "password", "webhook"].contains { lower.contains($0) }
}

public enum CryptoHelper {
    public static func decodeEd25519PublicKey(_ publicKeyBase64: String) throws -> Curve25519.Signing.PublicKey {
        guard let raw = Data(base64Encoded: publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw GaugeCryptoError.invalidPublicKey("invalid base64")
        }
        guard raw.count == 32 else { throw GaugeCryptoError.invalidPublicKey("must be 32 bytes, got \(raw.count)") }
        return try Curve25519.Signing.PublicKey(rawRepresentation: raw)
    }

    public static func verifyEd25519(publicKey: Curve25519.Signing.PublicKey, message: Data, signatureBase64: String) throws {
        guard let sig = Data(base64Encoded: signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw GaugeCryptoError.invalidSignature("invalid base64")
        }
        guard sig.count == 64 else { throw GaugeCryptoError.invalidSignature("must be 64 bytes, got \(sig.count)") }
        guard publicKey.isValidSignature(sig, for: message) else { throw GaugeCryptoError.invalidSignature("signature mismatch") }
    }

    // MARK: - RS256 JWT Signing (Google Service Account PKCS#8 & PKCS#1 PEM)

    public static func signRS256JWT(headerJSON: Data, payloadJSON: Data, pemPrivateKey: String) throws -> String {
        let pkcs1DER = try extractPKCS1RSAPrivateKey(fromPEM: pemPrivateKey)
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        var cfError: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(pkcs1DER as CFData, attrs as CFDictionary, &cfError) else {
            throw GaugeCryptoError.invalidPEM(cfError?.takeRetainedValue().localizedDescription ?? "SecKeyCreateWithData failed")
        }
        let signingInput = "\(base64URLEncode(headerJSON)).\(base64URLEncode(payloadJSON))"
        guard let sig = SecKeyCreateSignature(secKey, .rsaSignatureMessagePKCS1v15SHA256, Data(signingInput.utf8) as CFData, &cfError) as Data? else {
            throw GaugeCryptoError.rsaSigningFailed(cfError?.takeRetainedValue().localizedDescription ?? "SecKeyCreateSignature failed")
        }
        return "\(signingInput).\(base64URLEncode(sig))"
    }

    /// Strips PKCS#8 PrivateKeyInfo wrapper if present so SecKeyCreateWithData receives PKCS#1 RSAPrivateKey DER.
    public static func extractPKCS1RSAPrivateKey(fromPEM pem: String) throws -> Data {
        var inBody = false, header = "", body = ""
        for raw in pem.replacingOccurrences(of: "\\n", with: "\n").components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("-----BEGIN ") && line.hasSuffix("-----") {
                inBody = true
                header = line
            } else if line.hasPrefix("-----END ") {
                break
            } else if inBody {
                body.append(line)
            }
        }
        guard let der = Data(base64Encoded: body), !der.isEmpty else {
            throw GaugeCryptoError.invalidPEM("missing or malformed PEM body")
        }
        if header.contains("RSA PRIVATE KEY") { return der }
        if header.contains("PRIVATE KEY") { return try unwrapPKCS8RSAPrivateKey(der) }
        return (try? unwrapPKCS8RSAPrivateKey(der)) ?? der
    }

    private static func unwrapPKCS8RSAPrivateKey(_ der: Data) throws -> Data {
        let rsaOID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
        var cursor = 0, inner = 0, algCursor = 0
        let outer = try readDERElement(der, offset: &cursor, expectedTag: 0x30)
        _ = try readDERElement(outer, offset: &inner, expectedTag: 0x02) // version
        let algSeq = try readDERElement(outer, offset: &inner, expectedTag: 0x30)
        guard Array(try readDERElement(algSeq, offset: &algCursor, expectedTag: 0x06)) == rsaOID else {
            throw GaugeCryptoError.invalidPEM("service account key is not RSA")
        }
        return try readDERElement(outer, offset: &inner, expectedTag: 0x04)
    }

    private static func readDERElement(_ data: Data, offset: inout Int, expectedTag: UInt8) throws -> Data {
        let bytes = [UInt8](data)
        guard offset < bytes.count, bytes[offset] == expectedTag else { throw GaugeCryptoError.invalidPEM("unexpected ASN.1 tag") }
        offset += 1
        guard offset < bytes.count else { throw GaugeCryptoError.invalidPEM("truncated ASN.1 length") }
        let first = bytes[offset]
        offset += 1
        let length: Int
        if first & 0x80 == 0 {
            length = Int(first)
        } else {
            let count = Int(first & 0x7F)
            guard (1...4).contains(count), offset + count <= bytes.count else { throw GaugeCryptoError.invalidPEM("invalid ASN.1 length") }
            length = bytes[offset..<(offset + count)].reduce(0) { ($0 << 8) | Int($1) }
            offset += count
        }
        guard length >= 0, offset + length <= bytes.count else { throw GaugeCryptoError.invalidPEM("truncated ASN.1 payload") }
        defer { offset += length }
        return Data(bytes[offset..<(offset + length)])
    }

    // MARK: - Hashes & Random Encodings

    public static func shortFingerprint(_ parts: String...) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for part in parts {
            for byte in part.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x100000001b3
            }
        }
        return String(format: "%016llx", hash)
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else { throw GaugeCryptoError.randomGenerationFailed(status) }
        return Data(bytes)
    }

    public static func randomBase64URL(byteCount: Int) throws -> String {
        base64URLEncode(try randomBytes(count: byteCount))
    }
}

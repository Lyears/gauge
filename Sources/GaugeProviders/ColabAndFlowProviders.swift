import CryptoKit
import Foundation
import GaugeCore

enum GoogleWebSession {
    struct Spec: Sendable {
        let provider, prefix, cookieDomain, origin, defaultEndpoint, defaultAPIKey: String
        let apiKeySetting: String?
        var cookieKey: String { "\(prefix)_cookie" }
    }

    static let cookieNames: [String] = [
        "SID", "HSID", "SSID", "APISID", "SAPISID", "__Secure-1PSID", "__Secure-3PSID",
        "__Secure-1PAPISID", "__Secure-3PAPISID", "__Secure-1PSIDTS", "__Secure-3PSIDTS",
        "LSID", "OSID", "__Secure-OSID", "SIDCC", "__Secure-1PSIDCC", "__Secure-3PSIDCC",
    ]
    private static let browserUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0 Safari/537.36"

    static func resolveCookie(deps: ProviderDeps, domain: String, settingKey: String) async -> String {
        ProviderDeps.firstNonEmpty(await deps.browserCookieHeader(domain: domain, names: cookieNames) ?? "", await deps.setting(settingKey))
    }

    static func hasFreshCredentials(deps: ProviderDeps, spec: Spec) async -> Bool {
        guard await deps.setting("\(spec.prefix)_auth_state") == "expired" else { return false }
        let cookie = await resolveCookie(deps: deps, domain: spec.cookieDomain, settingKey: spec.cookieKey)
        guard !cookie.isEmpty else { return false }
        return await deps.setting("\(spec.prefix)_cookie_fp") != CryptoHelper.shortFingerprint(cookie)
    }

    static func sapisidAuth(cookieHeader: String, origin: String, now: Date = Date()) throws -> String {
        let jar = Dictionary(cookieHeader.split(separator: ";").compactMap { part -> (String, String)? in
            let t = part.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.firstIndex(of: "=").map { (String(t[..<$0]), String(t[t.index(after: $0)...])) }
        }, uniquingKeysWith: { _, new in new })
        guard let sapisid = jar["SAPISID"], !sapisid.isEmpty else { throw ProviderError.expiredAuth("SAPISID cookie missing") }
        let ts = Int64(now.timeIntervalSince1970)
        return [("SAPISIDHASH", sapisid), ("SAPISID1PHASH", ProviderDeps.firstNonEmpty(jar["__Secure-1PAPISID"] ?? "", sapisid)),
                ("SAPISID3PHASH", ProviderDeps.firstNonEmpty(jar["__Secure-3PAPISID"] ?? "", sapisid))].map { label, val in
            let digest = Insecure.SHA1.hash(data: Data("\(ts) \(val) \(origin)".utf8)).map { String(format: "%02x", $0) }.joined()
            return "\(label) \(ts)_\(digest)"
        }.joined(separator: " ")
    }

    static func collect(deps: ProviderDeps, manual: Bool, spec: Spec, build: (Data) throws -> [QuotaSnapshot]) async throws -> [QuotaSnapshot] {
        let cookie = await resolveCookie(deps: deps, domain: spec.cookieDomain, settingKey: spec.cookieKey)
        guard !cookie.isEmpty else { throw ProviderError.notConfigured("no cookie; enable browser cookies or paste \(spec.cookieKey)") }
        let fp = CryptoHelper.shortFingerprint(cookie), authStateKey = "\(spec.prefix)_auth_state", fpKey = "\(spec.prefix)_cookie_fp"
        let authState = await deps.setting(authStateKey)
        if !manual, authState == "expired" {
            if await deps.setting(fpKey) == fp {
                throw ProviderError.expiredAuth(await deps.usesBrowserCookies() ? "waiting for Chrome to refresh Google session" : "session paused, update the cookie")
            }
            try? await deps.store.delete(authStateKey)
        }
        let endpoint = await deps.settingDefault("\(spec.prefix)_endpoint", default: spec.defaultEndpoint)
        let apiKey = if let key = spec.apiKeySetting { await deps.settingDefault(key, default: spec.defaultAPIKey) } else { spec.defaultAPIKey }
        let auth = try sapisidAuth(cookieHeader: cookie, origin: spec.origin)
        guard let url = URL(string: endpoint) else { throw ProviderError.invalidResponse("\(spec.prefix): invalid endpoint URL") }
        let req = URLRequest.make(url: url, method: "POST", body: Data("[null,1]".utf8), headers: [
            "Content-Type": "application/json+protobuf", "Authorization": auth, "Origin": spec.origin,
            "Referer": spec.origin + "/", "X-Goog-Api-Key": apiKey, "X-Goog-AuthUser": "0",
            "X-User-Agent": "grpc-web-javascript/0.1", "Cookie": cookie, "User-Agent": browserUA,
        ])
        let (body, http) = try await HTTPClientHelper.doData(session: await deps.session(), request: req, maxBytes: 1 << 20)
        switch http.statusCode {
        case 200:
            if !authState.isEmpty {
                try? await deps.store.delete(authStateKey)
                try? await deps.store.delete(fpKey)
            }
            var out = try build(body)
            await deps.tagSession(provider: spec.provider, cookie: cookie, snapshots: &out)
            return out
        case 401, 403:
            try? await deps.store.set(authStateKey, value: "expired")
            try? await deps.store.set(fpKey, value: fp)
            throw ProviderError.expiredAuth(await deps.usesBrowserCookies()
                ? "waiting for Chrome to refresh Google session (HTTP \(http.statusCode))"
                : "HTTP \(http.statusCode): \(HTTPClientHelper.snippet(body))")
        case 429: throw ProviderError.rateLimited("HTTP 429: \(HTTPClientHelper.snippet(body))")
        default: throw ProviderError.httpStatus(http.statusCode, "\(spec.prefix): \(HTTPClientHelper.snippet(body))")
        }
    }

    static func decodeReply(_ body: Data, prefix: String) throws -> [JSONValue] {
        guard let fields = try? JSONCoding.decode([JSONValue].self, from: body) else { throw ProviderError.invalidResponse("\(prefix): decode failed") }
        guard fields.count >= 2 else { throw ProviderError.invalidResponse("\(prefix): unexpected reply with \(fields.count) fields") }
        return fields
    }
}

public struct ColabProvider: RecoverableProvider, Sendable {
    public let name = "colab", title = "Colab"
    public let defaultInterval: TimeInterval = 30 * 60
    private static let spec = GoogleWebSession.Spec(
        provider: "colab", prefix: "colab", cookieDomain: "colab.clients6.google.com", origin: "https://colab.research.google.com",
        defaultEndpoint: "https://colab.clients6.google.com/$rpc/google.internal.colab.v1.UserInfoService/GetUserInfo",
        defaultAPIKey: "AIzaSyA2BvntLwNwFthUB4w6_Bhn0cMlVHwyaHc", apiKeySetting: nil
    )
    public init() {}
    public func hasFreshCredentials(deps: ProviderDeps) async -> Bool { await GoogleWebSession.hasFreshCredentials(deps: deps, spec: Self.spec) }

    public func collect(deps: ProviderDeps, manual: Bool) async throws -> [QuotaSnapshot] {
        try await GoogleWebSession.collect(deps: deps, manual: manual, spec: Self.spec) { body in
            let (balance, accelerators) = try Self.parseUserInfo(body), now = Date()
            var out = [QuotaSnapshot(provider: name, metric: "compute_units", label: "Compute units", remaining: balance, unit: "units", status: balance <= 0 ? .warning : .ok, updatedAt: now)]
            if !accelerators.isEmpty {
                out.append(QuotaSnapshot(provider: name, metric: "available_accelerators", label: "Accelerators available", remaining: Double(accelerators.count), note: accelerators.joined(separator: " · "), kind: "note", status: .ok, updatedAt: now))
            }
            return out
        }
    }

    static func parseUserInfo(_ body: Data) throws -> (balance: Double, accelerators: [String]) {
        let fields = try GoogleWebSession.decodeReply(body, prefix: "colab")
        guard case .number(let balance) = fields[1] else { throw ProviderError.invalidResponse("colab: balance field is not a number") }
        var accelerators: [String] = []
        if fields.count > 2, case .array(let groups) = fields[2] {
            for case .array(let group) in groups {
                for case .array(let items) in group {
                    let strings = items.compactMap { if case .string(let s) = $0 { s } else { nil } }
                    if strings.count == items.count { accelerators.append(contentsOf: strings) }
                }
            }
        }
        return (balance, accelerators)
    }
}

public struct GoogleFlowProvider: RecoverableProvider, Sendable {
    public let name = "google-flow", title = "Google Flow"
    public let defaultInterval: TimeInterval = 30 * 60
    private static let spec = GoogleWebSession.Spec(
        provider: "google-flow", prefix: "flow", cookieDomain: "aisandbox-pa.clients6.google.com", origin: "https://flow.google.com",
        defaultEndpoint: "https://aisandbox-pa.clients6.google.com/$rpc/google.internal.labs.aisandbox.proto.videofx.v1.VideoFxService/GetCredits",
        defaultAPIKey: "AIzaSyBAJFcGewaFGLzed-O3e9LjJlUUWTbp83Q", apiKeySetting: "flow_api_key"
    )
    public init() {}
    public func hasFreshCredentials(deps: ProviderDeps) async -> Bool { await GoogleWebSession.hasFreshCredentials(deps: deps, spec: Self.spec) }

    public func collect(deps: ProviderDeps, manual: Bool) async throws -> [QuotaSnapshot] {
        try await GoogleWebSession.collect(deps: deps, manual: manual, spec: Self.spec) { body in
            let bal = try Self.parseCredits(body)
            return [QuotaSnapshot(
                provider: name, metric: "flow_credits", label: "Video credits", remaining: bal.remaining, total: bal.total,
                unit: "credits", resetAt: bal.resetAt, status: (bal.total > 0 && bal.remaining <= bal.total * 0.05) ? .warning : .ok, updatedAt: Date()
            )]
        }
    }

    static func parseCredits(_ body: Data) throws -> (total: Double, remaining: Double, resetAt: Date?) {
        let fields = try GoogleWebSession.decodeReply(body, prefix: "flow")
        let total = if case .number(let t) = fields[0] { t } else { 0.0 }
        var remaining = if case .number(let r) = fields[max(1, fields.count - 2)] { r } else { 0.0 }
        if remaining == 0 && total > 0 { remaining = total }
        let resetAt: Date? = if case .array(let arr) = fields.last, case .string(let ts) = arr.first, let sec = Int64(ts) {
            Date(timeIntervalSince1970: TimeInterval(sec))
        } else { nil }
        return (total, remaining, resetAt)
    }
}

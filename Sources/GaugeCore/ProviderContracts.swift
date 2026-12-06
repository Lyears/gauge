import Foundation

// MARK: - Provider Errors & Protocols

public enum ProviderError: Error, LocalizedError, Sendable {
    case notConfigured(String), expiredAuth(String), rateLimited(String)
    case httpStatus(Int, String), network(String), invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured(let m): m.isEmpty ? "not configured" : "not configured: \(m)"
        case .expiredAuth(let m): m.isEmpty ? "credential rejected" : "credential rejected: \(m)"
        case .rateLimited(let m): m.isEmpty ? "rate limited" : "rate limited: \(m)"
        case .httpStatus(let code, let m): "HTTP \(code): \(m)"
        case .network(let m), .invalidResponse(let m): m
        }
    }

    public var isNotConfigured: Bool { if case .notConfigured = self { true } else { false } }
    public var isExpiredAuth: Bool { if case .expiredAuth = self { true } else { false } }
    public var isRateLimited: Bool { if case .rateLimited = self { true } else { false } }
    public var staleStatus: QuotaStatus { isExpiredAuth ? .expiredAuth : .error }
}

public protocol QuotaProvider: Sendable {
    var name: String { get }
    var title: String { get }
    var defaultInterval: TimeInterval { get }
    func collect(deps: ProviderDeps, manual: Bool) async throws -> [QuotaSnapshot]
}

public protocol RecoverableProvider: QuotaProvider {
    /// Inspects local state only (never hits upstream) to detect rotated credentials.
    func hasFreshCredentials(deps: ProviderDeps) async -> Bool
}

public protocol BrowserCookieSource: Sendable {
    func header(domain: String, names: [String]) async throws -> String
}

public enum AuthSource: Hashable, Sendable {
    case antigravity(slot: Int), gcp
    public var rawKey: String {
        switch self {
        case .antigravity(let slot): slot <= 1 ? "antigravity" : "antigravity-\(slot)"
        case .gcp: "gcp"
        }
    }
}

public struct AuthToken: Equatable, Sendable {
    public var token: String
    public var headers: [String: String] = [:]
}

// MARK: - Constants & Multi-Instance Registry

public enum AntigravityConstants {
    public static let clientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    public static let clientSecret = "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"
    public static let scopes = [
        "https://www.googleapis.com/auth/cloud-platform",
        "https://www.googleapis.com/auth/userinfo.email",
        "https://www.googleapis.com/auth/userinfo.profile",
        "https://www.googleapis.com/auth/cclog",
        "https://www.googleapis.com/auth/experimentsandconfigs",
    ]
    public static let maxAccounts = 3, ideAccountKey = "antigravity_ide_account", sessionAvatarSlot = "web"
    public static let tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
    public static let userInfoEndpoint = URL(string: "https://www.googleapis.com/oauth2/v3/userinfo")!
    public static let listAccountsEndpoint = URL(string: "https://accounts.google.com/ListAccounts?gpsia=1&source=ChromiumBrowser&json=standard")!

    public static func refreshKey(slot: Int) -> String { slot <= 1 ? "antigravity_refresh_token" : "antigravity_refresh_token_\(slot)" }
    public static func accountKey(slot: Int) -> String { "antigravity_account_\(slot)" }
    public static func sessionAccountKey(provider: String) -> String { "\(provider)_session_account" }
}

/// Flat JSON representation storing account identity fields alongside a credential fingerprint (`fp`).
public struct StoredIdentity: Codable, Equatable, Sendable {
    public var account = QuotaAccount()
    public var fp = ""
    enum ExtraKeys: String, CodingKey { case fp }
}

extension StoredIdentity {
    public init(from decoder: Decoder) throws {
        account = try QuotaAccount(from: decoder)
        fp = try decoder.container(keyedBy: ExtraKeys.self).decodeIfPresent(String.self, forKey: .fp) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        try account.encode(to: encoder)
        if !fp.isEmpty {
            var extra = encoder.container(keyedBy: ExtraKeys.self)
            try extra.encode(fp, forKey: .fp)
        }
    }
}

public struct InstanceSpec: Equatable, Hashable, Sendable {
    public var provider, baseKey, label: String
}

public enum InstanceRegistry {
    public static let maxInstances = 3
    public static let specs = [
        InstanceSpec(provider: "commandcode", baseKey: "commandcode_api_key", label: "API key"),
        InstanceSpec(provider: "opendesign", baseKey: "opendesign_control_key", label: "Control key"),
    ]

    public static func spec(for provider: String) -> InstanceSpec? { specs.first { $0.provider == provider } }
    public static func instanceKey(base: String, slot: Int) -> String { slot <= 1 ? base : "\(base)_\(slot)" }
    public static func instanceNameKey(provider: String, slot: Int) -> String { "\(provider)_account_\(slot)" }
    public static func metricWithSlot(_ metric: String, slot: Int) -> String { slot <= 1 ? metric : "\(metric)@\(slot)" }

    public static func activeInstanceSlots(baseKey: String, store: any QuotaStore) async -> [Int] {
        var slots = [1]
        for slot in 2...maxInstances where !((try? await store.get(instanceKey(base: baseKey, slot: slot))) ?? "").isEmpty { slots.append(slot) }
        return slots
    }

    public static func stampInstance(_ snapshots: inout [QuotaSnapshot], provider: String, slot: Int, user: String, store: any QuotaStore) async {
        let name = !user.isEmpty ? user : (slot > 1 ? ((try? await store.get(instanceNameKey(provider: provider, slot: slot))) ?? "") : "")
        for i in snapshots.indices {
            if slot > 1 { snapshots[i].metric = metricWithSlot(snapshots[i].metric, slot: slot) }
            if !name.isEmpty { snapshots[i].account = name }
        }
    }

    private static func requireSpec(_ provider: String) throws -> InstanceSpec {
        guard let spec = spec(for: provider) else { throw ProviderError.invalidResponse("this source does not support extra instances") }
        return spec
    }

    public static func createInstanceSlot(provider: String, name: String, store: any QuotaStore) async throws -> Int {
        let spec = try requireSpec(provider), trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ProviderError.invalidResponse("an account name is required") }
        for slot in 2...maxInstances {
            let n = (try? await store.get(instanceNameKey(provider: spec.provider, slot: slot))) ?? ""
            let c = (try? await store.get(instanceKey(base: spec.baseKey, slot: slot))) ?? ""
            if n.isEmpty && c.isEmpty {
                try await store.set(instanceNameKey(provider: spec.provider, slot: slot), value: trimmed)
                return slot
            }
        }
        throw ProviderError.invalidResponse("three instances is the limit")
    }

    public static func deleteInstanceSlot(provider: String, slot: Int, store: any QuotaStore) async throws {
        let spec = try requireSpec(provider)
        guard (2...maxInstances).contains(slot) else { throw ProviderError.invalidResponse("invalid slot") }
        try await store.delete(instanceNameKey(provider: spec.provider, slot: slot))
        try await store.delete(instanceKey(base: spec.baseKey, slot: slot))
    }
}

// MARK: - Shared HTTP Helper

public enum HTTPClientHelper {
    public static func doData(session: URLSession, request: URLRequest, maxBytes: Int = 4 << 20) async throws -> (Data, HTTPURLResponse) {
        var req = request
        if req.value(forHTTPHeaderField: "User-Agent") == nil { req.setValue("gauge/1.0", forHTTPHeaderField: "User-Agent") }
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await session.data(for: req) }
        catch { throw ProviderError.network(error.localizedDescription) }
        guard let http = response as? HTTPURLResponse else { throw ProviderError.invalidResponse("non-HTTP response") }
        return (data.count > maxBytes ? Data(data.prefix(maxBytes)) : data, http)
    }

    public static func doJSON<T: Decodable>(session: URLSession, request: URLRequest, as type: T.Type = T.self) async throws -> T {
        var req = request
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, http) = try await doData(session: session, request: req)
        switch http.statusCode {
        case 401, 403: throw ProviderError.expiredAuth("HTTP \(http.statusCode): \(snippet(data))")
        case 429: throw ProviderError.rateLimited("HTTP 429: \(snippet(data))")
        case 300...: throw ProviderError.httpStatus(http.statusCode, snippet(data))
        default: break
        }
        do { return try JSONCoding.decode(T.self, from: data) }
        catch { throw ProviderError.invalidResponse("decode response: \(error.localizedDescription)") }
    }

    public static func snippet(_ data: Data, limit: Int = 300) -> String {
        let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.count > limit ? String(s.prefix(limit)) + "…" : s
    }
}

// MARK: - ProviderDeps Actor

public actor ProviderDeps {
    public let store: any QuotaStore
    public let proxy: ProxyResolver
    public let browserCookies: (any BrowserCookieSource)?

    private struct CredMaterial { var refreshToken = "", clientID = "", clientSecret = "", saJSON = "", quotaProject = "", fingerprint = "" }
    private struct OAuthTokenReply: Decodable {
        let access_token, error, error_description: String?
        let expires_in: Int?
    }

    private static let minIntervals: [String: TimeInterval] = [
        "antigravity": 300, "colab": 1800, "google-flow": 1800,
        "gcp-monitoring": 600, "gcp-billing": 3600, "commandcode": 120, "opendesign": 120,
    ]

    private var tokenCache: [String: (value: String, expires: Date)] = [:]
    private var accountsList: [QuotaAccount] = []
    private var avatarByteCache: [String: Data] = [:]

    public init(store: any QuotaStore, proxy: ProxyResolver? = nil, browserCookies: (any BrowserCookieSource)? = nil) {
        self.store = store
        self.proxy = proxy ?? ProxyResolver(store: store)
        self.browserCookies = browserCookies
    }

    // MARK: - Settings, Scheduling & Network

    public func setting(_ key: String) async -> String { (try? await store.get(key)) ?? "" }

    public func settingDefault(_ key: String, default fallback: String) async -> String {
        let v = await setting(key)
        return v.isEmpty ? fallback : v
    }

    public func settingFloat(_ key: String, default fallback: Double) async -> Double {
        guard let f = Double(await setting(key)), f.isFinite else { return fallback }
        return f
    }

    public func intervalOverride(for provider: String, default fallback: TimeInterval) async -> TimeInterval {
        guard let minutes = Int(await setting("refresh_\(provider)_minutes")), minutes > 0 else { return fallback }
        return max(TimeInterval(minutes) * 60, Self.minIntervals[provider] ?? 0)
    }

    public func session() async -> URLSession { await proxy.session() }
    public nonisolated func localDirectSession() -> URLSession { proxy.localDirectSession() }

    public func usesBrowserCookies() async -> Bool {
        guard browserCookies != nil else { return false }
        return await settingDefault("browser_cookies", default: "chrome") == "chrome"
    }

    public func browserCookieHeader(domain: String, names: [String]) async -> String? {
        guard await usesBrowserCookies(), let browserCookies else { return nil }
        return try? await browserCookies.header(domain: domain, names: names)
    }

    // MARK: - Accounts & Avatars

    public func accounts() -> [QuotaAccount] { accountsList }

    public func setAccounts(_ list: [QuotaAccount]) async {
        accountsList = enrichAvatars(list)
        if let raw = try? JSONCoding.encodeString(accountsList) { try? await store.set("accounts_cache", value: raw) }
    }

    public func loadCachedAccounts() async {
        guard let raw = try? await store.get("accounts_cache"), !raw.isEmpty,
              let list = try? JSONCoding.decode([QuotaAccount].self, from: raw), !list.isEmpty else { return }
        accountsList = enrichAvatars(list)
    }

    private func enrichAvatars(_ list: [QuotaAccount]) -> [QuotaAccount] {
        list.map { acc in
            var copy = acc
            if copy.avatarData == nil && !copy.picture.isEmpty { copy.avatarData = decodeAndCacheAvatar(copy.picture) }
            return copy
        }
    }

    /// Returns decoded avatar image bytes for slotKey ("1", "2", "3", or "web").
    public func avatarData(forSlotKey slotKey: String) async -> Data? {
        var picture = ""
        if slotKey == AntigravityConstants.sessionAvatarSlot {
            for p in ["google-flow", "colab"] where picture.isEmpty {
                picture = await Self.readIdentity(key: AntigravityConstants.sessionAccountKey(provider: p), store: store).account.picture
            }
        } else if let slot = Int(slotKey), let acc = accountsList.first(where: { $0.slot == slot }) {
            if let cached = acc.avatarData { return cached }
            picture = acc.picture
        }
        guard !picture.isEmpty else { return nil }
        if let decoded = decodeAndCacheAvatar(picture) { return decoded }
        guard let (_, data) = await fetchAvatarResponse(picture) else { return nil }
        avatarByteCache[picture] = data
        return data
    }

    private func fetchAvatarDataURI(_ rawURL: String) async -> String {
        guard let (mime, bytes) = await fetchAvatarResponse(rawURL) else { return rawURL }
        let uri = "data:\(mime);base64,\(bytes.base64EncodedString())"
        avatarByteCache[uri] = bytes
        return uri
    }

    private func decodeAndCacheAvatar(_ picture: String) -> Data? {
        if let cached = avatarByteCache[picture] { return cached }
        guard picture.hasPrefix("data:"), let range = picture.range(of: ";base64,"),
              let data = Data(base64Encoded: String(picture[range.upperBound...])) else { return nil }
        avatarByteCache[picture] = data
        return data
    }

    private func fetchAvatarResponse(_ rawURL: String) async -> (String, Data)? {
        guard rawURL.hasPrefix("https://"), let url = URL(string: rawURL),
              url.host?.lowercased().hasSuffix(".googleusercontent.com") == true else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, http) = try? await HTTPClientHelper.doData(session: await session(), request: req, maxBytes: 512 << 10),
              http.statusCode == 200, !data.isEmpty,
              let media = http.value(forHTTPHeaderField: "Content-Type"), media.lowercased().hasPrefix("image/") else { return nil }
        return (media, data)
    }

    // MARK: - Google Auth (Independent Antigravity & GCP Chains)

    public func flushTokens() { tokenCache.removeAll() }

    public func googleAuth(scopes: [String], source: AuthSource) async throws -> AuthToken {
        let creds = try await resolveCreds(source: source)
        let headers = (creds.saJSON.isEmpty && !creds.quotaProject.isEmpty) ? ["x-goog-user-project": creds.quotaProject] : [:]
        let key = "\(scopes.joined(separator: ","))|\(source.rawKey)|\(creds.fingerprint)"
        if let cached = tokenCache[key], Date() < cached.expires.addingTimeInterval(-60) {
            return AuthToken(token: cached.value, headers: headers)
        }
        let (tok, expires): (String, Date)
        if creds.saJSON.isEmpty {
            let body = try JSONSerialization.data(withJSONObject: [
                "grant_type": "refresh_token", "refresh_token": creds.refreshToken,
                "client_id": creds.clientID, "client_secret": creds.clientSecret,
            ])
            (tok, expires) = try await exchangeOAuthToken(AntigravityConstants.tokenEndpoint, "application/json", body, "refresh_token grant")
        } else {
            (tok, expires) = try await mintServiceAccountToken(saJSON: creds.saJSON, scopes: scopes)
        }
        tokenCache[key] = (tok, expires)
        return AuthToken(token: tok, headers: headers)
    }

    private func resolveCreds(source: AuthSource) async throws -> CredMaterial {
        var c = CredMaterial()
        switch source {
        case .antigravity(let slot):
            c.refreshToken = await setting(AntigravityConstants.refreshKey(slot: slot))
            c.clientID = await settingDefault("antigravity_client_id", default: AntigravityConstants.clientID)
            c.clientSecret = await settingDefault("antigravity_client_secret", default: AntigravityConstants.clientSecret)
        case .gcp:
            let adc = await loadADC()
            c.saJSON = Self.firstNonEmpty(await setting("gcp_sa_json"), adc.saJSON)
            c.refreshToken = Self.firstNonEmpty(await setting("gcp_refresh_token"), await setting("google_refresh_token"), adc.refreshToken)
            c.clientID = Self.firstNonEmpty(await setting("gcp_client_id"), await setting("google_client_id"), adc.clientID)
            c.clientSecret = Self.firstNonEmpty(await setting("gcp_client_secret"), await setting("google_client_secret"), adc.clientSecret)
            c.quotaProject = Self.firstNonEmpty(await setting("gcp_quota_project"), adc.quotaProject, await setting("gcp_project_id"))
        }
        if c.saJSON.isEmpty {
            guard !c.refreshToken.isEmpty else { throw ProviderError.notConfigured("no credentials for \(source.rawKey)") }
            guard !c.clientID.isEmpty && !c.clientSecret.isEmpty else { throw ProviderError.notConfigured("client id/secret missing for \(source.rawKey)") }
        }
        c.fingerprint = CryptoHelper.shortFingerprint(c.refreshToken, c.clientID, c.saJSON, c.quotaProject)
        return c
    }

    private func mintServiceAccountToken(saJSON: String, scopes: [String]) async throws -> (String, Date) {
        struct SAFile: Decodable { let client_email, private_key, token_uri: String? }
        guard let sa = try? JSONCoding.decode(SAFile.self, from: saJSON),
              let email = sa.client_email, !email.isEmpty, let pem = sa.private_key, !pem.isEmpty else {
            throw ProviderError.notConfigured("service account json is invalid or missing fields")
        }
        let tokenURI = sa.token_uri?.isEmpty == false ? sa.token_uri! : AntigravityConstants.tokenEndpoint.absoluteString
        guard let endpoint = URL(string: tokenURI) else { throw ProviderError.notConfigured("invalid token_uri in service account json") }
        let now = Date()
        let claims = try JSONSerialization.data(withJSONObject: [
            "iss": email, "scope": scopes.joined(separator: " "), "aud": tokenURI,
            "iat": Int64(now.timeIntervalSince1970), "exp": Int64(now.addingTimeInterval(3600).timeIntervalSince1970),
        ] as [String: Any])
        let assertion: String
        do { assertion = try CryptoHelper.signRS256JWT(headerJSON: Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8), payloadJSON: claims, pemPrivateKey: pem) }
        catch { throw ProviderError.notConfigured(error.localizedDescription) }
        let body = Data("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=\(assertion)".utf8)
        return try await exchangeOAuthToken(endpoint, "application/x-www-form-urlencoded", body, "service account token exchange failed")
    }

    private func exchangeOAuthToken(_ endpoint: URL, _ contentType: String, _ body: Data, _ failPrefix: String) async throws -> (String, Date) {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let out: OAuthTokenReply = try await HTTPClientHelper.doJSON(session: await session(), request: req)
        guard let token = out.access_token, !token.isEmpty else {
            let detail = [out.error ?? "", out.error_description ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
            throw ProviderError.expiredAuth(detail.isEmpty ? failPrefix : "\(failPrefix): \(detail)")
        }
        return (token, Date().addingTimeInterval(TimeInterval((out.expires_in ?? 0) > 0 ? out.expires_in! : 3600)))
    }

    private func loadADC() async -> CredMaterial {
        let path = Self.expandHome(Self.firstNonEmpty(
            await setting("gcp_adc_path"),
            ProcessInfo.processInfo.environment["GOOGLE_APPLICATION_CREDENTIALS"] ?? "",
            "~/.config/gcloud/application_default_credentials.json"
        ))
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = dict["type"] as? String else { return CredMaterial() }
        var c = CredMaterial()
        if type == "service_account" {
            c.saJSON = String(decoding: data, as: UTF8.self)
        } else if type == "authorized_user" {
            c.refreshToken = dict["refresh_token"] as? String ?? ""
            c.clientID = dict["client_id"] as? String ?? ""
            c.clientSecret = dict["client_secret"] as? String ?? ""
            c.quotaProject = dict["quota_project_id"] as? String ?? ""
        }
        return c
    }

    // MARK: - Antigravity & Session Identity Helpers

    private func saveIdentity(key: String, account: QuotaAccount, fp: String) async {
        if let raw = try? JSONCoding.encodeString(StoredIdentity(account: account, fp: fp)) { try? await store.set(key, value: raw) }
    }

    public func hasSignIn(slot: Int) async -> Bool { (try? await resolveCreds(source: .antigravity(slot: slot))) != nil }

    public func signInIdentity(slot: Int) async -> (account: QuotaAccount, expired: Bool) {
        let src = AuthSource.antigravity(slot: slot), key = AntigravityConstants.accountKey(slot: slot)
        let stored = await Self.readIdentity(key: key, store: store)
        guard let creds = try? await resolveCreds(source: src) else { return (QuotaAccount(), false) }
        if stored.fp == creds.fingerprint && !stored.account.email.isEmpty { return (stored.account, false) }
        do {
            let auth = try await googleAuth(scopes: AntigravityConstants.scopes, source: src)
            var acc = try await fetchGoogleUserInfo(accessToken: auth.token)
            acc.picture = await fetchAvatarDataURI(acc.picture)
            await saveIdentity(key: key, account: acc, fp: creds.fingerprint)
            return (acc, false)
        } catch {
            return (stored.fp.isEmpty ? stored.account : QuotaAccount(), (error as? ProviderError)?.isExpiredAuth ?? false)
        }
    }

    public func fetchGoogleUserInfo(accessToken: String) async throws -> QuotaAccount {
        var req = URLRequest(url: AntigravityConstants.userInfoEndpoint)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        struct Payload: Decodable { let name, email, picture: String? }
        let p: Payload = try await HTTPClientHelper.doJSON(session: await session(), request: req)
        guard let email = p.email, !email.isEmpty else { throw ProviderError.invalidResponse("userinfo returned no email") }
        return QuotaAccount(email: email, name: p.name ?? "", picture: p.picture ?? "")
    }

    public func rememberIDEAccount(_ account: QuotaAccount) async {
        let prev = await Self.readIdentity(key: AntigravityConstants.ideAccountKey, store: store)
        var copy = account
        if !copy.picture.isEmpty {
            copy.picture = (prev.fp == copy.picture && !prev.account.picture.isEmpty) ? prev.account.picture : await fetchAvatarDataURI(copy.picture)
        }
        await saveIdentity(key: AntigravityConstants.ideAccountKey, account: copy, fp: account.picture)
    }

    public func lastIDEAccount() async -> QuotaAccount {
        var a = await Self.readIdentity(key: AntigravityConstants.ideAccountKey, store: store).account
        a.slot = 1
        a.primary = true
        return a
    }

    public func promoteSignIn(ideEmail: String) async {
        let refresh = await setting(AntigravityConstants.refreshKey(slot: 1))
        guard !refresh.isEmpty, !ideEmail.isEmpty else { return }
        let (who, _) = await signInIdentity(slot: 1)
        guard !who.email.isEmpty, who.email.caseInsensitiveCompare(ideEmail) != .orderedSame else { return }
        for slot in 2...AntigravityConstants.maxAccounts where await setting(AntigravityConstants.refreshKey(slot: slot)).isEmpty {
            await moveSignIn(from: 1, to: slot, refresh: refresh)
            return
        }
    }

    public func adoptSignIn(ideEmail: String) async {
        guard !ideEmail.isEmpty else { return }
        for slot in 2...AntigravityConstants.maxAccounts where await hasSignIn(slot: slot) {
            let (who, _) = await signInIdentity(slot: slot)
            guard !who.email.isEmpty, who.email.caseInsensitiveCompare(ideEmail) == .orderedSame else { continue }
            if !(await setting(AntigravityConstants.refreshKey(slot: 1))).isEmpty {
                if (await signInIdentity(slot: 1)).account.email.caseInsensitiveCompare(who.email) == .orderedSame { await clearSignIn(slot: slot) }
                return
            }
            await moveSignIn(from: slot, to: 1, refresh: await setting(AntigravityConstants.refreshKey(slot: slot)))
            return
        }
    }

    private func moveSignIn(from source: Int, to target: Int, refresh: String) async {
        guard (try? await store.set(AntigravityConstants.refreshKey(slot: target), value: refresh)) != nil else { return }
        let id = await Self.readIdentity(key: AntigravityConstants.accountKey(slot: source), store: store)
        if !id.account.email.isEmpty { await saveIdentity(key: AntigravityConstants.accountKey(slot: target), account: id.account, fp: id.fp) }
        await clearSignIn(slot: source)
    }

    private func clearSignIn(slot: Int) async {
        try? await store.delete(AntigravityConstants.refreshKey(slot: slot))
        try? await store.delete(AntigravityConstants.accountKey(slot: slot))
        flushTokens()
    }

    public func tagSession(provider: String, cookie: String, snapshots: inout [QuotaSnapshot]) async {
        let fp = CryptoHelper.shortFingerprint(cookie), key = AntigravityConstants.sessionAccountKey(provider: provider)
        let stored = await Self.readIdentity(key: key, store: store)
        var email = stored.account.email
        if stored.fp != fp || email.isEmpty {
            do {
                var acc = try await listGoogleAccounts(cookie: cookie)
                acc.picture = await fetchAvatarDataURI(acc.picture)
                await saveIdentity(key: key, account: acc, fp: fp)
                email = acc.email
            } catch {
                try? await store.delete(key)
                email = ""
            }
        }
        for i in snapshots.indices { snapshots[i].account = email }
    }

    public func staleProviderSlot(provider: String, slot: Int, status: QuotaStatus) async -> [QuotaSnapshot] {
        let suffix = "@\(slot)"
        return ((try? await store.snapshots()) ?? []).compactMap { sn in
            guard sn.provider == provider, slot <= 1 ? !sn.metric.contains("@") : sn.metric.hasSuffix(suffix) else { return nil }
            var copy = sn
            copy.status = status
            return copy
        }
    }

    private func listGoogleAccounts(cookie: String) async throws -> QuotaAccount {
        var req = URLRequest(url: AntigravityConstants.listAccountsEndpoint)
        req.httpMethod = "POST"
        req.httpBody = Data()
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        let (data, http) = try await HTTPClientHelper.doData(session: await session(), request: req, maxBytes: 256 << 10)
        guard http.statusCode == 200 else { throw ProviderError.httpStatus(http.statusCode, "ListAccounts failed") }
        guard let top = try JSONSerialization.jsonObject(with: data) as? [Any], top.count >= 2, let accounts = top[1] as? [[Any]] else {
            throw ProviderError.invalidResponse("ListAccounts: unexpected reply")
        }
        var first: QuotaAccount?
        for entry in accounts {
            guard entry.count >= 4, (entry[0] as? String) == "gaia.l.a", let email = entry[3] as? String, email.contains("@") else { continue }
            let acc = QuotaAccount(email: email, name: entry[2] as? String ?? "", picture: entry.count > 4 ? (entry[4] as? String ?? "") : "")
            if entry.count > 7, (entry[7] as? Int) == 0 { return acc }
            if first == nil { first = acc }
        }
        if let first { return first }
        throw ProviderError.invalidResponse("ListAccounts: no signed-in account")
    }

    // MARK: - Static Store Lookups & Utilities

    static func readIdentity(key: String, store: any QuotaStore) async -> StoredIdentity {
        guard let raw = try? await store.get(key), !raw.isEmpty,
              let id = try? JSONCoding.decode(StoredIdentity.self, from: raw) else { return StoredIdentity() }
        return id
    }

    public static func antigravitySlotFor(email: String, store: any QuotaStore) async -> Int {
        guard !email.isEmpty else { return 0 }
        let ide = await readIdentity(key: AntigravityConstants.ideAccountKey, store: store).account.email
        if ide.caseInsensitiveCompare(email) == .orderedSame { return 1 }
        for slot in 1...AntigravityConstants.maxAccounts where !((try? await store.get(AntigravityConstants.refreshKey(slot: slot))) ?? "").isEmpty {
            if await readIdentity(key: AntigravityConstants.accountKey(slot: slot), store: store).account.email.caseInsensitiveCompare(email) == .orderedSame { return slot }
        }
        return 0
    }

    public static func antigravityIDEEmail(store: any QuotaStore) async -> String { await readIdentity(key: AntigravityConstants.ideAccountKey, store: store).account.email }
    public static func expandHome(_ path: String) -> String { path.hasPrefix("~/") ? FileManager.default.homeDirectoryForCurrentUser.path + String(path.dropFirst()) : path }
    public static func firstNonEmpty(_ values: String...) -> String { values.first(where: { !$0.isEmpty }) ?? "" }
}

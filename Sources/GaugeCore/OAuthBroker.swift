import CryptoKit
import Foundation
import Network

/// Runs an ephemeral loopback OAuth2 + PKCE (S256) flow using Network.NWListener on 127.0.0.1:0.
/// The listener is only bound during an active sign-in and immediately shut down on completion or 10-min timeout.
public actor OAuthBroker {
    public static let stateTTL: TimeInterval = 10 * 60

    private let store: any QuotaStore
    private let deps: ProviderDeps
    private let engine: QuotaEngine
    private var onStateChange: (@Sendable (OAuthFlowState) -> Void)?
    private var listener: NWListener?
    private var timeoutTask: Task<Void, Never>?
    private var pending: [String: (verifier: String, redirectURI: String, slot: Int, expiresAt: Date)] = [:]
    private let queue = DispatchQueue(label: "com.abcdlsj.gauge.oauth")

    public init(store: any QuotaStore, deps: ProviderDeps, engine: QuotaEngine, onStateChange: (@Sendable (OAuthFlowState) -> Void)? = nil) {
        self.store = store
        self.deps = deps
        self.engine = engine
        self.onStateChange = onStateChange
    }

    public func setOnStateChange(_ handler: (@Sendable (OAuthFlowState) -> Void)?) { self.onStateChange = handler }

    /// Starts an ephemeral loopback listener and returns the Google OAuth2 consent URL.
    public func start(slot requestedSlot: Int = 1) async throws -> (url: URL, state: String) {
        cancel()
        let slot = (1...AntigravityConstants.maxAccounts).contains(requestedSlot) ? requestedSlot : 1
        let verifier = try CryptoHelper.randomBase64URL(byteCount: 32)
        let state = try CryptoHelper.randomBase64URL(byteCount: 16)
        let challenge = CryptoHelper.base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8))))
        let port = try await startLoopbackListener()
        let redirect = "http://127.0.0.1:\(port)/oauth-callback"
        pending[state] = (verifier, redirect, slot, Date().addingTimeInterval(Self.stateTTL))

        let clientID = await deps.settingDefault("antigravity_client_id", default: AntigravityConstants.clientID)
        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            ("client_id", clientID), ("redirect_uri", redirect), ("response_type", "code"),
            ("scope", AntigravityConstants.scopes.joined(separator: " ")), ("state", state),
            ("code_challenge", challenge), ("code_challenge_method", "S256"),
            ("access_type", "offline"), ("prompt", "consent"),
        ].map(URLQueryItem.init)
        guard let authURL = comps.url else {
            cancel()
            throw ProviderError.invalidResponse("failed to construct OAuth URL")
        }
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.stateTTL))
            if !Task.isCancelled { await self?.handleTimeout(state: state) }
        }
        onStateChange?(.waiting(url: authURL, state: state, slot: slot))
        return (authURL, state)
    }

    public func cancel() {
        shutdownListener()
        onStateChange?(.idle)
    }

    private func startLoopbackListener() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let nwListener = try NWListener(using: params)
        self.listener = nwListener

        return try await withCheckedThrowingContinuation { cont in
            let resumed = LockedFlag()
            nwListener.stateUpdateHandler = { state in
                switch state {
                case .ready where resumed.markIfUnset():
                    if let p = nwListener.port?.rawValue, p > 0 { cont.resume(returning: p) }
                    else { cont.resume(throwing: ProviderError.network("OAuth listener bound to port 0")) }
                case .failed(let err) where resumed.markIfUnset():
                    cont.resume(throwing: ProviderError.network("OAuth listener failed: \(err)"))
                case .cancelled where resumed.markIfUnset():
                    cont.resume(throwing: ProviderError.network("OAuth listener cancelled"))
                default: break
                }
            }
            nwListener.newConnectionHandler = { [weak self] conn in
                conn.start(queue: self?.queue ?? .global())
                conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
                    Task { [weak self] in await self?.handleHTTPRequest(data: data, connection: conn) }
                }
            }
            nwListener.start(queue: queue)
        }
    }

    private func handleHTTPRequest(data: Data?, connection: NWConnection) async {
        func fail(_ msg: String) { finish(connection, .failed(message: msg), ok: false, msg) }
        guard let data, !data.isEmpty,
              let firstLine = String(data: data, encoding: .utf8)?.components(separatedBy: "\r\n").first else {
            return Self.sendResponse(connection, "400 Bad Request", ok: false, "Malformed request.")
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else { return Self.sendResponse(connection, "405 Method Not Allowed", ok: false, "Method not allowed.") }
        guard let comps = URLComponents(string: "http://127.0.0.1" + parts[1]), comps.path == "/oauth-callback" else {
            return Self.sendResponse(connection, "404 Not Found", ok: false, "Not found.")
        }

        let query = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, latest in latest })
        let pendingAuth = pending.removeValue(forKey: query["state"] ?? "")

        if let err = query["error"], !err.isEmpty {
            return fail(err == "access_denied" ? "Sign-in was cancelled. You can close this tab and try again from Gauge." : "Authorization failed: \(err)")
        }
        guard let auth = pendingAuth, Date() <= auth.expiresAt else { return fail("This sign-in link expired. Start again from Gauge.") }
        guard let code = query["code"], !code.isEmpty else { return fail("Google did not return an authorization code.") }

        do {
            let (refreshToken, accessToken) = try await exchangeCode(code: code, redirectURI: auth.redirectURI, verifier: auth.verifier)
            let account = (try? await deps.fetchGoogleUserInfo(accessToken: accessToken)) ?? QuotaAccount()
            let (slot, note) = await Self.placeSignIn(store: store, askedSlot: auth.slot, email: account.email)
            try await store.set(AntigravityConstants.refreshKey(slot: slot), value: refreshToken)
            if !account.email.isEmpty, let raw = try? JSONCoding.encodeString(account) {
                try? await store.set(AntigravityConstants.accountKey(slot: slot), value: raw)
            } else if account.email.isEmpty {
                try? await store.delete(AntigravityConstants.accountKey(slot: slot))
            }
            await engine.resetCooldown(["antigravity"])
            await engine.refreshNow("antigravity")
            finish(connection, .succeeded(slot: slot, email: account.email, message: note), ok: true,
                   "\(note) You can close this tab and return to Gauge in the menu bar.")
        } catch {
            fail("Token exchange failed: \(error.localizedDescription)")
        }
    }

    private func finish(_ connection: NWConnection, _ state: OAuthFlowState, ok: Bool, _ message: String) {
        Self.sendResponse(connection, "200 OK", ok: ok, message)
        shutdownListener()
        onStateChange?(state)
    }

    private func handleTimeout(state: String) {
        guard pending.removeValue(forKey: state) != nil else { return }
        shutdownListener()
        onStateChange?(.failed(message: "Sign-in timed out. Start again from Gauge."))
    }

    private func shutdownListener() {
        timeoutTask?.cancel()
        timeoutTask = nil
        listener?.cancel()
        listener = nil
        pending.removeAll()
    }

    private func exchangeCode(code: String, redirectURI: String, verifier: String) async throws -> (String, String) {
        let clientID = await deps.settingDefault("antigravity_client_id", default: AntigravityConstants.clientID)
        let clientSecret = await deps.settingDefault("antigravity_client_secret", default: AntigravityConstants.clientSecret)
        var comps = URLComponents()
        comps.queryItems = [
            ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirectURI),
            ("code_verifier", verifier), ("client_id", clientID), ("client_secret", clientSecret),
        ].map(URLQueryItem.init)
        var req = URLRequest(url: AntigravityConstants.tokenEndpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data((comps.percentEncodedQuery ?? "").utf8)

        struct Resp: Decodable { let access_token, refresh_token, error, error_description: String? }
        let (data, _) = try await HTTPClientHelper.doData(session: await deps.session(), request: req)
        let out = try JSONCoding.decode(Resp.self, from: data)
        guard let refresh = out.refresh_token, !refresh.isEmpty else {
            throw ProviderError.expiredAuth("\(out.error ?? "token_error") \(out.error_description ?? "")".trimmingCharacters(in: .whitespaces))
        }
        return (refresh, out.access_token ?? "")
    }

    public static func placeSignIn(store: any QuotaStore, askedSlot asked: Int, email: String) async -> (slot: Int, note: String) {
        let existingSlot = await ProviderDeps.antigravitySlotFor(email: email, store: store)
        if existingSlot > 0 {
            if existingSlot == 1 && asked != 1 {
                var note = "\(email) is the account the Antigravity IDE uses, so it was saved as that account's sign-in for when the IDE is closed."
                let prev = await ProviderDeps.readIdentity(key: AntigravityConstants.accountKey(slot: 1), store: store).account.email
                if !prev.isEmpty && prev.caseInsensitiveCompare(email) != .orderedSame { note += " It replaces the sign-in for \(prev)." }
                return (1, note)
            }
            return existingSlot != asked
                ? (existingSlot, "\(email) was already connected as account \(existingSlot); its sign-in was renewed there.")
                : (existingSlot, "\(email) was signed in again.")
        }
        if asked == 1 {
            let ide = await ProviderDeps.antigravityIDEEmail(store: store)
            if !ide.isEmpty && !email.isEmpty && ide.caseInsensitiveCompare(email) != .orderedSame {
                for slot in 2...AntigravityConstants.maxAccounts where ((try? await store.get(AntigravityConstants.refreshKey(slot: slot))) ?? "").isEmpty {
                    return (slot, "Connected \(email) as account \(slot). The IDE is on \(ide), so the sign-in stays with \(email).")
                }
                return (1, "Connected \(email). The IDE uses \(ide), so this sign-in is only read while the IDE is closed.")
            }
        }
        return (asked, email.isEmpty ? "Account connected." : "Connected \(email).")
    }

    private static func sendResponse(_ connection: NWConnection, _ status: String, ok: Bool, _ message: String) {
        let title = ok ? "Connected" : "Sign-in failed"
        let escaped = message
            .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
        let html = """
        <!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Gauge · \(title)</title><style>body{margin:0;min-height:100vh;display:grid;place-items:center;background:#f7f7f4;color:#17191d;
        font:15px/1.5 -apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif}.card{max-width:380px;padding:28px 30px;border-radius:14px;
        background:#fff;text-align:center}h1{margin:0 0 8px;font-size:17px;color:\(ok ? "#12805c" : "#c8403a")}p{margin:0;color:#71767e;font-size:13px}
        @media (prefers-color-scheme:dark){body{background:#0b0c0e;color:#e9eaec}.card{background:#131519}p{color:#8c919a}}</style></head>
        <body><div class="card"><h1>\(title)</h1><p>\(escaped)</p></div></body></html>
        """
        let body = Data(html.utf8)
        var resp = Data("HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        resp.append(body)
        connection.send(content: resp, completion: .contentProcessed { _ in connection.cancel() })
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func markIfUnset() -> Bool {
        lock.withLock {
            if flag { return false }
            flag = true
            return true
        }
    }
}

import Foundation
import GaugeCore

private struct PlanNumber: Decodable, Sendable {
    let value: Double
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = 0 }
        else if let d = try? c.decode(Double.self) { value = d }
        else if let s = try? c.decode(String.self), let parsed = Self.parseString(s) { value = parsed }
        else { throw DecodingError.typeMismatch(Double.self, .init(codingPath: decoder.codingPath, debugDescription: "expected number or numeric string")) }
    }
    private static func parseString(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t.isEmpty || t == "null") ? 0 : Double(t)
    }
}

private struct PlanConfig: Sendable {
    let provider, title, baseKey, keyLabel, article, cliPath: String
    var pastedFrom: String { "the pasted \(keyLabel)" }
    var missingHint: String { "sign in with the \(title) CLI or paste \(article) \(keyLabel)" }
    var authFix: String { "paste a current \(keyLabel) in settings or sign in again with the \(title) CLI" }
}

private enum PlanSupport {
    static func collect<CLI: Decodable>(
        deps: ProviderDeps, config: PlanConfig, cliType: CLI.Type,
        extractCLI: (CLI) -> (String, String)?,
        fetch: ((String) async throws -> Data) async throws -> [QuotaSnapshot]
    ) async throws -> [QuotaSnapshot] {
        var out: [QuotaSnapshot] = [], stale: [QuotaSnapshot] = [], firstErr: Error?, realErr: Error?
        for slot in await InstanceRegistry.activeInstanceSlots(baseKey: config.baseKey, store: deps.store) {
            do {
                let setting = await deps.setting(InstanceRegistry.instanceKey(base: config.baseKey, slot: slot))
                let cli: (String, String)? = (setting.isEmpty && slot == 1)
                    ? (try? Data(contentsOf: URL(fileURLWithPath: ProviderDeps.expandHome(config.cliPath)))).flatMap { try? JSONCoding.decode(cliType, from: $0) }.flatMap(extractCLI) : nil
                let (key, user, from) = !setting.isEmpty ? (setting, "", config.pastedFrom) : (cli.map { ($0.0, $0.1, config.cliPath) } ?? ("", "", ""))
                guard !key.isEmpty else {
                    if slot == 1 { throw ProviderError.notConfigured(config.missingHint) }
                    continue
                }
                var snaps = try await fetch { try await getBearerJSON(deps: deps, urlString: $0, key: key, from: from, fix: config.authFix) }
                guard !snaps.isEmpty else { continue }
                await InstanceRegistry.stampInstance(&snaps, provider: config.provider, slot: slot, user: user, store: deps.store)
                out.append(contentsOf: snaps)
            } catch let err as ProviderError where err.isNotConfigured {
                if slot == 1 && firstErr == nil { firstErr = err }
            } catch {
                if realErr == nil { realErr = error }
                stale.append(contentsOf: await deps.staleProviderSlot(provider: config.provider, slot: slot, status: error.staleStatus))
            }
        }
        if out.isEmpty, let err = realErr ?? firstErr { throw err }
        return out + stale
    }

    private static func getBearerJSON(deps: ProviderDeps, urlString: String, key: String, from: String, fix: String) async throws -> Data {
        guard let url = URL(string: urlString) else { throw ProviderError.invalidResponse("invalid URL: \(urlString)") }
        let req = URLRequest.make(url: url, headers: ["Authorization": "Bearer \(key)", "Accept": "application/json", "User-Agent": "gauge/1"])
        let (body, http) = try await HTTPClientHelper.doData(session: await deps.session(), request: req, maxBytes: 1 << 20)
        switch http.statusCode {
        case 200: return body
        case 401, 403:
            let base = "HTTP \(http.statusCode): \(HTTPClientHelper.snippet(body))"
            throw ProviderError.expiredAuth(from.isEmpty ? base : "\(base) (key from \(from); \(fix))")
        case 429: throw ProviderError.rateLimited("HTTP 429: \(HTTPClientHelper.snippet(body))")
        default: throw ProviderError.httpStatus(http.statusCode, HTTPClientHelper.snippet(body))
        }
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data, error: String) throws -> T {
        guard let val = try? JSONCoding.decode(type, from: data) else { throw ProviderError.invalidResponse(error) }
        return val
    }

    static func percentLeft(used: Double, limit: Double) -> Double { limit <= 0 ? 0 : max(0, min(100, 100 - 100 * used / limit)) }

    static func assemble(provider: String, planLabel: String, series: [QuotaSeries], extra: QuotaSnapshot?, emptyMessage: String) throws -> [QuotaSnapshot] {
        var out: [QuotaSnapshot] = []
        if let low = series.min(by: { $0.remaining < $1.remaining }) {
            out.append(QuotaSnapshot(provider: provider, metric: "plan", label: planLabel, remaining: low.remaining, total: 100, unit: "%", series: series, resetAt: low.resetAt, status: low.remaining <= 5 ? .warning : .ok))
        }
        if let extra { out.append(extra) }
        guard !out.isEmpty else { throw ProviderError.invalidResponse(emptyMessage) }
        return out
    }
}

public struct CommandCodeProvider: QuotaProvider, Sendable {
    public let name = "commandcode", title = "Command Code"
    public let defaultInterval: TimeInterval = 5 * 60
    private static let config = PlanConfig(provider: "commandcode", title: "Command Code", baseKey: "commandcode_api_key", keyLabel: "API key", article: "an", cliPath: "~/.commandcode/auth.json")
    public init() {}

    public func collect(deps: ProviderDeps, manual: Bool) async throws -> [QuotaSnapshot] {
        struct CLIAuth: Decodable { let apiKey, userName: String? }
        let endpoint = await deps.settingDefault("commandcode_endpoint", default: "https://api.commandcode.ai/alpha/billing/credits")
        return try await PlanSupport.collect(deps: deps, config: Self.config, cliType: CLIAuth.self, extractCLI: { ($0.apiKey ?? "", $0.userName ?? "") }) { get in
            try Self.parse(await get(endpoint))
        }
    }

    static func parse(_ body: Data) throws -> [QuotaSnapshot] {
        struct Window: Decodable { let used, cap, resetAt: PlanNumber? }
        struct Credits: Decodable { let monthlyCredits, purchasedCredits: PlanNumber? }
        struct Windows: Decodable { let fiveHour, weekly: Window? }
        struct Reply: Decodable { let credits: Credits?, windowLimits: Windows? }
        let reply = try PlanSupport.decode(Reply.self, from: body, error: "commandcode: decode failed")
        let series: [QuotaSeries] = [("5-hour", reply.windowLimits?.fiveHour), ("Weekly", reply.windowLimits?.weekly)].compactMap { label, win in
            guard let win, let cap = win.cap?.value, cap > 0 else { return nil }
            let reset = (win.resetAt?.value ?? 0) > 0 ? Date(timeIntervalSince1970: (win.resetAt?.value ?? 0) / 1000) : nil
            return QuotaSeries(label: label, remaining: PlanSupport.percentLeft(used: win.used?.value ?? 0, limit: cap), total: 100, unit: "%", resetAt: reset)
        }
        let creditsCard = (reply.credits?.monthlyCredits != nil || reply.credits?.purchasedCredits != nil) ? QuotaSnapshot(provider: "commandcode", metric: "credits", label: "Credits", remaining: (reply.credits?.monthlyCredits?.value ?? 0) + (reply.credits?.purchasedCredits?.value ?? 0), unit: "credits", status: .ok) : nil
        return try PlanSupport.assemble(provider: "commandcode", planLabel: "Plan", series: series, extra: creditsCard, emptyMessage: "commandcode: the key has no plan windows (pay-as-you-go keys are not supported)")
    }
}

public struct OpenDesignProvider: QuotaProvider, Sendable {
    public let name = "opendesign", title = "Open Design"
    public let defaultInterval: TimeInterval = 5 * 60
    private static let config = PlanConfig(provider: "opendesign", title: "Open Design", baseKey: "opendesign_control_key", keyLabel: "control key", article: "a", cliPath: "~/.amr/config.json")
    public init() {}

    public func collect(deps: ProviderDeps, manual: Bool) async throws -> [QuotaSnapshot] {
        struct User: Decodable { let email: String? }
        struct Profile: Decodable { let controlKey: String?, user: User? }
        struct CLIConfig: Decodable { let profiles: [String: Profile]? }
        struct Workspace: Decodable { let activeWorkspaceId, workspaceId: String? }
        let api = await deps.settingDefault("opendesign_api_url", default: "https://amr-api.open-design.ai")
        return try await PlanSupport.collect(deps: deps, config: Self.config, cliType: CLIConfig.self, extractCLI: { $0.profiles?["prod"].map { ($0.controlKey ?? "", $0.user?.email ?? "") } }) { get in
            let ws = try PlanSupport.decode(Workspace.self, from: try await get(api + "/api/v1/workspaces/current"), error: "opendesign: decode workspace failed")
            let wsID = ProviderDeps.firstNonEmpty(ws.activeWorkspaceId ?? "", ws.workspaceId ?? "")
            guard !wsID.isEmpty else { throw ProviderError.invalidResponse("opendesign: the account has no active workspace") }
            let escaped = wsID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? wsID
            return try Self.parse(await get("\(api)/api/v1/workspaces/\(escaped)/billing/preflight"))
        }
    }

    static func parse(_ body: Data) throws -> [QuotaSnapshot] {
        struct Window: Decodable { let durationSeconds, usedCredits, limitCredits: PlanNumber?, resetsAt: String? }
        struct Plan: Decodable { let windows: [Window]? }
        struct Preflight: Decodable { let balanceUsd: PlanNumber?, codingPlan: Plan? }
        let pre = try PlanSupport.decode(Preflight.self, from: body, error: "opendesign: decode preflight failed")
        let series: [QuotaSeries] = (pre.codingPlan?.windows ?? []).compactMap { w in
            guard let limit = w.limitCredits?.value, limit > 0 else { return nil }
            return QuotaSeries(label: spanLabel(seconds: Int64(w.durationSeconds?.value ?? 0)), remaining: PlanSupport.percentLeft(used: w.usedCredits?.value ?? 0, limit: limit), total: 100, unit: "%", resetAt: w.resetsAt.flatMap { JSONCoding.parseRFC3339($0) })
        }
        let balanceCard = pre.balanceUsd.map { QuotaSnapshot(provider: "opendesign", metric: "balance", label: "Balance", remaining: $0.value, unit: "USD", status: .ok) }
        return try PlanSupport.assemble(provider: "opendesign", planLabel: "Design Plan", series: series, extra: balanceCard, emptyMessage: "opendesign: the workspace reports no plan windows or balance")
    }

    static func spanLabel(seconds: Int64) -> String {
        if seconds <= 0 { return "Window" }
        if seconds == 7 * 86_400 { return "Weekly" }
        if seconds % 86_400 == 0 { return "\(seconds / 86_400)-day" }
        return seconds % 3_600 == 0 ? "\(seconds / 3_600)-hour" : "\(seconds / 60)-min"
    }
}

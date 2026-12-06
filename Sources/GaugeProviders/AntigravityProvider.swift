import Foundation
import GaugeCore

struct AntigravityQuotaGroup: Decodable, Sendable {
    struct Bucket: Decodable, Sendable { let bucketId, window, resetTime, displayName: String?, remainingFraction: Double? }
    let displayName: String?, buckets: [Bucket]?
}

public struct AntigravityProvider: RecoverableProvider, Sendable {
    public let name = "antigravity", title = "Antigravity"
    public let defaultInterval: TimeInterval = 5 * 60
    static let sourceLocalIDE = "local_ide", sourceCloudAPI = "cloud_api", sourceIDEOffline = "ide_offline"
    static let stalePoolGrace: TimeInterval = 2 * 60
    static let ideOfflineHint = "the Antigravity IDE is not running; open it, or sign in to Gauge with this account to read its quota while the IDE is closed"

    private static let cloudCodeHosts = [
        "https://daily-cloudcode-pa.googleapis.com", "https://daily-cloudcode-pa.sandbox.googleapis.com", "https://cloudcode-pa.googleapis.com",
    ]
    private static let tierLabels = [
        "g1-ultra-lite-tier": "Ultra 5x", "g1-ultra-tier": "Ultra 20x", "g1-pro-tier": "Pro", "free-tier": "Free", "standard-tier": "Standard",
    ]
    public init() {}

    public func hasFreshCredentials(deps: ProviderDeps) async -> Bool {
        await deps.setting("antigravity_source") == Self.sourceIDEOffline && AntigravityLocal.discoverHub() != nil
    }

    public func collect(deps: ProviderDeps, manual: Bool) async throws -> [QuotaSnapshot] {
        let local = await AntigravityLocal.collectLocal(deps: deps)
        if let local, !local.account.email.isEmpty {
            await deps.rememberIDEAccount(local.account)
            await deps.promoteSignIn(ideEmail: local.account.email)
            await deps.adoptSignIn(ideEmail: local.account.email)
        }
        let (primary, snaps, primaryErr) = await collectPrimary(deps: deps, local: local)
        let (extra, extraAccounts) = await collectExtraAccounts(deps: deps, seen: (primaryErr == nil && !snaps.isEmpty) ? primary.email : "")
        if primaryErr != nil && !extra.isEmpty && extraAccounts.contains(where: { Self.sameEmail($0.email, primary.email) }) {
            await deps.setAccounts(extraAccounts)
            return extra
        }
        await deps.setAccounts((primary.email.isEmpty ? [] : [primary]) + extraAccounts)
        guard let err = primaryErr else { return snaps + extra }
        if extra.isEmpty {
            if (err as? ProviderError)?.isNotConfigured == true { try? await deps.store.markProviderStatus(provider: name, status: .error) }
            throw err
        }
        return await deps.staleProviderSlot(provider: name, slot: 1, status: err.staleStatus) + extra
    }

    private func collectPrimary(deps: ProviderDeps, local: LocalReading?) async -> (QuotaAccount, [QuotaSnapshot], Error?) {
        let signedIn = await deps.hasSignIn(slot: 1)
        let (who, expired) = signedIn ? await deps.signInIdentity(slot: 1) : (QuotaAccount(), false)
        func setSource(_ value: String) async { try? await deps.store.set("antigravity_source", value: value) }
        func stamp(_ base: QuotaAccount, ideEmail: String) -> QuotaAccount {
            var a = base
            a.slot = 1
            a.primary = true
            a.oauth = signedIn
            a.ideEmail = ideEmail
            a.ideUp = local != nil
            a.authExpired = expired
            if signedIn { a.signInEmail = who.email }
            return a
        }
        if let local {
            var account = stamp(local.account, ideEmail: local.account.email)
            if !local.pools.isEmpty && !Self.poolsStale(local.pools, now: Date()) {
                await setSource(Self.sourceLocalIDE)
                return (account, Self.mergeFamilies(models: [], pools: local.pools, credits: local.credits), nil)
            }
            var remoteErr: Error?
            if signedIn && Self.sameEmail(who.email, account.email) {
                let (cards, err) = await fetchRemoteCards(deps: deps, labels: local.labels, slot: 1, credits: local.credits, account: &account, onlyIfTierEmpty: true)
                if err == nil {
                    await setSource(Self.sourceCloudAPI)
                    return (account, cards, nil)
                }
                remoteErr = err
            }
            await setSource(Self.sourceLocalIDE)
            if !local.pools.isEmpty { return (account, [], Self.staleLocalError(email: account.email, remoteErr: remoteErr)) }
            if let card = Self.otherCard(credits: local.credits, models: []) { return (account, [card], nil) }
            return (account, [], remoteErr ?? ProviderError.invalidResponse("the IDE returned no quota pools for \(account.email)"))
        }
        let last = await deps.lastIDEAccount()
        guard signedIn else {
            await setSource(Self.sourceIDEOffline)
            return (stamp(last, ideEmail: last.email), [], ProviderError.notConfigured(Self.ideOfflineHint))
        }
        var account = stamp(who, ideEmail: last.email)
        await setSource(Self.sourceCloudAPI)
        let (cards, err) = await fetchRemoteCards(deps: deps, labels: [:], slot: 1, credits: [], account: &account)
        return (account, cards, err)
    }

    private func collectExtraAccounts(deps: ProviderDeps, seen: String) async -> ([QuotaSnapshot], [QuotaAccount]) {
        var snaps: [QuotaSnapshot] = [], accounts: [QuotaAccount] = []
        var shown: [String: Int] = seen.isEmpty ? [:] : [seen.lowercased(): 1]
        for slot in 2...AntigravityConstants.maxAccounts where await deps.hasSignIn(slot: slot) {
            var (label, expired) = await deps.signInIdentity(slot: slot)
            label.slot = slot
            label.oauth = true
            label.authExpired = expired
            let key = label.email.lowercased()
            if !key.isEmpty, let prev = shown[key] {
                label.duplicateOf = prev
                accounts.append(label)
                continue
            }
            if !key.isEmpty { shown[key] = slot }
            let (cards, err) = await fetchRemoteCards(deps: deps, labels: [:], slot: slot, credits: [], account: &label)
            if let err {
                snaps.append(contentsOf: await deps.staleProviderSlot(provider: name, slot: slot, status: err.staleStatus))
            } else {
                for var sn in cards {
                    sn.metric = "\(sn.metric)@\(slot)"
                    sn.account = label.email
                    snaps.append(sn)
                }
            }
            accounts.append(label)
        }
        return (snaps, accounts)
    }

    private func fetchRemoteCards(
        deps: ProviderDeps, labels: [String: String], slot: Int, credits: [QuotaSeries],
        account: inout QuotaAccount, onlyIfTierEmpty: Bool = false
    ) async -> ([QuotaSnapshot], Error?) {
        do {
            let (models, pools, info) = try await collectRemote(deps: deps, labels: labels, source: .antigravity(slot: slot))
            Self.applyTier(info, to: &account, onlyIfEmpty: onlyIfTierEmpty)
            return (Self.mergeFamilies(models: models, pools: pools, credits: credits), nil)
        } catch {
            account.authExpired = error.isExpiredAuth
            return ([], error)
        }
    }

    private struct Tier: Decodable { let id, name: String? }
    private struct LoadCodeAssistResponse: Decodable { let cloudaicompanionProject: String?, currentTier, paidTier: Tier?, allowedTiers: [Tier]? }

    private func collectRemote(deps: ProviderDeps, labels: [String: String], source: AuthSource) async throws -> ([QuotaSnapshot], [PoolSeries], LoadCodeAssistResponse) {
        struct QuotaInfo: Decodable { let remainingFraction: Double?, resetTime: String? }
        struct Model: Decodable { let displayName: String?, quotaInfo: QuotaInfo? }
        struct ModelsResp: Decodable { let models: [String: Model]? }
        struct SummaryResp: Decodable { let groups: [AntigravityQuotaGroup]? }
        let auth = try await deps.googleAuth(scopes: AntigravityConstants.scopes, source: source)
        let info: LoadCodeAssistResponse = try await postCloudCode(deps: deps, auth: auth, userAgent: "antigravity", path: "/v1internal:loadCodeAssist", payload: ["metadata": ["ideType": "ANTIGRAVITY"]])
        let projectPayload = (info.cloudaicompanionProject?.isEmpty == false) ? ["project": info.cloudaicompanionProject!] : [:]
        let modelsMap = (try await postCloudCode(deps: deps, auth: auth, userAgent: "antigravity", path: "/v1internal:fetchAvailableModels", payload: projectPayload, as: ModelsResp.self)).models ?? [:]
        let now = Date()
        let out: [QuotaSnapshot] = modelsMap.keys.sorted().compactMap { rawName in
            guard let m = modelsMap[rawName], let frac = m.quotaInfo?.remainingFraction else { return nil }
            let metric = rawName.hasPrefix("models/") ? String(rawName.dropFirst(7)) : rawName
            guard !Self.familyOf(metric).isEmpty else { return nil }
            let label = (labels[metric]?.isEmpty == false ? labels[metric]! : nil) ?? Self.displayName(id: rawName, display: m.displayName ?? "")
            let remaining = Self.clamp01(frac) * 100
            return QuotaSnapshot(provider: name, metric: metric, label: label, remaining: remaining, total: 100, unit: "%", resetAt: m.quotaInfo?.resetTime.flatMap { JSONCoding.parseRFC3339($0) }, status: remaining <= 0 ? .warning : .ok, updatedAt: now)
        }
        let summary: SummaryResp? = try? await postCloudCode(deps: deps, auth: auth, userAgent: await Self.hubUserAgent(), path: "/v1internal:retrieveUserQuotaSummary", payload: [String: String]())
        let pools = Self.decodePoolGroups(summary?.groups ?? [])
        guard !out.isEmpty || !pools.isEmpty else { throw ProviderError.invalidResponse("antigravity: no model quota returned for this account") }
        return (out, pools, info)
    }

    private func postCloudCode<Body: Encodable, Resp: Decodable>(
        deps: ProviderDeps, auth: AuthToken, userAgent: String, path: String, payload: Body, as type: Resp.Type = Resp.self
    ) async throws -> Resp {
        let body = try JSONCoding.encode(payload), session = await deps.session()
        let headers = ["Content-Type": "application/json", "User-Agent": userAgent]
        var lastErr: Error = ProviderError.network("no Cloud Code host answered")
        for host in Self.cloudCodeHosts {
            guard let url = URL(string: host + path) else { continue }
            let (raw, http): (Data, HTTPURLResponse)
            do { (raw, http) = try await HTTPClientHelper.doData(session: session, request: .make(url: url, method: "POST", body: body, headers: headers, auth: auth), maxBytes: 4 << 20) }
            catch {
                lastErr = error
                continue
            }
            switch http.statusCode {
            case 200..<300: return try JSONCoding.decode(type, from: raw)
            case 401, 403:
                await deps.flushTokens()
                throw ProviderError.expiredAuth("HTTP \(http.statusCode): \(HTTPClientHelper.snippet(raw))")
            case 429: throw ProviderError.rateLimited("HTTP 429 on \(host): \(HTTPClientHelper.snippet(raw))")
            default: lastErr = ProviderError.httpStatus(http.statusCode, http.statusCode == 404 ? "on \(host)\(path)" : "on \(host): \(HTTPClientHelper.snippet(raw))")
            }
        }
        throw lastErr
    }

    private static func staleLocalError(email: String, remoteErr: Error?) -> ProviderError {
        guard let remoteErr else {
            return .invalidResponse("the IDE returned stale quota for \(email) (reset time already passed); re-open or sign in to the IDE, or sign in with Google in Gauge")
        }
        let msg = "the IDE returned stale quota for \(email) and Cloud Code fallback failed: \(remoteErr.localizedDescription)"
        if case .expiredAuth = remoteErr as? ProviderError { return .expiredAuth(msg) }
        if case .rateLimited = remoteErr as? ProviderError { return .rateLimited(msg) }
        return .network(msg)
    }

    static func hubUserAgent() async -> String {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        return "antigravity/hub/\(await AntigravityLocal.hubClientVersion()) (aidev_client; os_type=darwin; arch=\(arch))"
    }

    static func poolsStale(_ pools: [PoolSeries], now: Date) -> Bool {
        pools.contains { ($0.reset ?? .distantFuture) < now.addingTimeInterval(-stalePoolGrace) }
    }

    static func decodePoolGroups(_ groups: [AntigravityQuotaGroup]) -> [PoolSeries] {
        groups.flatMap { g in
            (g.buckets ?? []).compactMap { b in
                b.remainingFraction.map { PoolSeries(family: groupFamily(g.displayName ?? ""), label: windowLabel(b.window ?? ""), remaining: clamp01($0) * 100, reset: b.resetTime.flatMap { JSONCoding.parseRFC3339($0) }) }
            }
        }
    }

    static func mergeFamilies(models: [QuotaSnapshot], pools: [PoolSeries], credits: [QuotaSeries]) -> [QuotaSnapshot] {
        let grouped = Dictionary(grouping: models) { familyOf($0.metric) }, poolByFamily = Dictionary(grouping: pools, by: \.family)
        var out: [QuotaSnapshot] = []
        for (key, label) in [("gemini", "Gemini models"), ("claude", "Claude & GPT models")] {
            let series = buildSeries(models: grouped[key] ?? [], pools: poolByFamily[key] ?? [])
            guard !series.isEmpty else { continue }
            var card = familyCard(key: key, label: label, series: series, modelCount: grouped[key]?.count ?? 0)
            if key == "gemini" { card.series += (poolByFamily["argon"] ?? []).map { QuotaSeries(label: "Argon · \($0.label)", remaining: $0.remaining, total: 100, resetAt: $0.reset) } }
            out.append(card)
        }
        if let card = otherCard(credits: credits, models: grouped["other"] ?? []) { out.append(card) }
        return out
    }

    static func otherCard(credits: [QuotaSeries], models: [QuotaSnapshot]) -> QuotaSnapshot? {
        var series = credits
        if let lowest = models.min(by: { $0.remaining < $1.remaining }) {
            series.append(QuotaSeries(label: models.count > 1 ? "Other models (\(models.count))" : "Other models", remaining: lowest.remaining, total: 100, unit: "%", resetAt: lowest.resetAt))
        }
        return series.isEmpty ? nil : familyCard(key: "other", label: "Other", series: series, modelCount: 0, statusOverride: .ok)
    }

    private static func familyCard(key: String, label: String, series: [QuotaSeries], modelCount: Int, statusOverride: QuotaStatus? = nil) -> QuotaSnapshot {
        let lowest = series.min(by: { $0.remaining < $1.remaining })!
        return QuotaSnapshot(provider: "antigravity", metric: "\(key)_models", label: label, remaining: lowest.remaining, total: 100, unit: "%", note: modelCount > 1 ? "\(modelCount) models sharing one pool" : "", series: series, resetAt: lowest.resetAt, status: statusOverride ?? (lowest.remaining <= 0 ? .warning : .ok), updatedAt: Date())
    }

    private static func buildSeries(models: [QuotaSnapshot], pools: [PoolSeries]) -> [QuotaSeries] {
        var seen = Set<String>()
        let out = pools.compactMap { seen.insert($0.label).inserted ? QuotaSeries(label: $0.label, remaining: $0.remaining, total: 100, resetAt: $0.reset) : nil }
        if !out.isEmpty { return out.filter { $0.label == "5-hour" } + out.filter { $0.label != "5-hour" } }
        guard let lowest = models.min(by: { $0.remaining < $1.remaining }) else { return [] }
        return [QuotaSeries(label: models.count == 1 ? "current" : "5-hour", remaining: lowest.remaining, total: 100, resetAt: lowest.resetAt)]
    }

    private static func applyTier(_ info: LoadCodeAssistResponse, to account: inout QuotaAccount, onlyIfEmpty: Bool = false) {
        if onlyIfEmpty && !account.tierID.isEmpty { return }
        account.tierID = ProviderDeps.firstNonEmpty(info.paidTier?.id ?? "", info.currentTier?.id ?? "", info.allowedTiers?.first(where: { !($0.id ?? "").isEmpty })?.id ?? "")
        account.tier = tierLabel(account.tierID)
    }

    static func tierLabel(_ id: String) -> String { tierLabels[id.lowercased()] ?? id }
    static func clamp01(_ v: Double) -> Double { min(1, max(0, v)) }
    private static func sameEmail(_ a: String, _ b: String) -> Bool { !a.isEmpty && !b.isEmpty && a.caseInsensitiveCompare(b) == .orderedSame }
    static func groupFamily(_ name: String) -> String {
        let l = name.lowercased()
        if l.contains("claude") || l.contains("gpt") { return "claude" }
        return l.contains("argon") ? "argon" : (l.contains("gemini") ? "gemini" : "other")
    }
    static func windowLabel(_ window: String) -> String {
        let w = window.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if w.isEmpty || w.hasPrefix("5") || w.contains("five hour") { return "5-hour" }
        return (w.contains("week") || w.contains("7d") || w.contains("168")) ? "weekly" : window
    }
    static func familyOf(_ metric: String) -> String {
        let l = metric.lowercased()
        if l.hasPrefix("chat_") || l.hasPrefix("tab") || l.hasPrefix("image_") { return "" }
        return l.hasPrefix("gemini") ? "gemini" : ((l.hasPrefix("claude") || l.hasPrefix("gpt")) ? "claude" : "other")
    }
    static func displayName(id: String, display: String) -> String {
        if !display.isEmpty { return display }
        let name = id.hasPrefix("models/") ? String(id.dropFirst(7)) : id
        return name.split(separator: "-", omittingEmptySubsequences: false).map { part in
            guard let first = part.first else { return "" }
            return (first >= "0" && first <= "9") ? String(part) : (first.uppercased() + part.dropFirst())
        }.joined(separator: " ")
    }
}

import Darwin
import Foundation
import GaugeCore

struct PoolSeries: Sendable { var family, label: String, remaining: Double, reset: Date? }
struct LocalReading: Sendable { var account: QuotaAccount, labels: [String: String], credits: [QuotaSeries], pools: [PoolSeries] }
struct HubDiscovery: Sendable { var pid: Int32, httpsPort, httpPort: Int, version, csrfToken, path: String, modified: Date }

enum AntigravityLocal {
    static let languageServerRPC = "/exa.language_server_pb.LanguageServerService/GetUserStatus"
    static let quotaSummaryRPC = "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"
    static let hubClientFallbackVersion = "2.33.0"
    static let hubRoots = ["~/.gemini/antigravity/daemon", "~/.gemini/antigravity-ide/daemon", "~/.antigravity/daemon", "~/.config/antigravity/daemon"]

    private actor VersionCache {
        var cached: (version: String, at: Date)?
        func get() -> String {
            let now = Date()
            if let cached, now.timeIntervalSince(cached.at) < 30 { return cached.version }
            let fresh = AntigravityLocal.computeHubClientVersion()
            cached = (fresh, now)
            return fresh
        }
    }

    private static let versionCache = VersionCache()
    static func hubClientVersion() async -> String { await versionCache.get() }

    static func computeHubClientVersion(roots: [String] = hubRoots) -> String {
        hubCandidates(roots: roots)
            .map { $0.version.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .reduce(hubClientFallbackVersion) { compareDottedVersion($1, $0) > 0 ? $1 : $0 }
    }

    static func compareDottedVersion(_ a: String, _ b: String) -> Int {
        func parts(_ s: String) -> [Int] {
            (s.hasPrefix("v") ? s.dropFirst() : s[...]).split(separator: ".")
                .map { Int($0.split(separator: "-", maxSplits: 1).first ?? $0) ?? 0 }
        }
        let pa = parts(a), pb = parts(b)
        for i in 0..<max(pa.count, pb.count) {
            let ai = i < pa.count ? pa[i] : 0, bi = i < pb.count ? pb[i] : 0
            if ai != bi { return ai > bi ? 1 : -1 }
        }
        return 0
    }

    static func processAlive(_ pid: Int32) -> Bool { pid > 0 && (Darwin.kill(pid, 0) == 0 || errno == EPERM) }
    static func isGeminiAppPath(_ path: String) -> Bool {
        let lower = path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.contains("gemini.app/") || lower.contains("gemini.app\\")
    }
    static func processExecutablePath(_ pid: Int32) -> String {
        guard pid > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let rc = Darwin.proc_pidpath(pid, &buf, UInt32(buf.count))
        return rc > 0 ? String(decoding: buf.prefix(Int(rc)).map(UInt8.init(bitPattern:)), as: UTF8.self) : ""
    }

    static func hubCandidates(roots: [String] = hubRoots) -> [HubDiscovery] {
        struct RawHub: Decodable { let pid: Int32?, httpsPort, httpPort: Int?, lsVersion, csrfToken: String? }
        let fm = FileManager.default
        return roots.flatMap { root -> [HubDiscovery] in
            let dir = ProviderDeps.expandHome(root)
            return ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).compactMap { name in
                guard name.hasPrefix("hub_") && name.hasSuffix(".json") else { return nil }
                let path = (dir as NSString).appendingPathComponent(name)
                guard let raw = try? Data(contentsOf: URL(fileURLWithPath: path)),
                      let h = try? JSONCoding.decode(RawHub.self, from: raw) else { return nil }
                let token = h.csrfToken ?? "", httpPort = h.httpPort ?? 0, httpsPort = h.httpsPort ?? 0
                guard !token.isEmpty, httpPort > 0 || httpsPort > 0 else { return nil }
                let mtime = ((try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
                return HubDiscovery(pid: h.pid ?? 0, httpsPort: httpsPort, httpPort: httpPort, version: h.lsVersion ?? "", csrfToken: token, path: path, modified: mtime)
            }
        }.sorted { $0.modified > $1.modified }
    }

    static func liveHubs(
        roots: [String] = hubRoots, isAlive: (Int32) -> Bool = processAlive, pathForPID: (Int32) -> String = processExecutablePath
    ) -> [HubDiscovery] {
        var primary: [HubDiscovery] = [], fallback: [HubDiscovery] = []
        for hub in hubCandidates(roots: roots) where isAlive(hub.pid) {
            if isGeminiAppPath(pathForPID(hub.pid)) { fallback.append(hub) } else { primary.append(hub) }
        }
        return primary + fallback
    }

    static func discoverHub() -> HubDiscovery? { liveHubs().first }

    static func collectLocal(deps: ProviderDeps) async -> LocalReading? {
        struct StatusEnv: Decodable { let userStatus: UserStatus? }
        struct PoolsInner: Decodable { let groups: [AntigravityQuotaGroup]? }
        struct PoolsEnv: Decodable { let response: PoolsInner? }
        let statusBody = ["metadata": ["ideName": "antigravity", "extensionName": "antigravity", "locale": "en"]], now = Date()
        var fallback: LocalReading?
        for hub in liveHubs() {
            guard let env: StatusEnv = try? await callLanguageServer(deps: deps, hub: hub, path: languageServerRPC, payload: statusBody),
                  let status = env.userStatus else { continue }
            let poolsEnv: PoolsEnv? = try? await callLanguageServer(deps: deps, hub: hub, path: quotaSummaryRPC, payload: [String: String]())
            let reading = buildLocalReading(status: status, pools: AntigravityProvider.decodePoolGroups(poolsEnv?.response?.groups ?? []))
            if !reading.pools.isEmpty && !AntigravityProvider.poolsStale(reading.pools, now: now) { return reading }
            if fallback == nil { fallback = reading }
        }
        return fallback
    }

    private struct UserStatus: Decodable {
        struct PlanInfo: Decodable { let monthlyPromptCredits, monthlyFlowCredits: Double? }
        struct PlanStatus: Decodable { let planInfo: PlanInfo?, availablePromptCredits, availableFlowCredits: Double? }
        struct Tier: Decodable { let id, name: String? }
        struct Alias: Decodable { let model: String? }
        struct CascadeCfg: Decodable { let modelId, label: String?, modelOrAlias: Alias? }
        struct Cascade: Decodable { let clientModelConfigs: [CascadeCfg]? }
        let name, email, profilePictureUrl: String?, planStatus: PlanStatus?, userTier: Tier?, cascadeModelConfigData: Cascade?
    }

    private static func buildLocalReading(status: UserStatus, pools: [PoolSeries]) -> LocalReading {
        let tierID = status.userTier?.id ?? ""
        let account = QuotaAccount(
            slot: 1, email: status.email ?? "", name: status.name ?? "",
            tier: ProviderDeps.firstNonEmpty(AntigravityProvider.tierLabel(tierID), status.userTier?.name ?? ""),
            tierID: tierID, picture: status.profilePictureUrl ?? "", primary: true
        )
        let labels = Dictionary((status.cascadeModelConfigData?.clientModelConfigs ?? []).compactMap { cfg -> (String, String)? in
            let id = ProviderDeps.firstNonEmpty(cfg.modelId ?? "", cfg.modelOrAlias?.model ?? "")
            guard !id.isEmpty, let label = cfg.label, !label.isEmpty else { return nil }
            return (id, label)
        }, uniquingKeysWith: { _, new in new })
        let plan = status.planStatus
        let credits: [QuotaSeries] = [
            ("Prompt credits", plan?.planInfo?.monthlyPromptCredits, plan?.availablePromptCredits),
            ("Flow credits", plan?.planInfo?.monthlyFlowCredits, plan?.availableFlowCredits),
        ].compactMap { label, monthly, avail in
            guard let monthly, monthly > 0 else { return nil }
            return QuotaSeries(label: label, remaining: avail ?? 0, total: monthly, unit: "credits")
        }
        return LocalReading(account: account, labels: labels, credits: credits, pools: pools)
    }

    private static func callLanguageServer<Body: Encodable, Resp: Decodable>(
        deps: ProviderDeps, hub: HubDiscovery, path: String, payload: Body
    ) async throws -> Resp {
        let body = try JSONCoding.encode(payload), session = deps.localDirectSession()
        let headers = ["Content-Type": "application/json", "Connect-Protocol-Version": "1", "X-Codeium-Csrf-Token": hub.csrfToken]
        for (scheme, port) in [("http", hub.httpPort), ("https", hub.httpsPort)] where port > 0 {
            guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)\(path)") else { continue }
            do {
                let (data, http) = try await HTTPClientHelper.doData(session: session, request: .make(url: url, method: "POST", body: body, timeout: 5, headers: headers), maxBytes: 2 << 20)
                if http.statusCode == 200 { return try JSONCoding.decode(Resp.self, from: data) }
            } catch {
                if Task.isCancelled { throw error }
            }
        }
        throw ProviderError.network("language server on pid \(hub.pid) did not answer \(path)")
    }
}

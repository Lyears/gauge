import Foundation
import GaugeCore

extension URLRequest {
    static func make(
        url: URL, method: String = "GET", body: Data? = nil,
        timeout: TimeInterval? = nil, headers: [String: String] = [:], auth: AuthToken? = nil
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        if let timeout { req.timeoutInterval = timeout }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let auth {
            req.setValue("Bearer \(auth.token)", forHTTPHeaderField: "Authorization")
            for (k, v) in auth.headers { req.addValue(v, forHTTPHeaderField: k) }
        }
        return req
    }
}

extension Error {
    var isExpiredAuth: Bool { (self as? ProviderError)?.isExpiredAuth == true }
    var staleStatus: QuotaStatus { (self as? ProviderError)?.staleStatus ?? .error }
}

private func gcpJSON<T: Decodable>(
    deps: ProviderDeps, url: URL, method: String = "GET", body: Data? = nil, headers: [String: String] = [:], auth: AuthToken
) async throws -> T {
    do {
        return try await HTTPClientHelper.doJSON(session: await deps.session(), request: .make(url: url, method: method, body: body, headers: headers, auth: auth))
    } catch {
        if error.isExpiredAuth { await deps.flushTokens() }
        throw error
    }
}

public struct GCPBillingProvider: QuotaProvider, Sendable {
    public let name = "gcp-billing", title = "GCP Billing"
    public let defaultInterval: TimeInterval = 6 * 60 * 60
    private static let tablePattern = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_.:\-]+$"#)
    public init() {}

    public func collect(deps: ProviderDeps, manual: Bool) async throws -> [QuotaSnapshot] {
        let project = await deps.setting("gcp_project_id"), table = await deps.setting("gcp_billing_table")
        guard !project.isEmpty, !table.isEmpty else { throw ProviderError.notConfigured("set gcp_project_id and gcp_billing_table") }
        guard Self.tablePattern.firstMatch(in: table, range: NSRange(table.startIndex..., in: table)) != nil else {
            throw ProviderError.notConfigured("gcp_billing_table has invalid characters")
        }
        let initial = await deps.settingFloat("gcp_initial_credits", default: 0)
        guard initial > 0 else { throw ProviderError.notConfigured("set gcp_initial_credits") }

        let auth = try await deps.googleAuth(scopes: ["https://www.googleapis.com/auth/bigquery.readonly", "https://www.googleapis.com/auth/cloud-platform"], source: .gcp)
        let now = Date()
        let fallback = Calendar(identifier: .gregorian).date(byAdding: .day, value: -30, to: now) ?? now.addingTimeInterval(-30 * 86_400)
        let cursor = JSONCoding.parseRFC3339(await deps.setting("gcp_billing_cursor")) ?? fallback
        let inc = try await queryCredits(deps: deps, project: project, table: table, since: cursor, auth: auth)
        let currency = inc.currency.isEmpty ? await deps.settingDefault("gcp_currency", default: "HKD") : inc.currency
        let usedCredits = await deps.settingFloat("gcp_credit_used", default: 0) + inc.credits
        let usedCost = await deps.settingFloat("gcp_gross_cost", default: 0) + inc.cost
        try? await deps.store.set("gcp_credit_used", value: String(format: "%.6f", usedCredits))
        try? await deps.store.set("gcp_gross_cost", value: String(format: "%.6f", usedCost))
        try? await deps.store.set("gcp_billing_cursor", value: JSONCoding.formatRFC3339(now))

        let remaining = max(0, initial - usedCredits)
        return [
            QuotaSnapshot(provider: name, metric: "credits_remaining", label: "Promotional credit balance", remaining: Self.round2(remaining), total: initial, unit: currency, status: remaining <= 0 ? .warning : .ok, updatedAt: now),
            QuotaSnapshot(provider: name, metric: "month_to_date_cost", label: "Usage cost since first sync", remaining: Self.round2(usedCost), unit: currency, status: .ok, updatedAt: now),
        ]
    }

    private func queryCredits(deps: ProviderDeps, project: String, table: String, since: Date, auth: AuthToken) async throws -> (credits: Double, cost: Double, currency: String) {
        let sql = "SELECT IFNULL(SUM(-1 * c.amount), 0) AS incremental_credit_used, IFNULL(SUM(cost), 0) AS incremental_cost, IFNULL(ANY_VALUE(currency), '') AS currency FROM `\(table)` AS b LEFT JOIN UNNEST(b.credits) AS c WHERE _PARTITIONTIME >= TIMESTAMP_SUB(@last_sync, INTERVAL 1 DAY) AND usage_start_time > @last_sync"
        let payload: [String: Any] = [
            "query": sql, "useLegacySql": false, "parameterMode": "NAMED",
            "queryParameters": [["name": "last_sync", "parameterType": ["type": "TIMESTAMP"], "parameterValue": ["value": Self.formatBQTimestamp(since)]]],
        ]
        guard let url = URL(string: "https://bigquery.googleapis.com/bigquery/v2/projects/\(project)/queries") else {
            throw ProviderError.invalidResponse("bigquery: invalid project id")
        }
        struct Cell: Decodable { let v: String? }
        struct Row: Decodable { let f: [Cell]? }
        struct Err: Decodable { let message: String? }
        struct BQResp: Decodable { let rows: [Row]?, errors: [Err]? }
        let resp: BQResp = try await gcpJSON(deps: deps, url: url, method: "POST", body: try JSONSerialization.data(withJSONObject: payload), headers: ["Content-Type": "application/json"], auth: auth)
        if let msg = resp.errors?.first?.message, !msg.isEmpty { throw ProviderError.invalidResponse("bigquery: \(msg)") }
        guard let f = resp.rows?.first?.f, f.count >= 3 else { return (0, 0, "") }
        return (Double(f[0].v ?? "") ?? 0, Double(f[1].v ?? "") ?? 0, (f[2].v ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func formatBQTimestamp(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSS"
        return fmt.string(from: date) + "+00"
    }

    private static func round2(_ v: Double) -> Double { Double(Int64(v * 100 + 0.5)) / 100 }
}

public struct GCPMonitoringProvider: QuotaProvider, Sendable {
    public let name = "gcp-monitoring", title = "Cloud Monitoring"
    public let defaultInterval: TimeInterval = 10 * 60
    private static let metricType = "serviceruntime.googleapis.com/api/request_count"
    public init() {}

    public func collect(deps: ProviderDeps, manual: Bool) async throws -> [QuotaSnapshot] {
        let project = await deps.setting("gcp_project_id")
        guard !project.isEmpty else { throw ProviderError.notConfigured("set gcp_project_id") }
        let now = Date(), (dayStart, nextReset) = Self.pacificDayBounds(for: now)
        let auth = try await deps.googleAuth(scopes: ["https://www.googleapis.com/auth/monitoring.read"], source: .gcp)
        let cliCount = try await countRequests(deps: deps, project: project, auth: auth, service: "cloudaicompanion.googleapis.com", start: dayStart, end: now)
        let recentCount = try await countRequests(deps: deps, project: project, auth: auth, service: "generativelanguage.googleapis.com", start: now.addingTimeInterval(-600), end: now)
        return [
            QuotaSnapshot(provider: name, metric: "gemini_cli_requests", label: "Gemini CLI calls today (PT)", remaining: cliCount, unit: "calls", resetAt: nextReset, status: .ok, updatedAt: now),
            QuotaSnapshot(provider: name, metric: "paid_api_requests_10m", label: "Paid API requests · last 10 min", remaining: recentCount, unit: "req", status: .ok, updatedAt: now),
        ]
    }

    private func countRequests(deps: ProviderDeps, project: String, auth: AuthToken, service: String, start: Date, end: Date) async throws -> Double {
        let align = max(60, Int64(max(60, end.timeIntervalSince(start)) / 60) * 60)
        var comps = URLComponents(string: "https://monitoring.googleapis.com/v3/projects/\(project)/timeSeries")
        comps?.queryItems = [
            ("filter", #"metric.type="\#(Self.metricType)" AND resource.type="consumed_api" AND resource.labels.service="\#(service)""#),
            ("interval.startTime", JSONCoding.formatRFC3339(start)), ("interval.endTime", JSONCoding.formatRFC3339(end)),
            ("aggregation.alignmentPeriod", "\(align)s"), ("aggregation.perSeriesAligner", "ALIGN_SUM"),
            ("aggregation.crossSeriesReducer", "REDUCE_SUM"), ("view", "FULL"),
        ].map(URLQueryItem.init)
        guard let url = comps?.url else { throw ProviderError.invalidResponse("monitoring: invalid URL") }
        struct Val: Decodable { let int64Value: String?, doubleValue: Double? }
        struct Point: Decodable { let value: Val? }
        struct Series: Decodable { let points: [Point]? }
        struct Resp: Decodable { let timeSeries: [Series]? }
        let resp: Resp = try await gcpJSON(deps: deps, url: url, auth: auth)
        return (resp.timeSeries ?? []).flatMap { $0.points ?? [] }.reduce(0) { sum, pt in
            sum + ((pt.value?.int64Value).flatMap { $0.isEmpty ? nil : (Double($0) ?? 0) } ?? pt.value?.doubleValue ?? 0)
        }
    }

    static func pacificDayBounds(for date: Date) -> (start: Date, nextMidnight: Date) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -8 * 3600)!
        let start = cal.startOfDay(for: date)
        return (start, cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400))
    }
}

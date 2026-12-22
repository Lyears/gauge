import Foundation
import GaugeCore

public struct ColabProvider: QuotaProvider, Sendable {
    public let name = "colab"
    public let title = "Google Colab"
    public let defaultInterval: TimeInterval = 30 * 60

    public init() {}

    private struct CCUInfoReply: Decodable {
        let currentBalance: Double?
        let consumptionRateHourly: Double?
        let assignmentsCount: Int?
    }

    public func collect(deps: ProviderDeps, manual: Bool) async throws -> [QuotaSnapshot] {
        let auth = try await deps.googleAuth(scopes: ColabConstants.scopes, source: .colab)
        let endpoint = try await resolveEndpoint(deps: deps)

        var req = URLRequest(url: endpoint)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue("Bearer \(auth.token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("colab-cli", forHTTPHeaderField: "X-Colab-Client-Agent")

        let (data, http) = try await HTTPClientHelper.doData(session: await deps.session(), request: req)
        switch http.statusCode {
        case 401, 403:
            await deps.flushTokens(for: .colab)
            throw ProviderError.expiredAuth("HTTP \(http.statusCode): \(HTTPClientHelper.snippet(data))")
        case 429:
            throw ProviderError.rateLimited("HTTP 429: \(HTTPClientHelper.snippet(data))")
        case 300...:
            throw ProviderError.httpStatus(http.statusCode, HTTPClientHelper.snippet(data))
        default:
            break
        }

        let cleaned = Self.stripXSSIPrefix(data)
        let reply: CCUInfoReply
        do {
            reply = try JSONCoding.decode(CCUInfoReply.self, from: cleaned)
        } catch {
            throw ProviderError.invalidResponse("decode ccu-info: \(error.localizedDescription)")
        }

        guard let balance = reply.currentBalance, balance.isFinite else {
            throw ProviderError.invalidResponse("ccu-info missing currentBalance")
        }

        let note = Self.formatNote(rateHourly: reply.consumptionRateHourly, assignmentsCount: reply.assignmentsCount)
        let identity = await deps.colabIdentity()

        return [
            QuotaSnapshot(
                provider: name,
                metric: "compute_units",
                label: "Compute units",
                remaining: balance,
                total: 0,
                unit: "units",
                note: note,
                account: identity.email,
                status: balance <= 0 ? .warning : .ok,
                updatedAt: Date()
            )
        ]
    }

    private func resolveEndpoint(deps: ProviderDeps) async throws -> URL {
        let override = await deps.setting("colab_endpoint").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !override.isEmpty else { return ColabConstants.ccuInfoEndpoint }
        guard let url = URL(string: override) else {
            throw ProviderError.invalidResponse("invalid colab_endpoint")
        }
        return url
    }

    static func stripXSSIPrefix(_ data: Data) -> Data {
        for prefix in [")]}'\r\n", ")]}'\n", ")]}'"] {
            let bytes = Data(prefix.utf8)
            if data.starts(with: bytes) {
                return Data(data.dropFirst(bytes.count))
            }
        }
        return data
    }

    static func formatNote(rateHourly: Double?, assignmentsCount: Int?) -> String {
        var parts: [String] = []
        if let rate = rateHourly, rate.isFinite, rate > 0 {
            parts.append(String(format: "%.2f/hr", rate))
        }
        if let count = assignmentsCount, count > 0 {
            parts.append("\(count) active")
        }
        return parts.joined(separator: " · ")
    }
}

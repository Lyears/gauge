import Foundation

// MARK: - Pricing & Model Normalization (Aligned with CodexBar 2026 Reference)

public enum AgyPricing {
    /// USD per 1,000,000 tokens.
    public struct Rate: Equatable, Sendable {
        public let inputPerMillion: Double
        public let cacheReadPerMillion: Double
        public let outputPerMillion: Double

        public init(input: Double, cacheRead: Double, output: Double) {
            self.inputPerMillion = input
            self.cacheReadPerMillion = cacheRead
            self.outputPerMillion = output
        }
    }

    public static func rate(for rawModel: String) -> Rate? {
        let m = stripProviderPrefix(rawModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        guard !m.isEmpty else { return nil }

        // Gemini family (standard paid API rates per 1M tokens)
        if m.hasPrefix("gemini-4-carbon") || m.hasPrefix("gemini-carbon")
            || m.hasPrefix("gemini-4-argon") || m.hasPrefix("gemini-argon")
            || m.hasPrefix("gemini-pro-orchestrator-carbon") || m.hasPrefix("gemini-pro-orchestrator-argon") {
            return Rate(input: 4.00, cacheRead: 0.20, output: 20.00)
        }
        if m.hasPrefix("gemini-4-neon") || m.hasPrefix("gemini-neon")
            || m.hasPrefix("gemini-pro-orchestrator-neon") {
            return Rate(input: 3.00, cacheRead: 0.15, output: 15.00)
        }
        if m == "gemini-pro-orchestrator" || m.hasPrefix("gemini-pro-orchestrator-") {
            return Rate(input: 4.00, cacheRead: 0.20, output: 20.00)
        }
        if m.hasPrefix("gemini-4-hydrogen") || m.hasPrefix("gemini-hydrogen")
            || m.hasPrefix("gemini-4-helium") || m.hasPrefix("gemini-helium") {
            return Rate(input: 1.50, cacheRead: 0.075, output: 7.50)
        }
        if m.hasPrefix("gemini-4-pro") || m.hasPrefix("gemini-3-pro")
            || m.hasPrefix("gemini-3.1-pro") || m.hasPrefix("gemini-3-1-pro")
            || m.hasPrefix("gemini-2.5-pro") || m.hasPrefix("gemini-2-5-pro") {
            return Rate(input: 2.00, cacheRead: 0.20, output: 12.00)
        }
        if m.hasPrefix("gemini-") && m.contains("flash") {
            return Rate(input: 0.30, cacheRead: 0.03, output: 2.50)
        }
        if m.hasPrefix("gemini-") {
            return Rate(input: 1.25, cacheRead: 0.125, output: 10.00)
        }

        // Claude family
        if m.hasPrefix("claude-opus") {
            if m.hasPrefix("claude-opus-5-5") || m.hasPrefix("claude-opus-5.5") {
                return Rate(input: 4.00, cacheRead: 0.20, output: 20.00)
            }
            if m.hasPrefix("claude-opus-5") {
                return Rate(input: 5.00, cacheRead: 0.50, output: 25.00)
            }
            if m.hasPrefix("claude-opus-4-5") || m.hasPrefix("claude-opus-4.5")
                || m.hasPrefix("claude-opus-4-6") || m.hasPrefix("claude-opus-4.6")
                || m.hasPrefix("claude-opus-4-7") || m.hasPrefix("claude-opus-4.7")
                || m.hasPrefix("claude-opus-4-8") || m.hasPrefix("claude-opus-4.8")
                || m.hasPrefix("claude-opus-4-9") || m.hasPrefix("claude-opus-4.9") {
                return Rate(input: 5.00, cacheRead: 0.50, output: 25.00)
            }
            if m == "claude-opus-4" || m.hasPrefix("claude-opus-4-") || m.hasPrefix("claude-opus-4.") {
                return Rate(input: 15.00, cacheRead: 1.50, output: 75.00)
            }
            return Rate(input: 15.00, cacheRead: 1.50, output: 75.00)
        }
        if m.hasPrefix("claude-sonnet") {
            if m.hasPrefix("claude-sonnet-5-5") || m.hasPrefix("claude-sonnet-5.5") {
                return Rate(input: 2.00, cacheRead: 0.10, output: 10.00)
            }
            return Rate(input: 3.00, cacheRead: 0.30, output: 15.00)
        }
        if m.hasPrefix("claude-haiku") {
            return Rate(input: 1.00, cacheRead: 0.10, output: 5.00)
        }

        // GPT family
        if m.hasPrefix("gpt-6.2-astra") || m.hasPrefix("gpt-6.3-astra")
            || m.hasPrefix("gpt-6-2-astra") || m.hasPrefix("gpt-6-3-astra") {
            return Rate(input: 8.00, cacheRead: 0.40, output: 40.00)
        }
        if m.hasPrefix("gpt-6-astra") || m.hasPrefix("gpt-6.0-astra") {
            return Rate(input: 10.00, cacheRead: 1.00, output: 50.00)
        }
        if m.hasPrefix("gpt-6") && m.contains("-sol") {
            return Rate(input: 2.00, cacheRead: 0.10, output: 10.00)
        }
        if m.hasPrefix("gpt-5.4") || m.hasPrefix("gpt-5-4") {
            return Rate(input: 2.50, cacheRead: 0.25, output: 15.00)
        }
        if m.hasPrefix("gpt-5") || m.hasPrefix("gpt-6") {
            return Rate(input: 1.25, cacheRead: 0.125, output: 10.00)
        }

        return nil
    }

    public static func costUSD(model rawModel: String, counts: AgyTokenCounts) -> Double {
        guard let r = rate(for: rawModel) else { return 0 }
        let inputCost = (Double(counts.input) / 1_000_000.0) * r.inputPerMillion
        let cacheCost = (Double(counts.cacheRead) / 1_000_000.0) * r.cacheReadPerMillion
        let outputCost = (Double(counts.output) / 1_000_000.0) * r.outputPerMillion
        return inputCost + cacheCost + outputCost
    }

    /// Strips reasoning effort tiers (-high, -xhigh, -tiered, etc.) and date suffixes for clean aggregation,
    /// and canonicalizes bare Gemini 4 codenames (e.g. `gemini-helium` -> `gemini-4-helium`).
    public static func normalizedModelKey(for rawModel: String) -> String {
        let base = stripProviderPrefix(rawModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        guard !base.isEmpty else { return "unknown" }

        let stripped = stripEffortAndDateSuffixes(base)
        let key = stripped.isEmpty ? base : stripped
        return canonicalGemini4Codename(key)
    }

    private static func canonicalGemini4Codename(_ key: String) -> String {
        switch key {
        case "gemini-helium": return "gemini-4-helium"
        case "gemini-neon": return "gemini-4-neon"
        case "gemini-carbon": return "gemini-4-carbon"
        case "gemini-hydrogen": return "gemini-4-hydrogen"
        case "gemini-argon": return "gemini-4-argon"
        default: return key
        }
    }

    public static func displayName(for rawModel: String) -> String {
        let key = normalizedModelKey(for: rawModel)
        if key == "unknown" { return "Unknown" }

        let parts = key.split(separator: "-").map(String.init)
        var tokens: [String] = []
        var i = 0
        while i < parts.count {
            let cur = parts[i]
            if i + 1 < parts.count, isShortDigits(cur), isShortDigits(parts[i + 1]) {
                tokens.append("\(cur).\(parts[i + 1])")
                i += 2
                continue
            }
            switch cur {
            case "gpt": tokens.append("GPT")
            case "o1", "o3", "o4": tokens.append(cur.uppercased())
            default:
                if let first = cur.first {
                    tokens.append(first.uppercased() + cur.dropFirst())
                }
            }
            i += 1
        }
        return tokens.joined(separator: " ")
    }

    private static func stripProviderPrefix(_ s: String) -> String {
        for prefix in ["models/", "google/", "anthropic/", "openai/", "vertex/"] {
            if s.hasPrefix(prefix) { return String(s.dropFirst(prefix.count)) }
        }
        return s
    }

    private static func stripEffortAndDateSuffixes(_ s: String) -> String {
        let removable: Set<String> = [
            "xhigh", "high", "medium", "med", "low", "minimal",
            "tiered", "thinking", "preview", "latest", "exp",
        ]
        var parts = s.split(separator: "-").map(String.init)
        while parts.count > 1, let last = parts.last {
            if removable.contains(last) || isDateStamp(last) {
                parts.removeLast()
            } else {
                break
            }
        }
        return parts.joined(separator: "-")
    }

    private static func isDateStamp(_ s: String) -> Bool {
        s.count == 8 && s.allSatisfy(\.isNumber)
    }

    private static func isShortDigits(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 2 && s.allSatisfy(\.isNumber)
    }
}

import Foundation
@testable import GaugeCore
import Testing

@Suite("Performance Microbenchmark")
struct PerformanceBenchmarkTests {

    @Test("SQLiteStore read + LayoutBuilder.build over 3 accounts, 12 snapshots, 7 runs averages < 500 µs (1,000 iterations)")
    func storeReadAndLayoutBuildBenchmark() async throws {
        let dir = try makeTempDir(prefix: "gauge-bench")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }

        let now = Date()
        let reset = now.addingTimeInterval(3600)

        // 3 accounts
        let accounts: [QuotaAccount] = [
            QuotaAccount(slot: 1, email: "alice@example.com", name: "Alice", tier: "Ultra 20x", tierID: "g1-ultra-tier", primary: true, oauth: true, ideUp: true),
            QuotaAccount(slot: 2, email: "bob@example.com", name: "Bob", tier: "Pro", tierID: "g1-pro-tier", oauth: true),
            QuotaAccount(slot: 3, email: "carol@example.com", name: "Carol", tier: "Free", tierID: "free-tier", oauth: true),
        ]

        // 12 snapshots across all 7 providers
        try await store.putSnapshots(provider: "antigravity", snapshots: [
            QuotaSnapshot(provider: "antigravity", metric: "gemini_models", label: "Gemini models", remaining: 82, total: 100, unit: "%", account: "alice@example.com", series: [QuotaSeries(label: "5-hour", remaining: 82, total: 100, unit: "%", resetAt: reset)], resetAt: reset, updatedAt: now),
            QuotaSnapshot(provider: "antigravity", metric: "claude_models", label: "Claude & GPT models", remaining: 64, total: 100, unit: "%", account: "alice@example.com", series: [QuotaSeries(label: "5-hour", remaining: 64, total: 100, unit: "%", resetAt: reset)], resetAt: reset, updatedAt: now),
            QuotaSnapshot(provider: "antigravity", metric: "other_models", label: "Other", remaining: 100, total: 100, unit: "%", account: "alice@example.com", updatedAt: now),
            QuotaSnapshot(provider: "antigravity", metric: "gemini_models@2", label: "Gemini models", remaining: 91, total: 100, unit: "%", account: "bob@example.com", resetAt: reset, updatedAt: now),
            QuotaSnapshot(provider: "antigravity", metric: "claude_models@2", label: "Claude & GPT models", remaining: 77, total: 100, unit: "%", account: "bob@example.com", resetAt: reset, updatedAt: now),
            QuotaSnapshot(provider: "antigravity", metric: "gemini_models@3", label: "Gemini models", remaining: 45, total: 100, unit: "%", account: "carol@example.com", resetAt: reset, updatedAt: now),
        ])
        try await store.putSnapshots(provider: "google-flow", snapshots: [
            QuotaSnapshot(provider: "google-flow", metric: "flow_credits", label: "Video credits", remaining: 640, total: 1000, unit: "credits", account: "alice@example.com", resetAt: reset, updatedAt: now),
        ])
        try await store.putSnapshots(provider: "colab", snapshots: [
            QuotaSnapshot(provider: "colab", metric: "compute_units", label: "Compute units", remaining: 92.5, total: 100, unit: "units", account: "bob@example.com", updatedAt: now),
        ])
        try await store.putSnapshots(provider: "commandcode", snapshots: [
            QuotaSnapshot(provider: "commandcode", metric: "plan", label: "Plan", remaining: 88, total: 100, unit: "%", series: [QuotaSeries(label: "5-hour", remaining: 88, total: 100, unit: "%", resetAt: reset)], resetAt: reset, updatedAt: now),
        ])
        try await store.putSnapshots(provider: "opendesign", snapshots: [
            QuotaSnapshot(provider: "opendesign", metric: "plan", label: "Design Plan", remaining: 73, total: 100, unit: "%", resetAt: reset, updatedAt: now),
        ])
        try await store.putSnapshots(provider: "gcp-billing", snapshots: [
            QuotaSnapshot(provider: "gcp-billing", metric: "credits_remaining", label: "Promotional credit balance", remaining: 312.45, total: 447.27, unit: "HKD", updatedAt: now),
        ])
        try await store.putSnapshots(provider: "gcp-monitoring", snapshots: [
            QuotaSnapshot(provider: "gcp-monitoring", metric: "gemini_cli_requests", label: "Gemini CLI calls today (PT)", remaining: 142, unit: "calls", resetAt: reset, updatedAt: now),
        ])

        // 7 provider runs
        let providerNames = ["antigravity", "google-flow", "colab", "commandcode", "opendesign", "gcp-billing", "gcp-monitoring"]
        for p in providerNames {
            try await store.putRun(ProviderRunState(provider: p, status: .ok, lastRun: now, nextRun: reset, durationMS: 85))
        }
        let providers = providerNames.map { ProviderMeta(name: $0, title: $0, intervalSeconds: 300) }

        #expect(await store.snapshots().count == 12)
        #expect(await store.runs().count == 7)

        // Warmup
        _ = LayoutBuilder.build(
            snapshots: await store.snapshots(),
            accounts: accounts,
            providers: providers,
            storeSnapshot: await store.allSettingsSnapshot()
        )

        // Run 3 batches of 1,000 iterations and take the best batch average to avoid
        // false regressions from parallel test CPU bursts (e.g. RSA-2048 keygen).
        let iterations = 1_000
        let clock = ContinuousClock()
        var totalGroups = 0
        var batchAvgMicros: [Double] = []
        for _ in 0..<3 {
            let elapsed = await clock.measure {
                for _ in 0..<iterations {
                    let snaps = await store.snapshots()
                    let runs = await store.runs()
                    let settings = await store.allSettingsSnapshot()
                    let layout = LayoutBuilder.build(snapshots: snaps, accounts: accounts, providers: providers, storeSnapshot: settings)
                    totalGroups += layout.count + runs.count
                }
            }
            let totalSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            batchAvgMicros.append((totalSeconds * 1_000_000.0) / Double(iterations))
        }

        let bestAvgMicros = batchAvgMicros.min() ?? .infinity
        let bestTotalMS = bestAvgMicros * Double(iterations) / 1_000.0
        let batchesSummary = batchAvgMicros.map { String(format: "%.2f", $0) }.joined(separator: ", ")
        print(String(
            format: "[Gauge Benchmark] %d iterations x3 (3 accounts, 12 snapshots, 7 runs): best=%.2f ms (%.2f µs/op), batches=[%@] µs/op (checksum=%d)",
            iterations, bestTotalMS, bestAvgMicros, batchesSummary, totalGroups
        ))

        #expect(totalGroups > 0)
        #expect(bestAvgMicros < 500.0, "Expected average read+layout latency < 500 µs, got \(String(format: "%.2f", bestAvgMicros)) µs")
    }
}

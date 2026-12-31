import CryptoKit
import Foundation
@testable import GaugeCore
@testable import GaugeUI
import Testing

@Suite("Antigravity Multi-Terminal Token Usage")
struct AgyUsageTests {
    private func makeShard(
        id: String,
        name: String? = nil,
        kind: AgySourceKind = .local,
        updatedAt: Date = Date(),
        days: [String: [String: AgyTokenCounts]] = [:],
        hours: [String: [String: AgyTokenCounts]] = [:]
    ) -> AgyUsageShard {
        AgyUsageShard(deviceId: id, deviceName: name ?? id, sourceKind: kind, updatedAt: updatedAt, days: days, hours: hours)
    }

    // MARK: - 1. Local Incremental Transcript Scanner

    @Test("AgyLocalScanner parses transcript.jsonl, deduplicates step_index, skips checkpoints/noise, and hits incremental cache")
    func localScannerParsingAndCache() async throws {
        let root = try makeTempDir(prefix: "agy-local")
        defer { try? FileManager.default.removeItem(at: root) }

        let brainDir = root.appendingPathComponent("brain", isDirectory: true)
        let cacheFile = root.appendingPathComponent("agy-usage-cache.json")

        let conv1Logs = brainDir.appendingPathComponent("conv-alpha/.system_generated/logs", isDirectory: true)
        let conv2Logs = brainDir.appendingPathComponent("conv-beta/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: conv1Logs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: conv2Logs, withIntermediateDirectories: true)

        let conv1File = conv1Logs.appendingPathComponent("transcript.jsonl")
        let conv2File = conv2Logs.appendingPathComponent("transcript.jsonl")

        let conv1Lines = [
            #"{"type":"USER_MESSAGE","content":"huge payload without token keys"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":10,"model":"gemini-4-neon-high","created_at":"2026-12-10T08:00:00Z","input_tokens":1000,"cache_read_tokens":500,"output_tokens":100}"#,
            // Duplicate step_index 10 (retry / final DONE replaces earlier attempt)
            #"{"type":"PLANNER_RESPONSE","step_index":10,"model":"gemini-4-neon-high","created_at":"2026-12-10T08:00:12Z","input_tokens":400,"cache_read_tokens":1100,"output_tokens":200}"#,
            // Checkpoint with no model must be skipped
            #"{"type":"CHECKPOINT","step_index":11,"created_at":"2026-12-10T08:01:00Z","input_tokens":999999,"cache_read_tokens":0,"output_tokens":9999}"#,
            // Older than 48h relative to now (2026-12-11T12:00Z) -> kept in days, pruned from hours
            #"{"type":"PLANNER_RESPONSE","step_index":12,"model":"gemini-4-neon-high","created_at":"2026-12-08T05:00:00Z","input_tokens":250,"cache_read_tokens":0,"output_tokens":25}"#,
            // Valid step without step_index
            #"{"type":"PLANNER_RESPONSE","model":"gemini-4-hydrogen-tiered-xhigh","created_at":"2026-12-11T01:00:00Z","input_tokens":300,"cache_read_tokens":700,"output_tokens":50}"#,
            #"not valid json with "input_tokens""#,
        ].joined(separator: "\n") + "\n"
        try Data(conv1Lines.utf8).write(to: conv1File)

        let conv2Lines = [
            #"{"type":"PLANNER_RESPONSE","step_index":1,"model":"gemini-4-neon-high","created_at":"2026-12-10T12:00:00Z","input_tokens":600,"cache_read_tokens":900,"output_tokens":150}"#,
            // Zero tokens line ignored
            #"{"type":"GENERIC","step_index":2,"input_tokens":0,"cache_read_tokens":0,"output_tokens":0}"#,
        ].joined(separator: "\n") + "\n"
        try Data(conv2Lines.utf8).write(to: conv2File)

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = JSONCoding.parseRFC3339("2026-12-11T12:00:00Z")!

        let scanner = AgyLocalScanner(brainDir: brainDir, cacheFile: cacheFile)

        // First scan parses both files and populates days + recent 48h UTC hours (pruning >48h entry)
        let first = await scanner.scan(deviceId: "mac-local", deviceName: "Mac", calendar: utc, now: now)
        #expect(first.parsedFiles == 2)
        #expect(first.cachedFiles == 0)
        #expect(first.shard.days["2026-12-10"]?["gemini-4-neon-high"] == AgyTokenCounts(input: 1000, cacheRead: 2000, output: 350, calls: 2))
        #expect(first.shard.days["2026-12-11"]?["gemini-4-hydrogen-tiered-xhigh"] == AgyTokenCounts(input: 300, cacheRead: 700, output: 50, calls: 1))
        #expect(first.shard.days["2026-12-08"]?["gemini-4-neon-high"] == AgyTokenCounts(input: 250, cacheRead: 0, output: 25, calls: 1))
        #expect(first.shard.hours["2026-12-10T08"]?["gemini-4-neon-high"] == AgyTokenCounts(input: 400, cacheRead: 1100, output: 200, calls: 1))
        #expect(first.shard.hours["2026-12-10T12"]?["gemini-4-neon-high"] == AgyTokenCounts(input: 600, cacheRead: 900, output: 150, calls: 1))
        #expect(first.shard.hours["2026-12-11T01"]?["gemini-4-hydrogen-tiered-xhigh"] == AgyTokenCounts(input: 300, cacheRead: 700, output: 50, calls: 1))
        #expect(first.shard.hours["2026-12-08T05"] == nil)

        // Second scan with a fresh scanner instance reads disk cache and parses 0 files
        let scanner2 = AgyLocalScanner(brainDir: brainDir, cacheFile: cacheFile)
        let second = await scanner2.scan(deviceId: "mac-local", deviceName: "Mac", calendar: utc, now: now)
        #expect(second.parsedFiles == 0)
        #expect(second.cachedFiles == 2)
        #expect(second.shard.days == first.shard.days)
        #expect(second.shard.hours == first.shard.hours)

        // Mutating conv2File invalidates only conv2
        let appended = conv2Lines + #"{"type":"PLANNER_RESPONSE","step_index":3,"model":"claude-sonnet-4-6","created_at":"2026-12-11T09:00:00Z","input_tokens":500,"cache_read_tokens":1500,"output_tokens":250}"# + "\n"
        try Data(appended.utf8).write(to: conv2File)
        let third = await scanner2.scan(deviceId: "mac-local", deviceName: "Mac", calendar: utc, now: now)
        #expect(third.parsedFiles == 1)
        #expect(third.cachedFiles == 1)
        #expect(third.shard.days["2026-12-11"]?["claude-sonnet-4-6"] == AgyTokenCounts(input: 500, cacheRead: 1500, output: 250, calls: 1))

        // Multi-root scanning: defaultBrainDirs includes both antigravity and antigravity-cli; merges & deduplicates symlinks
        let fakeHome = root.appendingPathComponent("fake-home", isDirectory: true)
        let defaults = AgyLocalScanner.defaultBrainDirs(home: fakeHome)
        #expect(defaults.count == 2)
        #expect(defaults[0].path.hasSuffix("/.gemini/antigravity/brain"))
        #expect(defaults[1].path.hasSuffix("/.gemini/antigravity-cli/brain"))

        let ideLogs = defaults[0].appendingPathComponent("conv-ide/.system_generated/logs", isDirectory: true)
        let cliLogs = defaults[1].appendingPathComponent("conv-cli/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: ideLogs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cliLogs, withIntermediateDirectories: true)
        try Data(#"{"type":"PLANNER_RESPONSE","step_index":1,"model":"gemini-4-neon-high","created_at":"2026-12-11T08:00:00Z","input_tokens":1000,"cache_read_tokens":200,"output_tokens":100}"#.utf8 + Data([0x0A]))
            .write(to: ideLogs.appendingPathComponent("transcript.jsonl"))
        try Data(#"{"type":"PLANNER_RESPONSE","step_index":1,"model":"gemini-helium-medium","created_at":"2026-12-11T08:30:00Z","input_tokens":500,"cache_read_tokens":100,"output_tokens":50}"#.utf8 + Data([0x0A]))
            .write(to: cliLogs.appendingPathComponent("transcript.jsonl"))
        // Symlinked duplicate under cli brain must not double-count
        try FileManager.default.createSymbolicLink(
            at: defaults[1].appendingPathComponent("conv-ide-link"),
            withDestinationURL: defaults[0].appendingPathComponent("conv-ide")
        )

        let multiScanner = AgyLocalScanner(brainDirs: defaults, cacheFile: root.appendingPathComponent("multi-cache.json"))
        let multi = await multiScanner.scan(deviceId: "mac-local", deviceName: "Mac", calendar: utc, now: now)
        #expect(multi.parsedFiles == 2)
        #expect(multi.shard.days["2026-12-11"]?["gemini-4-neon-high"] == AgyTokenCounts(input: 1000, cacheRead: 200, output: 100, calls: 1))
        #expect(multi.shard.days["2026-12-11"]?["gemini-helium-medium"] == AgyTokenCounts(input: 500, cacheRead: 100, output: 50, calls: 1))

        // Remote SSH Python collector scans both ~/.gemini/antigravity/brain and ~/.gemini/antigravity-cli/brain without double-counting symlinks
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-"]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = fakeHome.path
        env["TZ"] = "UTC"
        proc.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        try proc.run()
        inPipe.fileHandleForWriting.write(Data(AgySSHScanner.remoteCollectorScript.utf8))
        try inPipe.fileHandleForWriting.close()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
        let remoteShard = try JSONCoding.decode(AgyUsageShard.self, from: outData)
        #expect(remoteShard.days["2026-12-11"]?["gemini-4-neon-high"] == AgyTokenCounts(input: 1000, cacheRead: 200, output: 100, calls: 1))
        #expect(remoteShard.days["2026-12-11"]?["gemini-helium-medium"] == AgyTokenCounts(input: 500, cacheRead: 100, output: 50, calls: 1))
    }

    // MARK: - 2. Antigravity SSH Auto-Discovery & Host Validation

    @Test("AgySSHScanner.discoverHosts merges ssh_windows + app_storage, deduplicates, and blocks injection payloads")
    func sshHostDiscoveryAndValidation() async throws {
        let dir = try makeTempDir(prefix: "agy-ssh")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sshWindows = """
        {
          "version": 1,
          "windows": [
            {"host": "dev-linux"},
            {"host": "-oProxyCommand=touch /tmp/pwn"},
            {"host": "dev@192.0.2.10"}
          ]
        }
        """
        let appStorage = """
        {
          "ssh.recentHosts": "[\\"dev-linux\\",\\"gpu-box_01.local\\",\\"bad host\\",\\"a;rm -rf /\\",\\"-v\\"]",
          "ssh.recentConnections": "[{\\"host\\":\\"dev@192.0.2.10\\"},{\\"host\\":\\"lab:2222\\"},{\\"host\\":\\"$(whoami)\\"}]"
        }
        """
        try Data(sshWindows.utf8).write(to: dir.appendingPathComponent("ssh_windows.json"))
        try Data(appStorage.utf8).write(to: dir.appendingPathComponent("app_storage.json"))

        let hosts = AgySSHScanner.discoverHosts(antigravitySupportDir: dir)
        #expect(hosts == ["dev-linux", "dev@192.0.2.10", "gpu-box_01.local", "lab:2222"])

        // Direct whitelist edge cases
        #expect(!AgySSHScanner.isValidSSHHost(""))
        #expect(!AgySSHScanner.isValidSSHHost("-oBatchMode=no"))
        #expect(!AgySSHScanner.isValidSSHHost("host;id"))
        #expect(!AgySSHScanner.isValidSSHHost("host name"))
        #expect(!AgySSHScanner.isValidSSHHost(String(repeating: "a", count: 129)))
        #expect(AgySSHScanner.isValidSSHHost(String(repeating: "a", count: 128)))

        // collect must reject invalid hosts immediately without spawning ssh
        do {
            _ = try await AgySSHScanner.collect(host: "-oProxyCommand=id", timeout: 2)
            Issue.record("expected invalid SSH host to throw")
        } catch {
            #expect(error.localizedDescription.contains("invalid SSH host"))
        }
    }

    // MARK: - 3. Pricing, Display Names & Multi-Terminal Summary Aggregation

    @Test("AgyPricing rates & display names match table and AgyUsageSnapshot.summary aggregates Today/7d/30d across terminals")
    func pricingAndSummaryAggregation() {
        let rateCases: [(model: String, expected: AgyPricing.Rate?, display: String)] = [
            ("gemini-4-carbon-high", AgyPricing.Rate(input: 4.00, cacheRead: 0.20, output: 20.00), "Gemini 4 Carbon"),
            ("gemini-4-argon", AgyPricing.Rate(input: 4.00, cacheRead: 0.20, output: 20.00), "Gemini 4 Argon"),
            ("gemini-pro-orchestrator-argon", AgyPricing.Rate(input: 4.00, cacheRead: 0.20, output: 20.00), "Gemini Pro Orchestrator Argon"),
            ("gemini-pro-orchestrator", AgyPricing.Rate(input: 4.00, cacheRead: 0.20, output: 20.00), "Gemini Pro Orchestrator"),
            ("gemini-4-neon-high", AgyPricing.Rate(input: 3.00, cacheRead: 0.15, output: 15.00), "Gemini 4 Neon"),
            ("gemini-pro-orchestrator-neon", AgyPricing.Rate(input: 3.00, cacheRead: 0.15, output: 15.00), "Gemini Pro Orchestrator Neon"),
            ("gemini-4-hydrogen-tiered-xhigh", AgyPricing.Rate(input: 1.50, cacheRead: 0.075, output: 7.50), "Gemini 4 Hydrogen"),
            ("gemini-helium-tiered-xhigh", AgyPricing.Rate(input: 1.50, cacheRead: 0.075, output: 7.50), "Gemini 4 Helium"),
            ("gemini-4-helium-medium", AgyPricing.Rate(input: 1.50, cacheRead: 0.075, output: 7.50), "Gemini 4 Helium"),
            ("gemini-3-1-pro", AgyPricing.Rate(input: 2.00, cacheRead: 0.20, output: 12.00), "Gemini 3.1 Pro"),
            ("gemini-3-flash-preview", AgyPricing.Rate(input: 0.30, cacheRead: 0.03, output: 2.50), "Gemini 3 Flash"),
            ("gemini-2.0-experimental", AgyPricing.Rate(input: 1.25, cacheRead: 0.125, output: 10.00), "Gemini 2.0 Experimental"),
            ("claude-opus-5-5", AgyPricing.Rate(input: 4.00, cacheRead: 0.20, output: 20.00), "Claude Opus 5.5"),
            ("claude-opus-4-1", AgyPricing.Rate(input: 15.00, cacheRead: 1.50, output: 75.00), "Claude Opus 4.1"),
            ("claude-sonnet-5-5", AgyPricing.Rate(input: 2.00, cacheRead: 0.10, output: 10.00), "Claude Sonnet 5.5"),
            ("claude-sonnet-4-6-20260514", AgyPricing.Rate(input: 3.00, cacheRead: 0.30, output: 15.00), "Claude Sonnet 4.6"),
            ("claude-haiku-4-5", AgyPricing.Rate(input: 1.00, cacheRead: 0.10, output: 5.00), "Claude Haiku 4.5"),
            ("gpt-6-astra", AgyPricing.Rate(input: 10.00, cacheRead: 1.00, output: 50.00), "GPT 6 Astra"),
            ("gpt-6.2-astra", AgyPricing.Rate(input: 8.00, cacheRead: 0.40, output: 40.00), "GPT 6.2 Astra"),
            ("gpt-6.1-sol", AgyPricing.Rate(input: 2.00, cacheRead: 0.10, output: 10.00), "GPT 6.1 Sol"),
            ("gpt-5.4-high", AgyPricing.Rate(input: 2.50, cacheRead: 0.25, output: 15.00), "GPT 5.4"),
            ("gpt-5-mini", AgyPricing.Rate(input: 1.25, cacheRead: 0.125, output: 10.00), "GPT 5 Mini"),
            ("mystery-custom-v1", nil, "Mystery Custom V1"),
        ]
        for tc in rateCases {
            #expect(AgyPricing.rate(for: tc.model) == tc.expected, "rate mismatch for \(tc.model)")
            #expect(AgyPricing.displayName(for: tc.model) == tc.display, "display mismatch for \(tc.model)")
        }
        #expect(AgyPricing.costUSD(model: "mystery-custom-v1", counts: AgyTokenCounts(input: 1_000_000, output: 500_000, calls: 1)) == 0)

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = JSONCoding.parseRFC3339("2026-12-15T10:00:00Z")!

        // Today (2026-12-15): Mac has neon-high (1M in, 9M cache, 0.5M out => $3.00 + $1.35 + $7.50 = $11.85)
        // Today (2026-12-15): dev-linux has neon-xhigh (1M in, 1M cache, 0 output => $3.00 + $0.15 = $3.15)
        // 3 days ago (2026-12-12): dev-linux has claude-sonnet-4-6 (1M in, 0 cache, 1M out => $3 + $15 = $18.00)
        // 20 days ago (2026-11-25): remote cloud shard has gpt-5.4 (2M in, 0 cache, 0 out => $5.00)
        // 40 days ago (2026-11-05): outside 30d window, ignored
        let macShard = makeShard(
            id: "mac",
            name: "Mac",
            kind: .local,
            updatedAt: now.addingTimeInterval(-30),
            days: [
                "2026-12-15": ["gemini-4-neon-high": AgyTokenCounts(input: 1_000_000, cacheRead: 9_000_000, output: 500_000, calls: 10)],
                "2026-11-05": ["gemini-4-neon-high": AgyTokenCounts(input: 5_000_000, cacheRead: 0, output: 0, calls: 5)],
            ],
            hours: [
                // 2026-12-15T06 UTC -> 06:00 UTC, or 14:00 in Asia/Shanghai (+8)
                "2026-12-15T06": ["gemini-4-neon-high": AgyTokenCounts(input: 600_000, cacheRead: 5_400_000, output: 300_000, calls: 6)],
                "2026-12-15T09": ["gemini-4-neon-high": AgyTokenCounts(input: 400_000, cacheRead: 3_600_000, output: 200_000, calls: 4)],
            ]
        )
        let nasShard = makeShard(
            id: "ssh-dev-linux",
            name: "dev-linux",
            kind: .ssh,
            updatedAt: now.addingTimeInterval(-60),
            days: [
                "2026-12-15": ["gemini-4-neon-xhigh": AgyTokenCounts(input: 1_000_000, cacheRead: 1_000_000, output: 0, calls: 4)],
                "2026-12-12": ["claude-sonnet-4-6": AgyTokenCounts(input: 1_000_000, cacheRead: 0, output: 1_000_000, calls: 2)],
            ],
            hours: [
                // Same UTC hour 06 as Mac's 06 -> merges across terminals in local hour 14 (+8)
                "2026-12-15T06": ["gemini-4-neon-xhigh": AgyTokenCounts(input: 1_000_000, cacheRead: 1_000_000, output: 0, calls: 4)],
            ]
        )
        let cloudShard = makeShard(
            id: "tokyo-linux",
            kind: .cloud,
            updatedAt: now.addingTimeInterval(-48 * 3600), // older than 24h -> offline
            days: [
                "2026-11-25": ["gpt-5.4": AgyTokenCounts(input: 2_000_000, cacheRead: 0, output: 0, calls: 3)],
            ]
        )
        let snapshot = AgyUsageSnapshot(
            shards: [macShard, nasShard, cloudShard],
            status: AgySyncStatus(lastSyncedAt: now, discoveredSSHHosts: ["dev-linux"], explicitSSHHosts: ["offline-box"], sshErrors: ["offline-box": "connection refused"])
        )

        // Today summary (UTC 10:00)
        let today = snapshot.summary(for: .today, now: now, calendar: utc)
        #expect(today.totalTokens == 12_500_000)
        #expect(today.calls == 14)
        #expect(abs((today.cacheHitRate ?? 0) - (10_000_000.0 / 12_000_000.0)) < 0.0001)
        #expect(abs(today.estimatedCostUSD - 15.00) < 0.0001)
        #expect(today.activeBucketLabel == nil)
        // neon-high and neon-xhigh are merged into a single Gemini 4 Neon row
        #expect(today.models.count == 1)
        #expect(today.models[0].model == "gemini-4-neon")
        #expect(today.models[0].displayName == "Gemini 4 Neon")
        // dailySeries for .today shows 24 local hours ("00".."23"), current hour ("10") highlighted
        #expect(today.dailySeries.count == 24)
        #expect(today.dailySeries.first?.date == "00")
        #expect(today.dailySeries.last?.date == "23")
        #expect(today.dailySeries[10].isToday == true)
        #expect(today.dailySeries[6].tokens == 8_300_000) // Mac (6.3M) + dev-linux (2.0M)
        #expect(today.dailySeries[6].detailLabel == "06:00–07:00")
        // Terminals include Mac (online), dev-linux (online), tokyo-linux (cloud synced, online even when hourStart precedes updatedAt or >24h idle), offline-box (ssh error)
        #expect(today.terminals.count == 4)
        #expect(today.terminals[0].deviceId == "mac")
        #expect(today.terminals.first(where: { $0.deviceId == "tokyo-linux" })?.online == true)
        #expect(today.terminals.first(where: { $0.name == "offline-box" })?.error == "connection refused")

        // Regression: cloud shard updated 45m after truncated hourStart must stay online (never falsely marked Offline)
        let hourStart = utc.dateInterval(of: .hour, for: now)!.start
        let freshCloudSnap = AgyUsageSnapshot(shards: [
            makeShard(id: "macbook-pro", name: "MacBook Pro", kind: .cloud, updatedAt: hourStart.addingTimeInterval(45 * 60), days: ["2026-12-15": ["gemini-4-neon": AgyTokenCounts(input: 100, output: 20, calls: 1)]]),
        ])
        #expect(freshCloudSnap.summary(for: .today, now: hourStart, calendar: utc).terminals.first?.online == true)

        // Cross-timezone mapping (+08:00): UTC 06:00 maps to local hour "14", drilldown isolates that single hour
        var plus8 = Calendar(identifier: .gregorian)
        plus8.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let drillHour14 = snapshot.summary(for: .today, now: now, calendar: plus8, selectedBucketKey: "14")
        #expect(drillHour14.dailySeries.count == 24)
        #expect(drillHour14.dailySeries[18].isToday == true) // 10:00Z = 18:00+08
        #expect(drillHour14.dailySeries[14].tokens == 8_300_000)
        #expect(drillHour14.activeBucketLabel == "14:00–15:00")
        #expect(drillHour14.totalTokens == 8_300_000)
        #expect(drillHour14.calls == 10) // 6 Mac + 4 dev-linux
        // Cost at hour 14: Mac (0.6M*3 + 5.4M*0.15 + 0.3M*15 = 1.80+0.81+4.50 = $7.11) + nas (1M*3 + 1M*0.15 = $3.15) = $10.26
        #expect(abs(drillHour14.estimatedCostUSD - 10.26) < 0.0001)
        #expect(drillHour14.terminals.first(where: { $0.deviceId == "mac" })?.tokens == 6_300_000)
        #expect(drillHour14.terminals.first(where: { $0.deviceId == "ssh-dev-linux" })?.tokens == 2_000_000)

        // 7d summary adds 2026-12-12 ($18.00 + 2M tokens); single-day drilldown isolates 2026-12-12
        let week = snapshot.summary(for: .week, now: now, calendar: utc)
        #expect(week.totalTokens == 14_500_000)
        #expect(abs(week.estimatedCostUSD - 33.00) < 0.0001)
        #expect(week.dailySeries.count == 7)
        #expect(week.dailySeries.last?.label == "Today")
        let drillDec12 = snapshot.summary(for: .week, now: now, calendar: utc, selectedBucketKey: "2026-12-12")
        #expect(drillDec12.dailySeries.count == 7)
        #expect(drillDec12.activeBucketLabel == "Dec 12")
        #expect(drillDec12.totalTokens == 2_000_000)
        #expect(abs(drillDec12.estimatedCostUSD - 18.00) < 0.0001)
        #expect(drillDec12.models.count == 1 && drillDec12.models[0].model == "claude-sonnet-4-6")
        #expect(drillDec12.terminals.first(where: { $0.deviceId == "ssh-dev-linux" })?.tokens == 2_000_000)
        #expect(drillDec12.terminals.first(where: { $0.deviceId == "mac" })?.tokens == 0)

        // 30d summary adds 2026-11-25 ($5.00 + 2M tokens) while excluding 2026-11-05
        let month = snapshot.summary(for: .month, now: now, calendar: utc)
        #expect(month.totalTokens == 16_500_000)
        #expect(abs(month.estimatedCostUSD - 38.00) < 0.0001)
        #expect(month.dailySeries.count == 30)
        #expect(month.models.count == 3)
    }

    // MARK: - 4. Zero-Config Bucket Naming, LAN SSH Relay Fallback & Preferred Host Caching

    @Test("AgyGCSSync derives <project>-gauge-usage, auto-creates bucket on 404, normalizes canonical shard names, and falls back across LAN SSH relays")
    func zeroConfigRelayFallbackAndBucketDerivation() async throws {
        let dir = try makeTempDir(prefix: "agy-gcs-zero")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)

        // 4a. Deterministic bucket naming
        #expect(AgyGCSSync.defaultBucketName(project: "demo-cloud") == "demo-cloud-gauge-usage")
        #expect(AgyGCSSync.defaultBucketName(project: "My_Proj:01") == "my-proj-01-gauge-usage")
        let longProj = String(repeating: "p", count: 60)
        let derivedLong = try #require(AgyGCSSync.defaultBucketName(project: longProj))
        #expect(derivedLong.count <= 63 && derivedLong.hasSuffix("-gauge-usage"))
        #expect(AgyGCSSync.defaultBucketName(project: "   ") == nil)

        // 4b. AgySyncConfig persists cloudSyncEnabled and removes legacy manual bucket/project keys
        try await store.set(AgySyncConfig.legacyGCSBucketKey, value: "old-bucket")
        try await store.set(AgySyncConfig.legacyGCSProjectKey, value: "old-proj")
        let cfg = AgySyncConfig(
            enabled: true,
            deviceName: "My Studio Mac",
            autoDiscoverSSH: true,
            extraSSHHosts: ["host-a", "dev-linux", "-bad-host"],
            disabledSSHHosts: ["old-box"],
            cloudSyncEnabled: true
        )
        try await cfg.save(to: store)
        let loadedCfg = await AgySyncConfig.load(from: store)
        #expect(loadedCfg.deviceName == "My Studio Mac")
        #expect(loadedCfg.extraSSHHosts == ["host-a", "dev-linux"])
        #expect(loadedCfg.disabledSSHHosts == ["old-box"])
        #expect(loadedCfg.cloudSyncEnabled)
        #expect(await store.get(AgySyncConfig.legacyGCSBucketKey) == nil)
        #expect(await store.get(AgySyncConfig.legacyGCSProjectKey) == nil)

        // 4c. Local gcloud unavailable -> skips host-a (no_gcloud) -> succeeds via dev-linux -> remembers preferredRelayHost
        final class AttemptLog: @unchecked Sendable {
            private let lock = NSLock()
            var hosts: [String] = []
            var nasNetworkDown = false
            func record(_ h: String) { lock.withLock { hosts.append(h) } }
            func snapshot() -> [String] { lock.withLock { hosts } }
            func isNasDown() -> Bool { lock.withLock { nasNetworkDown } }
            func setNasDown(_ down: Bool) { lock.withLock { nasNetworkDown = down } }
        }
        let log = AttemptLog()
        let now = Date()
        let today = AgyUsageSnapshot.dayString(from: now)
        let remoteShard = makeShard(
            id: "tokyo-vps",
            name: "Tokyo VPS",
            kind: .cloud,
            updatedAt: now.addingTimeInterval(-60),
            days: [today: ["claude-sonnet-4-6": AgyTokenCounts(input: 200_000, cacheRead: 800_000, output: 50_000, calls: 4)]]
        )
        let relayReplyBytes = try JSONCoding.encode([
            "ok": JSONValue.bool(true),
            "bucket": JSONValue.string("demo-cloud-gauge-usage"),
            "uploaded": JSONValue.number(2),
            "shards": try JSONCoding.decode(JSONValue.self, from: try JSONCoding.encode([remoteShard])),
        ])

        let gcs = AgyGCSSync(
            deps: deps,
            localGcloud: { throw ProviderError.notConfigured("no local gcloud") },
            sshRelay: { host, _ in
                log.record(host)
                if log.isNasDown() {
                    if host == "dev-linux" {
                        return Data(#"{"ok":false,"code":"network_error","error":"upstream timeout"}"#.utf8)
                    }
                    return relayReplyBytes
                }
                if host == "host-a" {
                    return Data(#"{"ok":false,"code":"no_gcloud","error":"gcloud CLI not found"}"#.utf8)
                }
                return relayReplyBytes
            }
        )

        let brainDir = dir.appendingPathComponent("brain", isDirectory: true)
        let logDir = brainDir.appendingPathComponent("conv-oauth/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let nowISO = ISO8601DateFormatter().string(from: Date())
        try "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":1,\"created_at\":\"\(nowISO)\",\"input_tokens\":500,\"cache_read_tokens\":0,\"output_tokens\":100}\n"
            .write(to: logDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
        let tracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: dir.appendingPathComponent("cache", isDirectory: true),
            brainDir: brainDir,
            gcsSync: gcs,
            sshDiscover: { [] },
            sshCollect: { host in
                AgyUsageShard(deviceId: "ssh-\(host)", deviceName: host, sourceKind: .ssh, updatedAt: now, days: [:])
            }
        )

        let snap1 = await tracker.refresh(includeRemote: true, force: true)
        #expect(log.snapshot() == ["host-a", "dev-linux"])
        #expect(snap1.status.cloudSyncRelay == "dev-linux")
        #expect(snap1.status.cloudSyncBucket == "demo-cloud-gauge-usage")
        #expect(snap1.status.cloudSyncError == nil)
        #expect(snap1.status.cloudSyncStatus.contains("Synced via dev-linux"))
        #expect(snap1.shards.contains(where: { $0.deviceId == "tokyo-vps" && $0.sourceKind == .cloud }))

        // Second refresh must prioritize remembered preferredRelayHost ("dev-linux") first without probing host-a
        let snap2 = await tracker.refresh(includeRemote: true, force: true)
        #expect(log.snapshot() == ["host-a", "dev-linux", "dev-linux"])
        #expect(snap2.status.cloudSyncRelay == "dev-linux")

        // Third refresh: primary preferredRelayHost ("dev-linux") returns network_error -> falls back to "host-a" & updates preferredRelayHost
        log.setNasDown(true)
        let snap3 = await tracker.refresh(includeRemote: true, force: true)
        #expect(snap3.status.cloudSyncRelay == "host-a")
        #expect(snap3.status.cloudSyncError == nil)
        #expect(log.snapshot() == ["host-a", "dev-linux", "dev-linux", "dev-linux", "host-a"])
        // Fourth refresh immediately starts on the newly remembered preferredRelayHost ("host-a")
        let snap4 = await tracker.refresh(includeRemote: true, force: true)
        #expect(snap4.status.cloudSyncRelay == "host-a")
        #expect(log.snapshot() == ["host-a", "dev-linux", "dev-linux", "dev-linux", "host-a", "host-a"])

        // 4d. When no local gcloud, no LAN host has gcloud, and no OAuth -> gentle .unavailable (no red error)
        let unavailableGCS = AgyGCSSync(
            deps: deps,
            localGcloud: { throw ProviderError.notConfigured("no local gcloud") },
            sshRelay: { _, _ in Data(#"{"ok":false,"code":"no_gcloud","error":"missing"}"#.utf8) },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )
        let outcome = try await unavailableGCS.sync(localShards: [], relayHosts: ["host-a"])
        #expect(outcome == .unavailable(reason: "Sign in or use a LAN gcloud host"))
    }

    // MARK: - 5. Disable Cloud Sync Cleanup (Keep Non-Empty Bucket vs Delete Empty Bucket + Remove Legacy ssh- Objects)

    @Test("Turning off cloudSyncEnabled deletes local/SSH remote shards (including legacy ssh- duplicates), keeps bucket if peers remain, and deletes empty bucket")
    func disableCloudSyncCleanupAndEmptyBucketDeletion() async throws {
        let dir = try makeTempDir(prefix: "agy-cleanup")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)
        let brainDir = dir.appendingPathComponent("brain", isDirectory: true)
        let logDir = brainDir.appendingPathComponent("conv-oauth/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let nowISO = ISO8601DateFormatter().string(from: Date())
        try "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":1,\"created_at\":\"\(nowISO)\",\"input_tokens\":500,\"cache_read_tokens\":0,\"output_tokens\":100}\n"
            .write(to: logDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let now = Date()
        let today = AgyUsageSnapshot.dayString(from: now)
        let macShard = makeShard(id: "studio-mac", name: "Studio Mac", kind: .local, updatedAt: now)
        let nasShard = makeShard(id: "dev-linux", kind: .ssh, updatedAt: now)
        let legacyNas = makeShard(id: "ssh-dev-linux", name: "dev-linux", kind: .ssh, updatedAt: now)
        let peerShard = makeShard(
            id: "tokyo-vps",
            name: "Tokyo VPS",
            kind: .cloud,
            updatedAt: now,
            days: [today: ["gemini-4-neon-high": AgyTokenCounts(input: 1000, cacheRead: 2000, output: 100, calls: 1)]]
        )

        let mockGCS = MockGCSState(
            bucketExists: true,
            initialObjects: [
                "shards/studio-mac.json": try JSONCoding.encode(macShard),
                "shards/dev-linux.json": try JSONCoding.encode(nasShard),
                "shards/ssh-dev-linux.json": try JSONCoding.encode(legacyNas),
                "shards/tokyo-vps.json": try JSONCoding.encode(peerShard),
            ]
        )
        let server = try await LoopbackHTTPServer.start { req in mockGCS.handle(req) }
        defer { server.stop() }

        let gcs = AgyGCSSync(
            deps: deps,
            apiBase: URL(string: "http://127.0.0.1:\(server.port)")!,
            resourceManagerBase: URL(string: "http://127.0.0.1:\(server.port)")!,
            localGcloud: { ("test-bearer-token", "demo-cloud") },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )
        try await AgySyncConfig(enabled: true, deviceName: "Studio Mac", autoDiscoverSSH: true, cloudSyncEnabled: true).save(to: store)

        let tracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: dir.appendingPathComponent("cache", isDirectory: true),
            brainDir: brainDir,
            gcsSync: gcs,
            sshDiscover: { ["dev-linux"] },
            sshCollect: { host in
                AgyUsageShard(deviceId: "ssh-\(host)", deviceName: host, sourceKind: .ssh, updatedAt: now, days: [:])
            }
        )

        let synced = await tracker.refresh(includeRemote: true, force: true)
        #expect(synced.shards.contains(where: { $0.deviceId == "tokyo-vps" && $0.sourceKind == .cloud }))
        // Upload used canonical shards/dev-linux.json (never created a new ssh-dev-linux duplicate)
        #expect(mockGCS.object(named: "shards/dev-linux.json") != nil)

        // Case A: Peer shard tokyo-vps remains -> deletes our 3 objects (including legacy ssh-dev-linux.json), keeps bucket
        try await AgySyncConfig(enabled: true, deviceName: "Studio Mac", autoDiscoverSSH: true, cloudSyncEnabled: false).save(to: store)
        let resKeep = await tracker.disableCloudSyncAndCleanup()
        #expect(resKeep.remoteReached)
        #expect(resKeep.deletedObjects == 3)
        #expect(!resKeep.deletedBucket)
        #expect(mockGCS.isBucketPresent)
        #expect(mockGCS.object(named: "shards/studio-mac.json") == nil)
        #expect(mockGCS.object(named: "shards/dev-linux.json") == nil)
        #expect(mockGCS.object(named: "shards/ssh-dev-linux.json") == nil)
        #expect(mockGCS.object(named: "shards/tokyo-vps.json") != nil)
        let afterOff = await tracker.currentSnapshot()
        #expect(!afterOff.shards.contains(where: { $0.sourceKind == .cloud }))
        #expect(afterOff.status.cloudSyncStatus == "Off")

        // Case B: Remove the last peer shard so bucket becomes empty -> cleanup deletes the empty bucket too
        mockGCS.removeObject("shards/tokyo-vps.json")
        mockGCS.setObject("shards/studio-mac.json", data: try JSONCoding.encode(macShard))
        let resDeleteBucket = await tracker.disableCloudSyncAndCleanup()
        #expect(resDeleteBucket.remoteReached)
        #expect(resDeleteBucket.deletedObjects == 1)
        #expect(resDeleteBucket.deletedBucket)
        #expect(!mockGCS.isBucketPresent)
        #expect(resDeleteBucket.message.contains("removed bucket"))

        // Case C: Concurrent refresh() launched during slow disableCloudSyncAndCleanup() strictly serializes after cleanup completes
        let timeline = LockedArray<String>()
        let slowGCS = AgyGCSSync(
            deps: deps,
            localGcloud: { throw ProviderError.notConfigured("no local gcloud") },
            sshRelay: { _, _ in
                timeline.append("cleanup-start")
                try? await Task.sleep(for: .milliseconds(160))
                timeline.append("cleanup-end")
                return Data(#"{"ok":true,"bucket":"demo-cloud-gauge-usage","deletedObjects":1,"deletedBucket":false}"#.utf8)
            }
        )
        let serialTracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: dir.appendingPathComponent("cache-serial", isDirectory: true),
            brainDir: brainDir,
            gcsSync: slowGCS,
            sshDiscover: { ["dev-linux"] },
            sshCollect: { host in
                timeline.append("refresh-ssh")
                return AgyUsageShard(deviceId: "ssh-\(host)", deviceName: host, sourceKind: .ssh, updatedAt: Date(), days: [:])
            }
        )
        try await AgySyncConfig(enabled: true, deviceName: "Studio Mac", autoDiscoverSSH: true, cloudSyncEnabled: false).save(to: store)
        let cleanupTask = Task { await serialTracker.disableCloudSyncAndCleanup() }
        try await Task.sleep(for: .milliseconds(35))
        let concurrentRefreshTask = Task { await serialTracker.refresh(includeRemote: true, force: true) }
        _ = await cleanupTask.value
        let afterConcurrent = await concurrentRefreshTask.value
        let seq = timeline.all
        #expect(seq == ["cleanup-start", "cleanup-end", "refresh-ssh"])
        #expect(!afterConcurrent.status.isCleaningUpCloud)
        #expect(afterConcurrent.status.cloudSyncStatus == "Off")
    }

    // MARK: - 6. ProcessBox Real Subprocess Safety (SIGPIPE, Concurrent Pipes, Cancel) & host:port

    @Test("AgySSHScanner.runProcess survives SIGPIPE on early exit, captures stdout+stderr concurrently, cancels promptly, and splits host:port")
    func processBoxSafetyAndHostPort() async throws {
        // 6a. host:port parsing & ssh argument assembly
        let hp1 = AgySSHScanner.parseSSHHostPort("lab:2222")
        #expect(hp1.host == "lab" && hp1.port == 2222)
        let hp2 = AgySSHScanner.parseSSHHostPort("abc@192.0.2.10:2222")
        #expect(hp2.host == "abc@192.0.2.10" && hp2.port == 2222)
        let ipv6 = AgySSHScanner.parseSSHHostPort("2001:db8::1")
        #expect(ipv6.host == "2001:db8::1" && ipv6.port == nil)
        let args = try AgySSHScanner.buildSSHArguments(for: "lab:2222")
        #expect(args.suffix(6) == ["-p", "2222", "--", "lab", "python3", "-"])

        // 6b. Writing 4 KiB stdin to an immediately-exiting child must not crash host via SIGPIPE
        let payload = Data(repeating: 0x41, count: 4096)
        let (_, _, falseCode) = try await AgySSHScanner.runProcess(
            executable: "/usr/bin/false",
            arguments: [],
            stdinData: payload,
            timeout: 5
        )
        #expect(falseCode != 0)

        // 6c. Concurrent stdout + stderr capture on fast-exiting child loses zero bytes
        let (outData, errData, okCode) = try await AgySSHScanner.runProcess(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'hello-out'; printf 'hello-err' >&2"],
            stdinData: Data(),
            timeout: 5
        )
        #expect(okCode == 0)
        #expect(String(decoding: outData, as: UTF8.self) == "hello-out")
        #expect(String(decoding: errData, as: UTF8.self) == "hello-err")

        // 6d. Task cancellation terminates child and resumes promptly without hanging
        let start = ContinuousClock.now
        let sleeper = Task {
            try await AgySSHScanner.runProcess(
                executable: "/bin/sleep",
                arguments: ["10"],
                stdinData: Data(),
                timeout: 10
            )
        }
        try await Task.sleep(for: .milliseconds(100))
        sleeper.cancel()
        do {
            _ = try await sleeper.value
            Issue.record("expected CancellationError from cancelled process")
        } catch is CancellationError {
            // Expected
        }
        let elapsed = ContinuousClock.now - start
        #expect(elapsed < .seconds(2))
    }

    // MARK: - 7. Multi-Terminal Dedup, Proportional Cadence & Real Python Relay Script End-to-End

    @Test("AgyUsageTracker deduplicates SSH/GCS shards, tracks proportional cadence, and real relayPythonScript auto-creates bucket, syncs, cleans up, and handles no_gcloud")
    func trackerDedupAndRealPythonRelay() async throws {
        let dir = try makeTempDir(prefix: "agy-dedup")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)
        let brainDir = dir.appendingPathComponent("brain", isDirectory: true)
        try FileManager.default.createDirectory(at: brainDir, withIntermediateDirectories: true)

        let now = Date()
        let today = AgyUsageSnapshot.dayString(from: now)
        let headlessNas = makeShard(
            id: "dev-linux",
            kind: .cloud,
            updatedAt: now.addingTimeInterval(-30),
            days: [today: ["gemini-4-neon-high": AgyTokenCounts(input: 1000, cacheRead: 2000, output: 100, calls: 2)]]
        )
        let tokyoVps = makeShard(
            id: "tokyo-vps",
            name: "Tokyo VPS",
            kind: .cloud,
            updatedAt: now.addingTimeInterval(-60),
            days: [today: ["claude-sonnet-4-6": AgyTokenCounts(input: 400, cacheRead: 600, output: 80, calls: 1)]]
        )

        // Start with bucketExists = false so 404 triggers auto-create in US-WEST1
        let mockGCS = MockGCSState(bucketExists: false, initialObjects: [:])
        let server = try await LoopbackHTTPServer.start { req in mockGCS.handle(req) }
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!

        // 7a. Real Python relay script end-to-end with a fake gcloud shim in PATH
        let fakeBin = dir.appendingPathComponent("fake-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        let fakeGcloud = fakeBin.appendingPathComponent("gcloud")
        let fakeScript = """
        #!/bin/sh
        if [ "$1" = "auth" ]; then printf 'test-bearer-token\\n'; exit 0; fi
        if [ "$1" = "config" ]; then printf 'demo-cloud\\n'; exit 0; fi
        exit 1
        """
        try Data(fakeScript.utf8).write(to: fakeGcloud)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeGcloud.path)

        let syncReqJSON = try JSONCoding.encode([
            "action": JSONValue.string("sync"),
            "location": JSONValue.string("US-WEST1"),
            "apiBase": JSONValue.string(baseURL.absoluteString),
            "resourceManagerBase": JSONValue.string(baseURL.absoluteString),
            "shards": try JSONCoding.decode(JSONValue.self, from: try JSONCoding.encode([
                makeShard(id: "ssh-dev-linux", name: "dev-linux", kind: .ssh, updatedAt: now, days: headlessNas.days),
            ])),
            "skipCanonicalKeys": JSONValue.array([.string("dev-linux")]),
        ])
        let (pySyncOut, pySyncErr, pySyncCode) = try await AgySSHScanner.runProcess(
            executable: "/usr/bin/env",
            arguments: ["PATH=\(fakeBin.path):/usr/bin:/bin", "/usr/bin/python3", "-c", AgyGCSSync.relayPythonScript],
            stdinData: syncReqJSON,
            timeout: 10
        )
        #expect(pySyncCode == 0, "stderr: \(String(decoding: pySyncErr, as: UTF8.self))")
        let syncReplyStr = String(decoding: pySyncOut, as: UTF8.self)
        #expect(syncReplyStr.contains("\"ok\":true"))
        #expect(syncReplyStr.contains("\"bucket\":\"demo-cloud-gauge-usage\""))
        #expect(mockGCS.isBucketPresent)
        #expect(mockGCS.bucketCreateCount == 1)
        let createReq = try #require(mockGCS.capturedCreateRequest)
        let createBodyObj = try #require(try JSONSerialization.jsonObject(with: createReq.body) as? [String: Any])
        let iamConfig = try #require(createBodyObj["iamConfiguration"] as? [String: Any])
        #expect((iamConfig["publicAccessPrevention"] as? String) == "enforced")
        #expect(((iamConfig["uniformBucketLevelAccess"] as? [String: Any])?["enabled"] as? Bool) == true)
        let softDelete = try #require(createBodyObj["softDeletePolicy"] as? [String: Any])
        #expect((softDelete["retentionDurationSeconds"] as? String) == "0")
        // Uploaded shard normalized to shards/dev-linux.json (no ssh- prefix)
        #expect(mockGCS.object(named: "shards/dev-linux.json") != nil)
        #expect(mockGCS.object(named: "shards/ssh-dev-linux.json") == nil)

        // Running relay sync again with existing bucket must NOT call POST /storage/v1/b again
        let (_, _, pySyncCode2) = try await AgySSHScanner.runProcess(
            executable: "/usr/bin/env",
            arguments: ["PATH=\(fakeBin.path):/usr/bin:/bin", "/usr/bin/python3", "-c", AgyGCSSync.relayPythonScript],
            stdinData: syncReqJSON,
            timeout: 10
        )
        #expect(pySyncCode2 == 0)
        #expect(mockGCS.bucketCreateCount == 1)

        // Tier-2 Python fast-path (allowSkipListObjects=true): 304 If-None-Match + 404 object pruning with 0 ListObjects
        mockGCS.setObject("shards/tokyo-vps.json", data: try JSONCoding.encode(tokyoVps))
        let pyListsBeforeFast = mockGCS.listObjectsCallCount
        let fastProbeReq = try JSONCoding.encode([
            "action": JSONValue.string("sync"),
            "apiBase": JSONValue.string(baseURL.absoluteString),
            "resourceManagerBase": JSONValue.string(baseURL.absoluteString),
            "shards": JSONValue.array([]),
            "skipCanonicalKeys": JSONValue.array([.string("dev-linux")]),
            "knownRemoteKeys": JSONValue.array([.string("tokyo-vps"), .string("gone-peer")]),
            "knownETags": JSONValue.object([:]),
            "forceDiscovery": JSONValue.bool(false),
            "allowSkipListObjects": JSONValue.bool(true),
        ])
        let (pyFastOut1, _, pyFastCode1) = try await AgySSHScanner.runProcess(
            executable: "/usr/bin/env",
            arguments: ["PATH=\(fakeBin.path):/usr/bin:/bin", "/usr/bin/python3", "-c", AgyGCSSync.relayPythonScript],
            stdinData: fastProbeReq,
            timeout: 10
        )
        #expect(pyFastCode1 == 0)
        #expect(mockGCS.listObjectsCallCount == pyListsBeforeFast)
        let fastObj1 = try #require(try JSONSerialization.jsonObject(with: pyFastOut1) as? [String: Any])
        #expect((fastObj1["didDiscover"] as? Bool) == false)
        #expect((fastObj1["missingKeys"] as? [String]) == ["gone-peer"])
        let pyTokyoETag = try #require((fastObj1["remoteETags"] as? [String: String])?["tokyo-vps"])

        let fast304Req = try JSONCoding.encode([
            "action": JSONValue.string("sync"),
            "apiBase": JSONValue.string(baseURL.absoluteString),
            "resourceManagerBase": JSONValue.string(baseURL.absoluteString),
            "shards": JSONValue.array([]),
            "skipCanonicalKeys": JSONValue.array([.string("dev-linux")]),
            "knownRemoteKeys": JSONValue.array([.string("tokyo-vps")]),
            "knownETags": JSONValue.object(["tokyo-vps": .string(pyTokyoETag)]),
            "forceDiscovery": JSONValue.bool(false),
            "allowSkipListObjects": JSONValue.bool(true),
        ])
        let (pyFastOut2, _, pyFastCode2) = try await AgySSHScanner.runProcess(
            executable: "/usr/bin/env",
            arguments: ["PATH=\(fakeBin.path):/usr/bin:/bin", "/usr/bin/python3", "-c", AgyGCSSync.relayPythonScript],
            stdinData: fast304Req,
            timeout: 10
        )
        #expect(pyFastCode2 == 0)
        #expect(mockGCS.listObjectsCallCount == pyListsBeforeFast)
        let fastObj2 = try #require(try JSONSerialization.jsonObject(with: pyFastOut2) as? [String: Any])
        #expect((fastObj2["unchangedKeys"] as? [String]) == ["tokyo-vps"])
        #expect(((fastObj2["shards"] as? [Any]) ?? []).isEmpty)
        mockGCS.removeObject("shards/tokyo-vps.json")

        // Security: verify relayPythonScript's loopback_override rejects userinfo@host & query SSRF bypasses
        let ssrfProbeScript = """
        import ast, sys, urllib.parse
        src = sys.stdin.read()
        tree = ast.parse(src)
        ns = {"urllib": urllib}
        for node in tree.body:
            if isinstance(node, ast.FunctionDef) and node.name == "loopback_override":
                exec(compile(ast.Module(body=[node], type_ignores=[]), "<relay>", "exec"), ns)
                break
        fn = ns["loopback_override"]
        default = "https://storage.googleapis.com"
        assert fn("http://127.0.0.1:8080", default) == "http://127.0.0.1:8080"
        assert fn("http://localhost:9000/", default) == "http://localhost:9000"
        assert fn("http://127.0.0.1:80@evil.example.com", default) == default
        assert fn("http://localhost:8080?x=1", default) == default
        assert fn("http://127.0.0.1:8080#frag", default) == default
        assert fn("https://127.0.0.1:8080", default) == default
        print("OK")
        """
        let (ssrfOut, ssrfErr, ssrfCode) = try await AgySSHScanner.runProcess(
            executable: "/usr/bin/python3",
            arguments: ["-c", ssrfProbeScript],
            stdinData: Data(AgyGCSSync.relayPythonScript.utf8),
            timeout: 10
        )
        #expect(ssrfCode == 0, "stderr: \(String(decoding: ssrfErr, as: UTF8.self))")
        #expect(String(decoding: ssrfOut, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "OK")

        // Cleanup via real Python relay deletes shard + empty bucket
        let cleanupReqJSON = Data(#"{"action":"cleanup","canonicalKeys":["ssh-dev-linux"],"apiBase":""#.utf8)
            + Data(baseURL.absoluteString.utf8)
            + Data(#""}"#.utf8)
        let (pyCleanOut, _, pyCleanCode) = try await AgySSHScanner.runProcess(
            executable: "/usr/bin/env",
            arguments: ["PATH=\(fakeBin.path):/usr/bin:/bin", "/usr/bin/python3", "-c", AgyGCSSync.relayPythonScript],
            stdinData: cleanupReqJSON,
            timeout: 10
        )
        #expect(pyCleanCode == 0)
        let cleanReplyStr = String(decoding: pyCleanOut, as: UTF8.self)
        #expect(cleanReplyStr.contains("\"deletedObjects\":1"))
        #expect(cleanReplyStr.contains("\"deletedBucket\":true"))
        #expect(!mockGCS.isBucketPresent)

        // no_gcloud path via real Python relay when gcloud is absent
        let emptyHome = dir.appendingPathComponent("empty-home", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyHome, withIntermediateDirectories: true)
        let (pyNoOut, _, pyNoCode) = try await AgySSHScanner.runProcess(
            executable: "/usr/bin/env",
            arguments: ["-i", "HOME=\(emptyHome.path)", "PATH=/usr/bin:/bin", "/usr/bin/python3", "-c", AgyGCSSync.relayPythonScript],
            stdinData: Data(#"{"action":"sync"}"#.utf8),
            timeout: 10
        )
        #expect(pyNoCode == 0)
        #expect(String(decoding: pyNoOut, as: UTF8.self).contains("\"code\":\"no_gcloud\""))

        // 7b. Tracker proportional cadence + offline/online dedup + disable non-resurrection
        mockGCS.setBucketPresent(true)
        mockGCS.setObject("shards/dev-linux.json", data: try JSONCoding.encode(headlessNas))
        mockGCS.setObject("shards/tokyo-vps.json", data: try JSONCoding.encode(tokyoVps))

        let sshOffline = LockedValue(true)
        let gcs = AgyGCSSync(
            deps: deps,
            apiBase: baseURL,
            resourceManagerBase: baseURL,
            localGcloud: { ("test-bearer-token", "demo-cloud") },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )
        try await AgySyncConfig(enabled: true, deviceName: "Mac", autoDiscoverSSH: true, cloudSyncEnabled: true).save(to: store)

        let tracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: dir.appendingPathComponent("cache", isDirectory: true),
            brainDir: brainDir,
            gcsSync: gcs,
            sshDiscover: { ["dev-linux"] },
            sshCollect: { host in
                if sshOffline.get() { throw ProviderError.network("connection refused") }
                return AgyUsageShard(deviceId: "ssh-\(host)", deviceName: host, sourceKind: .ssh, updatedAt: Date(), days: headlessNas.days)
            }
        )

        let defaultIv = await tracker.effectiveIntervals()
        #expect(defaultIv.local == 60 && defaultIv.remote == 600)
        try await store.set("refresh_antigravity_minutes", value: "15")
        let scaledIv = await tracker.effectiveIntervals()
        #expect(scaledIv.local == 180 && scaledIv.remote == 1800)
        try await store.delete("refresh_antigravity_minutes")

        // Offline SSH adopts cloud dev-linux under single ssh-dev-linux ID without duplication
        let offlineSnap = await tracker.refresh(includeRemote: true, force: true)
        let offlineSummary = offlineSnap.summary(for: .today, now: now)
        #expect(Set(offlineSummary.terminals.map(\.deviceId)).count == offlineSummary.terminals.count)
        let nasOff = try #require(offlineSummary.terminals.first(where: { $0.deviceId == "ssh-dev-linux" }))
        #expect(!nasOff.online && nasOff.tokens == 3100)

        // Online SSH never double-counts with cloud shards/dev-linux.json
        sshOffline.set(false)
        let onlineSnap = await tracker.refresh(includeRemote: true, force: true)
        #expect(onlineSnap.summary(for: .today, now: now).totalTokens == 4180)

        // Disabling dev-linux blocks GCS resurrection
        try await AgySyncConfig(enabled: true, deviceName: "Mac", autoDiscoverSSH: true, disabledSSHHosts: ["dev-linux"], cloudSyncEnabled: true).save(to: store)
        let disabledSnap = await tracker.refresh(includeRemote: true, force: true)
        #expect(!disabledSnap.shards.contains(where: { AgyUsageShard.canonicalHostKey(for: $0.deviceId) == "dev-linux" }))
        #expect(disabledSnap.shards.contains(where: { $0.deviceId == "tokyo-vps" }))

        // Summary hard-dedupes duplicate deviceIds on manually built snapshots
        #expect(AgyUsageSnapshot(shards: [headlessNas, headlessNas]).summary(for: .today, now: now).terminals.count == 1)
    }

    // MARK: - 8. Strict Bucket Creation Idempotency (Never Creates Duplicate Buckets)

    @Test("AgyGCSSync creates deterministic bucket at most once on 404, 0 times if existing, and reuses bucket on 409 Conflict")
    func bucketCreationStrictIdempotency() async throws {
        let dir = try makeTempDir(prefix: "agy-idempotent-bucket")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)
        let macShard = makeShard(id: "studio-mac", name: "Studio Mac", kind: .local)

        // 8a. Absent bucket: 3 consecutive syncs call POST /storage/v1/b exactly 1 time
        let mockAbsent = MockGCSState(bucketExists: false, initialObjects: [:])
        let srvAbsent = try await LoopbackHTTPServer.start { req in mockAbsent.handle(req) }
        defer { srvAbsent.stop() }
        let gcsAbsent = AgyGCSSync(
            deps: deps,
            apiBase: URL(string: "http://127.0.0.1:\(srvAbsent.port)")!,
            resourceManagerBase: URL(string: "http://127.0.0.1:\(srvAbsent.port)")!,
            localGcloud: { ("test-bearer-token", "demo-cloud") },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )
        for _ in 0..<3 {
            let outcome = try await gcsAbsent.sync(localShards: [macShard])
            if case .synced(let res) = outcome {
                #expect(res.bucket == "demo-cloud-gauge-usage")
                #expect(res.uploaded == 1)
            } else {
                Issue.record("expected .synced outcome")
            }
        }
        #expect(mockAbsent.bucketCreateCount == 1)
        #expect(mockAbsent.createdBucketNames == ["demo-cloud-gauge-usage"])
        #expect(mockAbsent.object(named: "shards/studio-mac.json") != nil)
        let swiftCreateReq = try #require(mockAbsent.capturedCreateRequest)
        let swiftCreateObj = try #require(try JSONSerialization.jsonObject(with: swiftCreateReq.body) as? [String: Any])
        let swiftSoftDelete = try #require(swiftCreateObj["softDeletePolicy"] as? [String: Any])
        #expect((swiftSoftDelete["retentionDurationSeconds"] as? String) == "0")

        // 8b. Pre-existing bucket: sync calls POST /storage/v1/b 0 times
        let mockExisting = MockGCSState(bucketExists: true, initialObjects: [:])
        let srvExisting = try await LoopbackHTTPServer.start { req in mockExisting.handle(req) }
        defer { srvExisting.stop() }
        let gcsExisting = AgyGCSSync(
            deps: deps,
            apiBase: URL(string: "http://127.0.0.1:\(srvExisting.port)")!,
            resourceManagerBase: URL(string: "http://127.0.0.1:\(srvExisting.port)")!,
            localGcloud: { ("test-bearer-token", "demo-cloud") },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )
        _ = try await gcsExisting.sync(localShards: [macShard])
        #expect(mockExisting.bucketCreateCount == 0)
        #expect(mockExisting.object(named: "shards/studio-mac.json") != nil)

        // 8c. Concurrent creation returns 409 Conflict: reuses existing deterministic bucket and uploads cleanly
        let mockConflict = MockGCSState(bucketExists: false, initialObjects: [:], forceCreateConflict: true)
        let srvConflict = try await LoopbackHTTPServer.start { req in mockConflict.handle(req) }
        defer { srvConflict.stop() }
        let gcsConflict = AgyGCSSync(
            deps: deps,
            apiBase: URL(string: "http://127.0.0.1:\(srvConflict.port)")!,
            resourceManagerBase: URL(string: "http://127.0.0.1:\(srvConflict.port)")!,
            localGcloud: { ("test-bearer-token", "demo-cloud") },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )
        let conflictOutcome = try await gcsConflict.sync(localShards: [macShard])
        if case .synced(let res) = conflictOutcome {
            #expect(res.bucket == "demo-cloud-gauge-usage")
            #expect(res.uploaded == 1)
        } else {
            Issue.record("expected .synced after 409 Conflict reuse")
        }
        #expect(mockConflict.bucketCreateCount == 1)
        #expect(mockConflict.object(named: "shards/studio-mac.json") != nil)
        // Subsequent sync sees bucket present and issues 0 creates
        _ = try await gcsConflict.sync(localShards: [macShard])
        #expect(mockConflict.bucketCreateCount == 1)
    }

    // MARK: - 9. Tier-3 Google OAuth Fallback, Multi-Project Reuse Scan, Sign-In Prompt & Cleanup

    @Test("Tier-3 Google OAuth scans active projects to reuse existing bucket with 0 creates, caches target, toggles needsCloudSignIn, and cleans up without creating")
    func oauthFallbackProjectScanReuseAndCleanup() async throws {
        let dir = try makeTempDir(prefix: "agy-oauth-tier3")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)
        let brainDir = dir.appendingPathComponent("brain", isDirectory: true)
        let logDir = brainDir.appendingPathComponent("conv-oauth/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let nowISO = ISO8601DateFormatter().string(from: Date())
        try "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":1,\"created_at\":\"\(nowISO)\",\"input_tokens\":500,\"cache_read_tokens\":0,\"output_tokens\":100}\n"
            .write(to: logDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let now = Date()
        let today = AgyUsageSnapshot.dayString(from: now)
        let peerShard = makeShard(
            id: "tokyo-vps",
            name: "Tokyo VPS",
            kind: .cloud,
            updatedAt: now,
            days: [today: ["gemini-4-neon-high": AgyTokenCounts(input: 1200, cacheRead: 2400, output: 120, calls: 2)]]
        )

        let mockGCS = MockGCSState(
            bucketExists: true,
            initialObjects: ["shards/tokyo-vps.json": try JSONCoding.encode(peerShard)],
            activeProjects: ["proj-no-storage", "proj-empty", "demo-cloud", "proj-later"],
            existingBuckets: ["demo-cloud-gauge-usage"],
            forbiddenBuckets: ["proj-no-storage-gauge-usage"]
        )
        let server = try await LoopbackHTTPServer.start { req in mockGCS.handle(req) }
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!

        let oauthSignedIn = LockedValue(false)

        let gcs = AgyGCSSync(
            deps: deps,
            apiBase: baseURL,
            resourceManagerBase: baseURL,
            localGcloud: { throw ProviderError.notConfigured("no local gcloud") },
            sshRelay: { _, _ in Data(#"{"ok":false,"code":"no_gcloud","error":"missing"}"#.utf8) },
            oauthProvider: {
                guard oauthSignedIn.get() else { throw ProviderError.notConfigured("not signed in") }
                return ("test-bearer-token", "Google sign-in")
            }
        )

        try await AgySyncConfig(enabled: true, deviceName: "Studio Mac", autoDiscoverSSH: false, cloudSyncEnabled: true).save(to: store)
        let tracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: dir.appendingPathComponent("cache", isDirectory: true),
            brainDir: brainDir,
            gcsSync: gcs,
            sshDiscover: { [] }
        )

        // 9a. Without local gcloud, SSH gcloud, or OAuth -> needsCloudSignIn = true
        let unauthSnap = await tracker.refresh(includeRemote: true, force: true)
        #expect(unauthSnap.status.needsCloudSignIn)
        #expect(unauthSnap.status.cloudSyncStatus == "Sign in or use a LAN gcloud host")
        #expect(unauthSnap.status.cloudSyncError == nil)

        // 9b. Sign in with OAuth -> scans 4 active projects (skips 403 & 404), reuses existing bucket with 0 creates
        oauthSignedIn.set(true)
        let firstOAuthSnap = await tracker.refresh(includeRemote: true, force: true)
        #expect(!firstOAuthSnap.status.needsCloudSignIn)
        #expect(firstOAuthSnap.status.cloudSyncRelay == "Google sign-in")
        #expect(firstOAuthSnap.status.cloudSyncBucket == "demo-cloud-gauge-usage")
        #expect(firstOAuthSnap.status.cloudSyncError == nil)
        #expect(firstOAuthSnap.shards.contains(where: { $0.deviceId == "tokyo-vps" && $0.sourceKind == .cloud }))
        #expect(mockGCS.bucketCreateCount == 0)
        #expect(mockGCS.projectsListCallCount == 1)
        #expect(!mockGCS.projectsListHadUserProjectHeader)
        #expect(mockGCS.object(named: "shards/studio-mac.json") != nil)

        // 9c. Second refresh hits cached resolvedOAuthTarget directly -> 0 additional /v1/projects calls
        let secondOAuthSnap = await tracker.refresh(includeRemote: true, force: true)
        #expect(secondOAuthSnap.status.cloudSyncBucket == "demo-cloud-gauge-usage")
        #expect(mockGCS.projectsListCallCount == 1)
        #expect(mockGCS.bucketCreateCount == 0)

        // 9d. OAuth cleanup via fresh tracker (uncached target) finds existing bucket, deletes local shard & empty bucket, never creates
        mockGCS.removeObject("shards/tokyo-vps.json")
        let freshTracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: dir.appendingPathComponent("cache-clean", isDirectory: true),
            brainDir: brainDir,
            gcsSync: gcs,
            sshDiscover: { [] }
        )
        try await AgySyncConfig(enabled: true, deviceName: "Studio Mac", autoDiscoverSSH: false, cloudSyncEnabled: false).save(to: store)
        let cleanupRes = await freshTracker.disableCloudSyncAndCleanup()
        #expect(cleanupRes.remoteReached)
        #expect(cleanupRes.relay == "Google sign-in")
        #expect(cleanupRes.deletedObjects == 1)
        #expect(cleanupRes.deletedBucket)
        #expect(!mockGCS.isBucketPresent)
        #expect(mockGCS.bucketCreateCount == 0)
        #expect(!(await freshTracker.currentSnapshot()).status.needsCloudSignIn)
    }

    // MARK: - 10. Dynamic Local Mac Model SF Symbol Mapping

    @Test("AgyUsageFormat.sourceIcon maps SSH, Cloud, and local Mac hardware models / device names")
    @MainActor
    func localMacModelSourceIcons() throws {
        #expect(AgyUsageFormat.sourceIcon(.ssh, deviceName: "dev-linux", hardwareModel: "Mac14,3") == "terminal")
        #expect(AgyUsageFormat.sourceIcon(.cloud, deviceName: "tokyo-vps", hardwareModel: "Mac14,3") == "icloud")
        #expect(AgyUsageFormat.sourceIcon(.cloud, deviceName: "Alex's MacBook Pro", hardwareModel: "Mac14,3") == "laptopcomputer")
        #expect(AgyUsageFormat.sourceIcon(.cloud, deviceName: "Home Box", deviceIcon: "macmini", hardwareModel: "MacBookPro18,1") == "macmini")
        #expect(AgyUsageFormat.sourceIcon(.cloud, deviceName: "dev-linux", deviceIcon: "terminal") == "terminal")
        #expect(AgyUsageFormat.sourceIcon(.cloud, deviceName: "tokyo-vps", deviceIcon: "invalid.symbol") == "icloud")
        #expect(AgyUsageFormat.sourceIcon(.local, deviceName: "Home Mac", hardwareModel: "Macmini9,1") == "macmini")
        #expect(AgyUsageFormat.sourceIcon(.local, deviceName: "Desk Node", hardwareModel: "Mac14,3") == "macmini")
        #expect(AgyUsageFormat.sourceIcon(.local, deviceName: "Mac Studio", hardwareModel: "Mac14,5") == "macstudio")
        #expect(AgyUsageFormat.sourceIcon(.local, deviceName: "iMac", hardwareModel: "Mac14,5") == "desktopcomputer")
        #expect(AgyUsageFormat.sourceIcon(.local, deviceName: "MacBook Pro", hardwareModel: "Mac14,3") == "laptopcomputer")
        #expect(AgyUsageFormat.sourceIcon(.local, deviceName: "Workstation", hardwareModel: "MacPro7,1") == "macpro.gen3")

        // Verify device_icon JSON round-trip and allowlist sanitization
        let shard = AgyUsageShard(deviceId: "home", deviceName: "Home", sourceKind: .local, deviceIcon: "macmini")
        let decoded = try JSONCoding.decode(AgyUsageShard.self, from: try JSONCoding.encode(shard))
        #expect(decoded.deviceIcon == "macmini")
        let badShard = AgyUsageShard(deviceId: "bad", deviceName: "Bad", sourceKind: .cloud, deviceIcon: "evil/../../icon")
        #expect(badShard.deviceIcon == nil)
    }

    // MARK: - 11. Zero-Usage Remote Host Filtering & Auto-Discovered Offline Noise Suppression

    @Test("Zero-usage SSH/cloud shards are never uploaded or shown in Overview, and offline auto-discovered empty hosts stay out of Overview")
    func zeroUsageRemoteHostFiltering() async throws {
        let dir = try makeTempDir(prefix: "agy-empty-filter")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)
        var cfg = AgySyncConfig()
        cfg.deviceName = "Work Mac"
        cfg.extraSSHHosts = ["manual-offline"]
        try await cfg.save(to: store)

        let emptyCloud = makeShard(id: "stale-empty-cloud", name: "stale-empty-cloud", kind: .cloud, days: [:])
        let activeCloud = makeShard(id: "home-mac", name: "Home Mac", kind: .cloud, days: ["2026-12-16": ["gemini-4-neon": AgyTokenCounts(input: 500, output: 100, calls: 1)]])
        let mockGCS = MockGCSState(bucketExists: true, initialObjects: [
            "shards/stale-empty-cloud.json": try JSONCoding.encode(emptyCloud),
            "shards/home-mac.json": try JSONCoding.encode(activeCloud),
        ])
        let server = try await LoopbackHTTPServer.start { req in mockGCS.handle(req) }
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!

        let gcs = AgyGCSSync(
            deps: deps,
            apiBase: baseURL,
            localGcloud: { ("test-bearer-token", "demo-cloud") }
        )

        let tracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: dir.appendingPathComponent("cache"),
            brainDir: dir.appendingPathComponent("empty-brain"),
            gcsSync: gcs,
            sshDiscover: { ["idle-gpu-box", "unreachable-office-box"] },
            sshCollect: { host in
                if host == "idle-gpu-box" {
                    return AgyUsageShard(deviceId: "ssh-\(host)", deviceName: host, sourceKind: .ssh, deviceIcon: "terminal")
                }
                throw ProviderError.network("Operation timed out")
            }
        )

        let snap = await tracker.refresh(includeRemote: true, force: true)
        let summary = snap.summary(for: .month, now: Date())

        // Preferences still sees auto-discovered hosts, but Overview hides empty SSH/cloud shards & unreachable auto-discovered empty hosts
        #expect(snap.status.discoveredSSHHosts == ["idle-gpu-box", "unreachable-office-box"])
        #expect(mockGCS.object(named: "shards/idle-gpu-box.json") == nil)
        #expect(mockGCS.object(named: "shards/work-mac.json") == nil)
        #expect(!summary.terminals.contains(where: { $0.name == "idle-gpu-box" }))
        #expect(!summary.terminals.contains(where: { $0.name == "stale-empty-cloud" }))
        #expect(!summary.terminals.contains(where: { $0.name == "unreachable-office-box" }))
        // Active cloud peer and explicitly added offline extraSSHHost still appear
        #expect(summary.terminals.contains(where: { $0.deviceId == "home-mac" }))
        #expect(summary.terminals.contains(where: { $0.name == "manual-offline" && !$0.online }))
    }

    // MARK: - 12. Class-B Direct Read, ETag 304, 404 Pruning & Discovery Cadence

    @Test("Direct Class B reads with If-None-Match 304 keep cached shards, skip ListObjects until discoveryInterval, and prune 404 remote shards")
    func directReadETag304And404Pruning() async throws {
        let dir = try makeTempDir(prefix: "agy-classb-304")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)
        try await AgySyncConfig(enabled: true, deviceName: "Studio Mac", autoDiscoverSSH: false, cloudSyncEnabled: true).save(to: store)

        let t0 = JSONCoding.parseRFC3339("2026-12-20T08:00:00Z")!
        let clock = TestClock(t0)
        let today = AgyUsageSnapshot.dayString(from: t0)

        let brainDir = dir.appendingPathComponent("brain", isDirectory: true)
        let logDir = brainDir.appendingPathComponent("conv-local/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":1,\"created_at\":\"2026-12-20T07:55:00Z\",\"input_tokens\":500,\"cache_read_tokens\":0,\"output_tokens\":100}\n"
            .write(to: logDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let peerV1 = makeShard(
            id: "tokyo-vps",
            name: "Tokyo VPS",
            kind: .cloud,
            updatedAt: t0,
            days: [today: ["claude-sonnet-4-6": AgyTokenCounts(input: 1000, cacheRead: 2000, output: 100, calls: 2)]]
        )
        let legacyPeer = makeShard(
            id: "ssh-legacy-box",
            name: "legacy-box",
            kind: .cloud,
            updatedAt: t0,
            days: [today: ["gemini-4-neon": AgyTokenCounts(input: 300, cacheRead: 100, output: 50, calls: 1)]]
        )
        let mockGCS = MockGCSState(
            bucketExists: true,
            initialObjects: [
                "shards/tokyo-vps.json": try JSONCoding.encode(peerV1),
                "shards/ssh-legacy-box.json": try JSONCoding.encode(legacyPeer),
            ]
        )
        let server = try await LoopbackHTTPServer.start { req in mockGCS.handle(req) }
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!

        let gcs = AgyGCSSync(
            deps: deps,
            apiBase: baseURL,
            resourceManagerBase: baseURL,
            localGcloud: { ("test-bearer-token", "demo-cloud") },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )

        let cacheDir = dir.appendingPathComponent("cache", isDirectory: true)
        let tracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: cacheDir,
            brainDir: brainDir,
            gcsSync: gcs,
            localInterval: 60,
            remoteInterval: 600,
            minUploadInterval: 1800,
            discoveryInterval: 21600,
            clock: { clock.now() },
            sshDiscover: { [] }
        )

        // Tick 1 (first init): runs discovery (ListObjects = 1), uploads local shard (1), downloads tokyo-vps & ssh-legacy-box
        let snap1 = await tracker.refresh(includeRemote: true, force: false)
        #expect(mockGCS.listObjectsCallCount == 1)
        #expect(mockGCS.uploadCallCount == 1)
        #expect(mockGCS.downloadCallCount == 2)
        #expect(mockGCS.notModifiedCount == 0)
        #expect(snap1.shards.contains(where: { $0.deviceId == "tokyo-vps" && $0.sourceKind == .cloud }))
        #expect(snap1.shards.contains(where: { $0.deviceId == "legacy-box" && $0.sourceKind == .cloud }))
        #expect(snap1.status.cloudSyncStatus == "Synced via local gcloud (3 terminals, 2 cloud)")

        // Tick 2 & Tick 3 (periodic ticks at +15m and +30m, well inside 6h discoveryInterval):
        // ListObjects stays 1; direct GET hits 304 Not Modified; legacy ssh-legacy-box stays preserved (0 false 404s!)
        clock.advance(by: 900)
        let snap2 = await tracker.refreshIfStale()
        clock.advance(by: 900)
        let snap3 = await tracker.refreshIfStale()
        #expect(mockGCS.listObjectsCallCount == 1)
        #expect(mockGCS.uploadCallCount == 1)
        #expect(mockGCS.notModifiedCount == 2)
        #expect(mockGCS.notFoundObjectCount == 0)
        #expect(snap2.shards.contains(where: { $0.deviceId == "tokyo-vps" && $0.sourceKind == .cloud }))
        #expect(snap2.shards.contains(where: { $0.deviceId == "legacy-box" && $0.sourceKind == .cloud }))
        #expect(snap3.shards.contains(where: { $0.deviceId == "tokyo-vps" && $0.sourceKind == .cloud }))
        #expect(snap3.shards.contains(where: { $0.deviceId == "legacy-box" && $0.sourceKind == .cloud }))
        #expect(snap3.status.cloudSyncStatus == "Synced via local gcloud (3 terminals, 2 cloud)")

        // Update remote peer on GCS with an OLDER updatedAt (peer clock rollback) -> GCS is authoritative,
        // so 200 OK body MUST still replace cached .cloud shard without desyncing ETag behind 304!
        let peerV2 = makeShard(
            id: "tokyo-vps",
            name: "Tokyo VPS",
            kind: .cloud,
            updatedAt: t0.addingTimeInterval(-300),
            days: [today: ["claude-sonnet-4-6": AgyTokenCounts(input: 4000, cacheRead: 2000, output: 500, calls: 5)]]
        )
        mockGCS.setObject("shards/tokyo-vps.json", data: try JSONCoding.encode(peerV2))
        clock.advance(by: 900)
        let snap4 = await tracker.refreshIfStale()
        #expect(mockGCS.listObjectsCallCount == 1)
        #expect(snap4.shards.first(where: { $0.deviceId == "tokyo-vps" })?.days[today]?["claude-sonnet-4-6"]?.input == 4000)

        // Delete remote shard on GCS -> next periodic tick gets 404 on direct GET, prunes shard & persisted keys/ETags
        mockGCS.removeObject("shards/tokyo-vps.json")
        clock.advance(by: 900)
        let snap5 = await tracker.refreshIfStale()
        #expect(mockGCS.listObjectsCallCount == 1)
        #expect(mockGCS.notFoundObjectCount == 1)
        #expect(!snap5.shards.contains(where: { $0.deviceId == "tokyo-vps" }))
        #expect(snap5.shards.contains(where: { $0.deviceId == "legacy-box" }))
        #expect(snap5.status.cloudSyncStatus == "Synced via local gcloud (2 terminals, 1 cloud)")

        let stateAfter404 = try JSONCoding.decode(
            AgySyncState.self,
            from: Data(contentsOf: cacheDir.appendingPathComponent("agy-sync-state.json"))
        )
        #expect(stateAfter404.knownRemoteKeys.isEmpty)
        #expect(stateAfter404.remoteETags["tokyo-vps"] == nil)

        // Another periodic tick within 6h does 0 ListObjects and 0 GETs (since tokyo-vps was pruned)
        let downloadsBefore = mockGCS.downloadCallCount
        clock.advance(by: 900)
        _ = await tracker.refreshIfStale()
        #expect(mockGCS.listObjectsCallCount == 1)
        #expect(mockGCS.downloadCallCount == downloadsBefore)

        // Advance past 6h discoveryInterval -> periodic rediscovery fires ListObjects once more
        clock.advance(by: 21600)
        _ = await tracker.refreshIfStale()
        #expect(mockGCS.listObjectsCallCount == 2)
    }

    // MARK: - 13. 0-Other-Devices Fast Path & Persisted Restart Continuity

    @Test("0-other-devices bucket avoids repeated ListObjects, and fresh tracker restart restores agy-sync-state.json with 0 redundant lists/writes")
    func zeroOtherDevicesAndRestartPersistence() async throws {
        let dir = try makeTempDir(prefix: "agy-restart-state")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)
        try await AgySyncConfig(enabled: true, deviceName: "Studio Mac", autoDiscoverSSH: false, cloudSyncEnabled: true).save(to: store)

        let t0 = JSONCoding.parseRFC3339("2026-12-20T10:00:00Z")!
        let clock = TestClock(t0)

        let brainDir = dir.appendingPathComponent("brain", isDirectory: true)
        let logDir = brainDir.appendingPathComponent("conv-only/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":1,\"created_at\":\"2026-12-20T09:50:00Z\",\"input_tokens\":800,\"cache_read_tokens\":200,\"output_tokens\":100}\n"
            .write(to: logDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let mockGCS = MockGCSState(bucketExists: true, initialObjects: [:])
        let server = try await LoopbackHTTPServer.start { req in mockGCS.handle(req) }
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!

        let gcs = AgyGCSSync(
            deps: deps,
            apiBase: baseURL,
            resourceManagerBase: baseURL,
            localGcloud: { ("test-bearer-token", "demo-cloud") },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )

        let cacheDir = dir.appendingPathComponent("cache", isDirectory: true)
        let tracker1 = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: cacheDir,
            brainDir: brainDir,
            gcsSync: gcs,
            localInterval: 60,
            remoteInterval: 600,
            minUploadInterval: 1800,
            discoveryInterval: 21600,
            clock: { clock.now() },
            sshDiscover: { [] }
        )

        // First sync: 1 ListObjects, 1 WriteObject, 0 GETs (only self in bucket)
        _ = await tracker1.refresh(includeRemote: true, force: false)
        #expect(mockGCS.listObjectsCallCount == 1)
        #expect(mockGCS.uploadCallCount == 1)
        #expect(mockGCS.downloadCallCount == 0)

        // Two more periodic ticks on 0-other-devices bucket: 0 additional ListObjects, 0 writes, 0 GETs
        clock.advance(by: 700)
        _ = await tracker1.refreshIfStale()
        clock.advance(by: 700)
        _ = await tracker1.refreshIfStale()
        #expect(mockGCS.listObjectsCallCount == 1)
        #expect(mockGCS.uploadCallCount == 1)
        #expect(mockGCS.downloadCallCount == 0)

        let stateURL = cacheDir.appendingPathComponent("agy-sync-state.json")
        #expect(FileManager.default.fileExists(atPath: stateURL.path))
        let persisted = try JSONCoding.decode(AgySyncState.self, from: Data(contentsOf: stateURL))
        #expect(persisted.lastUploadedBucket == "demo-cloud-gauge-usage")
        #expect(persisted.lastUploadedProject == "demo-cloud")
        #expect(persisted.lastListedAt != nil)
        #expect(persisted.knownRemoteKeys.isEmpty)
        #expect(persisted.lastUploadedHashes["studio-mac"] != nil)

        // Simulate app restart with a brand-new AgyUsageTracker pointing at the same cacheDir.
        // Calling start() runs initial refresh(force: false) -> 0 redundant ListObjects and 0 redundant WriteObjects!
        clock.advance(by: 120)
        let tracker2 = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: cacheDir,
            brainDir: brainDir,
            gcsSync: gcs,
            localInterval: 3600,
            remoteInterval: 3600,
            minUploadInterval: 1800,
            discoveryInterval: 21600,
            clock: { clock.now() },
            sshDiscover: { [] }
        )
        await tracker2.start()
        // Wait for startup's initial refresh task to settle
        for _ in 0..<50 {
            let snap = await tracker2.currentSnapshot()
            if snap.status.lastSyncedAt != nil && !snap.status.isRefreshing { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect((await tracker2.currentSnapshot()).status.lastSyncedAt != nil)
        await tracker2.stop()
        #expect(mockGCS.listObjectsCallCount == 1)
        #expect(mockGCS.uploadCallCount == 1)
        #expect(mockGCS.downloadCallCount == 0)

        // Verify tolerant decoding & validation of partial/invalid/future schema agy-sync-state.json
        let partialState = try JSONCoding.decode(
            AgySyncState.self,
            from: Data(#"{"last_uploaded_bucket":"demo-cloud-gauge-usage","known_remote_keys":["ssh-alpha","alpha"],"remote_etags":{"ssh-alpha":"\"e1\""}}"#.utf8)
        )
        #expect(partialState.lastUploadedBucket == "demo-cloud-gauge-usage")
        #expect(partialState.knownRemoteKeys == ["alpha"])
        #expect(partialState.remoteETags["alpha"] == "\"e1\"")
        #expect(partialState.lastUploadedHashes.isEmpty)

        let futureState = try JSONCoding.decode(
            AgySyncState.self,
            from: Data(#"{"schema":99,"last_uploaded_bucket":"future-bucket"}"#.utf8)
        )
        #expect(futureState.lastUploadedBucket.isEmpty)

        let badSchemaState = try JSONCoding.decode(
            AgySyncState.self,
            from: Data(#"{"schema":0,"last_uploaded_bucket":"demo-cloud-gauge-usage"}"#.utf8)
        )
        #expect(badSchemaState.lastUploadedBucket.isEmpty)

        let invalidBucketState = try JSONCoding.decode(
            AgySyncState.self,
            from: Data(#"{"schema":1,"last_uploaded_bucket":"INVALID..BUCKET"}"#.utf8)
        )
        #expect(invalidBucketState.lastUploadedBucket.isEmpty)

        // Corrupt agy-sync-state.json recovers cleanly on restart (triggers discovery + upload without crashing)
        try Data("{not valid json".utf8).write(to: stateURL)
        let trackerCorrupt = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: cacheDir,
            brainDir: brainDir,
            gcsSync: gcs,
            localInterval: 60,
            remoteInterval: 600,
            minUploadInterval: 1800,
            discoveryInterval: 21600,
            clock: { clock.now() },
            sshDiscover: { [] }
        )
        let corruptListsBefore = mockGCS.listObjectsCallCount
        let corruptUploadsBefore = mockGCS.uploadCallCount
        let recoveredSnap = await trackerCorrupt.refresh(includeRemote: true, force: false)
        #expect(recoveredSnap.status.cloudSyncError == nil)
        #expect(mockGCS.listObjectsCallCount == corruptListsBefore + 1)
        #expect(mockGCS.uploadCallCount == corruptUploadsBefore + 1)

        // Same-name bucket external wipe: deleting our shard in GCS is detected via presentSkippedKeys on discovery & backfilled!
        mockGCS.removeObject("shards/studio-mac.json")
        let uploadsBeforeSelfHeal = mockGCS.uploadCallCount
        let listsBeforeSelfHeal = mockGCS.listObjectsCallCount
        _ = await trackerCorrupt.refresh(includeRemote: true, force: true)
        #expect(mockGCS.uploadCallCount == uploadsBeforeSelfHeal + 1)
        #expect(mockGCS.listObjectsCallCount == listsBeforeSelfHeal + 1)
        #expect(mockGCS.object(named: "shards/studio-mac.json") != nil)

        // Bucket switch backfill: switching Tier-1 gcloud project while BOTH buckets exist switches on discovery
        // and backfills the skipped unchanged shard with upload-only sync (no duplicate 2nd ListObjects!)
        let projBox = LockedValue("demo-cloud")
        let switchGCS = AgyGCSSync(
            deps: deps,
            apiBase: baseURL,
            resourceManagerBase: baseURL,
            localGcloud: { ("test-bearer-token", projBox.get()) },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )
        let switchTracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: cacheDir,
            brainDir: brainDir,
            gcsSync: switchGCS,
            localInterval: 60,
            remoteInterval: 600,
            minUploadInterval: 1800,
            discoveryInterval: 21600,
            clock: { clock.now() },
            sshDiscover: { [] }
        )
        mockGCS.addExistingBucket("alt-cloud-gauge-usage")
        projBox.set("alt-cloud")
        let uploadsBeforeSwitch = mockGCS.uploadCallCount
        let listsBeforeSwitch = mockGCS.listObjectsCallCount
        let switchedSnap = await switchTracker.refresh(includeRemote: true, force: true)
        #expect(switchedSnap.status.cloudSyncBucket == "alt-cloud-gauge-usage")
        #expect(mockGCS.uploadCallCount == uploadsBeforeSwitch + 1)
        #expect(mockGCS.listObjectsCallCount == listsBeforeSwitch + 1)
        let switchedState = try JSONCoding.decode(AgySyncState.self, from: Data(contentsOf: stateURL))
        #expect(switchedState.lastUploadedBucket == "alt-cloud-gauge-usage")
        #expect(switchedState.lastUploadedProject == "alt-cloud")

        // disableCloudSyncAndCleanup removes agy-sync-state.json from disk
        try await AgySyncConfig(enabled: true, deviceName: "Studio Mac", autoDiscoverSSH: false, cloudSyncEnabled: false).save(to: store)
        _ = await switchTracker.disableCloudSyncAndCleanup()
        #expect(!FileManager.default.fileExists(atPath: stateURL.path))
    }

    // MARK: - 14. shardDigest Stability (Hours Roll-Off) & 30m Upload Coalescing vs Manual Flush

    @Test("shardDigest ignores rolling 48h hours roll-off, reacts to days/deviceName/deviceIcon, and coalesces background uploads while manual refresh flushes dirty shards only")
    func shardDigestStabilityAndUploadCoalescing() async throws {
        let dir = try makeTempDir(prefix: "agy-coalesce")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 14a. Direct shardDigest invariants
        let baseDays = ["2026-12-20": ["gemini-4-neon": AgyTokenCounts(input: 1000, cacheRead: 200, output: 100, calls: 2)]]
        let s1 = AgyUsageShard(
            deviceId: "studio-mac",
            deviceName: "Studio Mac",
            sourceKind: .local,
            deviceIcon: "macmini",
            updatedAt: Date(timeIntervalSince1970: 1000),
            days: baseDays,
            hours: ["2026-12-20T08": ["gemini-4-neon": AgyTokenCounts(input: 1000, cacheRead: 200, output: 100, calls: 2)]]
        )
        let sHoursRolledOff = AgyUsageShard(
            deviceId: "studio-mac",
            deviceName: "Studio Mac",
            sourceKind: .local,
            deviceIcon: "macmini",
            updatedAt: Date(timeIntervalSince1970: 999_999),
            days: baseDays,
            hours: [:] // 48h window aged out completely
        )
        let sRenamed = AgyUsageShard(deviceId: "studio-mac", deviceName: "Studio Mac Renamed", sourceKind: .local, deviceIcon: "macmini", days: baseDays)
        let sIconChanged = AgyUsageShard(deviceId: "studio-mac", deviceName: "Studio Mac", sourceKind: .local, deviceIcon: "macstudio", days: baseDays)
        let sDaysChanged = AgyUsageShard(
            deviceId: "studio-mac",
            deviceName: "Studio Mac",
            sourceKind: .local,
            deviceIcon: "macmini",
            days: ["2026-12-20": ["gemini-4-neon": AgyTokenCounts(input: 1500, cacheRead: 200, output: 100, calls: 3)]]
        )

        #expect(AgyUsageTracker.shardDigest(s1) == AgyUsageTracker.shardDigest(sHoursRolledOff))
        #expect(AgyUsageTracker.shardDigest(s1) != AgyUsageTracker.shardDigest(sRenamed))
        #expect(AgyUsageTracker.shardDigest(s1) != AgyUsageTracker.shardDigest(sIconChanged))
        #expect(AgyUsageTracker.shardDigest(s1) != AgyUsageTracker.shardDigest(sDaysChanged))

        // 14b. End-to-end 30m upload coalescing + manual refresh semantics + 48h hours age-out
        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)
        try await AgySyncConfig(enabled: true, deviceName: "Studio Mac", autoDiscoverSSH: false, cloudSyncEnabled: true).save(to: store)

        let t0 = JSONCoding.parseRFC3339("2026-12-20T08:00:00Z")!
        let clock = TestClock(t0)

        let brainDir = dir.appendingPathComponent("brain", isDirectory: true)
        let logDir = brainDir.appendingPathComponent("conv-work/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let transcriptURL = logDir.appendingPathComponent("transcript.jsonl")

        var transcript = "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":1,\"created_at\":\"2026-12-20T07:55:00Z\",\"input_tokens\":500,\"cache_read_tokens\":0,\"output_tokens\":100}\n"
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let mockGCS = MockGCSState(bucketExists: true, initialObjects: [:])
        let server = try await LoopbackHTTPServer.start { req in mockGCS.handle(req) }
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!

        let gcs = AgyGCSSync(
            deps: deps,
            apiBase: baseURL,
            resourceManagerBase: baseURL,
            localGcloud: { ("test-bearer-token", "demo-cloud") },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )

        let tracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: dir.appendingPathComponent("cache", isDirectory: true),
            brainDir: brainDir,
            gcsSync: gcs,
            localInterval: 60,
            remoteInterval: 600,
            minUploadInterval: 1800,
            discoveryInterval: 21600,
            clock: { clock.now() },
            sshDiscover: { [] }
        )

        // Initial upload at t0 -> uploadCallCount = 1
        _ = await tracker.refresh(includeRemote: true, force: false)
        #expect(mockGCS.uploadCallCount == 1)

        // Active coding at t0 + 10m and t0 + 20m -> background ticks coalesce writes (uploadCallCount stays 1!)
        clock.advance(by: 600)
        transcript += "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":2,\"created_at\":\"2026-12-20T08:09:00Z\",\"input_tokens\":600,\"cache_read_tokens\":0,\"output_tokens\":120}\n"
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)
        _ = await tracker.refreshIfStale()
        #expect(mockGCS.uploadCallCount == 1)

        clock.advance(by: 600)
        transcript += "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":3,\"created_at\":\"2026-12-20T08:19:00Z\",\"input_tokens\":700,\"cache_read_tokens\":0,\"output_tokens\":140}\n"
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)
        _ = await tracker.refreshIfStale()
        #expect(mockGCS.uploadCallCount == 1)

        // Advance to t0 + 31m (>= 1800s) -> background tick flushes coalesced dirty shard (uploadCallCount = 2)
        clock.advance(by: 660)
        _ = await tracker.refreshIfStale()
        #expect(mockGCS.uploadCallCount == 2)

        // Manual refresh(force: true) when clean -> 0 uploads (never re-uploads matching digest!), forces ListObjects
        let listsBeforeManual = mockGCS.listObjectsCallCount
        _ = await tracker.refresh(includeRemote: true, force: true)
        #expect(mockGCS.uploadCallCount == 2)
        #expect(mockGCS.listObjectsCallCount == listsBeforeManual + 1)

        // Dirty again only 5m after last upload (inside 30m window) -> manual refresh(force: true) flushes immediately!
        clock.advance(by: 300)
        transcript += "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":4,\"created_at\":\"2026-12-20T08:35:00Z\",\"input_tokens\":900,\"cache_read_tokens\":0,\"output_tokens\":200}\n"
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)
        _ = await tracker.refresh(includeRemote: true, force: true)
        #expect(mockGCS.uploadCallCount == 3)

        // Advance 49 hours so rolling 48h `hours` window completely ages out while `days` is unchanged -> 0 writes!
        clock.advance(by: 49 * 3600)
        let afterRollOff = await tracker.refresh(includeRemote: true, force: true)
        #expect(afterRollOff.shards.first(where: { $0.sourceKind == .local })?.hours.isEmpty == true)
        #expect(mockGCS.uploadCallCount == 3)
    }

    // MARK: - 15. Device Rename Cleanup, Cancellation Safety & Post-Disable Upload Race

    @Test("Local deviceName rename cleans up retired shard without self-duplicating, stop() cancellation leaves status clean, and toggling cloud sync off during SSH skips upload")
    func renameCleanupCancellationAndDisableRace() async throws {
        let dir = try makeTempDir(prefix: "agy-rename-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)
        try await AgySyncConfig(enabled: true, deviceName: "Studio Mac", autoDiscoverSSH: false, cloudSyncEnabled: true).save(to: store)

        let brainDir = dir.appendingPathComponent("brain", isDirectory: true)
        let logDir = brainDir.appendingPathComponent("conv-local/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let nowISO = ISO8601DateFormatter().string(from: Date())
        try "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":1,\"created_at\":\"\(nowISO)\",\"input_tokens\":500,\"cache_read_tokens\":0,\"output_tokens\":100}\n"
            .write(to: logDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let mockGCS = MockGCSState(bucketExists: true, initialObjects: [:])
        let server = try await LoopbackHTTPServer.start { req in mockGCS.handle(req) }
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!

        let gcs = AgyGCSSync(
            deps: deps,
            apiBase: baseURL,
            resourceManagerBase: baseURL,
            localGcloud: { ("test-bearer-token", "demo-cloud") },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )

        // 15a. Device rename: uploads shards/work-mac.json, deletes retired shards/studio-mac.json, keeps bucket, 0 self-dup
        let tracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: dir.appendingPathComponent("cache", isDirectory: true),
            brainDir: brainDir,
            gcsSync: gcs,
            sshDiscover: { [] }
        )
        _ = await tracker.refresh(includeRemote: true, force: true)
        #expect(mockGCS.object(named: "shards/studio-mac.json") != nil)

        try await AgySyncConfig(enabled: true, deviceName: "Work Mac", autoDiscoverSSH: false, cloudSyncEnabled: true).save(to: store)
        let renamedSnap = await tracker.refresh(includeRemote: true, force: true)
        #expect(mockGCS.isBucketPresent)
        #expect(mockGCS.object(named: "shards/work-mac.json") != nil)
        #expect(mockGCS.object(named: "shards/studio-mac.json") == nil)
        #expect(renamedSnap.shards.count == 1 && renamedSnap.shards[0].deviceId == "work-mac")

        // 15b. stop() mid-sync cancels cleanly without corrupting cloudSyncError or sshErrors
        let cancelGCS = AgyGCSSync(
            deps: deps,
            localGcloud: {
                try await Task.sleep(for: .seconds(5))
                return ("test-bearer-token", "demo-cloud")
            },
            oauthProvider: { throw ProviderError.notConfigured("no oauth") }
        )
        let cancelTracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: dir.appendingPathComponent("cache-cancel", isDirectory: true),
            brainDir: brainDir,
            gcsSync: cancelGCS,
            sshDiscover: { [] }
        )
        let inFlight = Task { await cancelTracker.refresh(includeRemote: true, force: true) }
        try await Task.sleep(for: .milliseconds(40))
        await cancelTracker.stop()
        _ = await inFlight.value
        let afterStop = await cancelTracker.currentSnapshot()
        #expect(afterStop.status.cloudSyncError == nil)
        #expect(afterStop.status.cloudSyncStatus != "Sync failed")
        #expect(afterStop.status.sshErrors.isEmpty)
        #expect(!afterStop.status.isRefreshing)

        // 15c. Toggling cloudSyncEnabled OFF + calling disableCloudSyncAndCleanup() concurrently during slow SSH scan
        // skips post-disable GCS upload AND preserves resolvedOAuthTarget so queued cleanup deletes remote shards with 0 /v1/projects scans
        try await AgySyncConfig(enabled: true, deviceName: "Work Mac", autoDiscoverSSH: true, cloudSyncEnabled: true).save(to: store)
        let mockRaceGCS = MockGCSState(
            bucketExists: true,
            initialObjects: [:],
            activeProjects: ["demo-cloud"],
            existingBuckets: ["demo-cloud-gauge-usage"]
        )
        let raceSrv = try await LoopbackHTTPServer.start { req in mockRaceGCS.handle(req) }
        defer { raceSrv.stop() }
        let raceBase = URL(string: "http://127.0.0.1:\(raceSrv.port)")!
        let raceGCS = AgyGCSSync(
            deps: deps,
            apiBase: raceBase,
            resourceManagerBase: raceBase,
            localGcloud: { throw ProviderError.notConfigured("no local gcloud") },
            oauthProvider: { ("test-bearer-token", "Google sign-in") }
        )
        let slowSSH = LockedValue(false)
        let sshEntered = LockedValue(false)
        let raceTracker = AgyUsageTracker(
            store: store,
            deps: deps,
            cacheDir: dir.appendingPathComponent("cache-race", isDirectory: true),
            brainDir: brainDir,
            gcsSync: raceGCS,
            sshDiscover: { ["slow-box"] },
            sshCollect: { host in
                if slowSSH.get() {
                    sshEntered.set(true)
                    try await Task.sleep(for: .milliseconds(120))
                }
                return AgyUsageShard(deviceId: "ssh-\(host)", deviceName: host, sourceKind: .ssh, updatedAt: Date(), days: [:])
            }
        )
        // First sync establishes resolvedOAuthTarget ("demo-cloud", "demo-cloud-gauge-usage") and uploads shards/work-mac.json
        _ = await raceTracker.refresh(includeRemote: true, force: true)
        #expect(mockRaceGCS.object(named: "shards/work-mac.json") != nil)
        #expect(mockRaceGCS.projectsListCallCount == 1)
        let uploadsBeforeDisable = mockRaceGCS.uploadCallCount

        // Trigger slow SSH refresh, then disable cloud sync & queue disableCloudSyncAndCleanup() mid-scan
        slowSSH.set(true)
        try "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":2,\"created_at\":\"\(nowISO)\",\"input_tokens\":700,\"cache_read_tokens\":0,\"output_tokens\":140}\n"
            .write(to: logDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
        let raceRefresh = Task { await raceTracker.refresh(includeRemote: true, force: true) }
        for _ in 0..<50 where !sshEntered.get() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sshEntered.get())
        try await AgySyncConfig(enabled: true, deviceName: "Work Mac", autoDiscoverSSH: true, cloudSyncEnabled: false).save(to: store)
        let cleanupCall = Task { await raceTracker.disableCloudSyncAndCleanup() }
        _ = await raceRefresh.value
        let cleanupResult = await cleanupCall.value
        #expect(mockRaceGCS.uploadCallCount == uploadsBeforeDisable)
        #expect(mockRaceGCS.projectsListCallCount == 1) // preserved resolvedOAuthTarget -> 0 extra /v1/projects scans!
        #expect(cleanupResult.remoteReached)
        #expect(cleanupResult.deletedObjects == 1)
        #expect(cleanupResult.deletedBucket)
        #expect(!mockRaceGCS.isBucketPresent)
        #expect((await raceTracker.currentSnapshot()).status.cloudSyncStatus == "Off")
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ initial: Date) { self.current = initial }
    func now() -> Date { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

// MARK: - Mock GCS & Resource Manager State (backed by shared LoopbackHTTPServer in TestSupport.swift)

private final class MockGCSState: @unchecked Sendable {
    private let lock = NSLock()
    private var bucketExists: Bool
    private var existingBuckets: Set<String>
    private var forbiddenBuckets: Set<String>
    private var activeProjects: [String]
    private var objects: [String: Data]
    private var objectETags: [String: String]
    private var forceCreateConflict: Bool
    private var createRequest: LoopbackRequest?
    private var createCount = 0
    private var createdNames: [String] = []
    private var projectsCalls = 0
    private var projectsUserProjectHeaderSeen = false
    private var listCalls = 0
    private var uploadCalls = 0
    private var downloadCalls = 0
    private var notModifiedCalls = 0
    private var notFoundObjectCalls = 0

    init(
        bucketExists: Bool = true,
        initialObjects: [String: Data],
        forceCreateConflict: Bool = false,
        activeProjects: [String] = [],
        existingBuckets: Set<String>? = nil,
        forbiddenBuckets: Set<String> = []
    ) {
        self.bucketExists = bucketExists
        self.objects = initialObjects
        var etags: [String: String] = [:]
        for (k, v) in initialObjects {
            etags[k] = Self.computeETag(for: v)
        }
        self.objectETags = etags
        self.forceCreateConflict = forceCreateConflict
        self.activeProjects = activeProjects
        self.existingBuckets = existingBuckets ?? (bucketExists ? ["demo-cloud-gauge-usage"] : [])
        self.forbiddenBuckets = forbiddenBuckets
    }

    private static func computeETag(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return "etag-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizeETag(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("W/") || s.hasPrefix("w/") {
            s = String(s.dropFirst(2))
        }
        if s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        return s
    }

    var isBucketPresent: Bool { lock.withLock { bucketExists && !existingBuckets.isEmpty } }
    var capturedCreateRequest: LoopbackRequest? { lock.withLock { createRequest } }
    var bucketCreateCount: Int { lock.withLock { createCount } }
    var createdBucketNames: [String] { lock.withLock { createdNames } }
    var projectsListCallCount: Int { lock.withLock { projectsCalls } }
    var projectsListHadUserProjectHeader: Bool { lock.withLock { projectsUserProjectHeaderSeen } }
    var listObjectsCallCount: Int { lock.withLock { listCalls } }
    var uploadCallCount: Int { lock.withLock { uploadCalls } }
    var downloadCallCount: Int { lock.withLock { downloadCalls } }
    var notModifiedCount: Int { lock.withLock { notModifiedCalls } }
    var notFoundObjectCount: Int { lock.withLock { notFoundObjectCalls } }
    func object(named name: String) -> Data? { lock.withLock { objects[name] } }
    func setObject(_ name: String, data: Data) {
        lock.withLock {
            objects[name] = data
            objectETags[name] = Self.computeETag(for: data)
        }
    }
    func removeObject(_ name: String) {
        lock.withLock {
            _ = objects.removeValue(forKey: name)
            _ = objectETags.removeValue(forKey: name)
        }
    }
    func setBucketPresent(_ v: Bool) {
        lock.withLock {
            bucketExists = v
            if v { existingBuckets.insert("demo-cloud-gauge-usage") } else { existingBuckets.removeAll() }
        }
    }
    func addExistingBucket(_ name: String) {
        lock.withLock {
            bucketExists = true
            existingBuckets.insert(name)
        }
    }

    private static func bucketName(from target: String) -> String? {
        guard let marker = target.range(of: "/b/") else { return nil }
        let rest = target[marker.upperBound...]
        let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? rest.endIndex
        let name = String(rest[..<end])
        return name.isEmpty ? nil : name
    }

    func handle(_ req: LoopbackRequest) -> LoopbackResponse {
        guard req.headers["authorization"] == "Bearer test-bearer-token" else {
            return LoopbackResponse(statusLine: "401 Unauthorized", body: Data("{\"error\":\"missing auth\"}".utf8))
        }

        // GET /v1/projects?filter=lifecycleState:ACTIVE
        if req.method == "GET", req.target.hasPrefix("/v1/projects") {
            let projects = lock.withLock { () -> [String] in
                projectsCalls += 1
                if req.headers["x-goog-user-project"] != nil { projectsUserProjectHeaderSeen = true }
                return activeProjects
            }
            let items = projects.map { "{\"projectId\":\"\($0)\",\"lifecycleState\":\"ACTIVE\"}" }.joined(separator: ",")
            return LoopbackResponse(statusLine: "200 OK", body: Data("{\"projects\":[\(items)]}".utf8))
        }

        // POST /storage/v1/b?project=...
        if req.method == "POST", req.target.hasPrefix("/storage/v1/b?") {
            let parsedName = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any])?["name"] as? String
            let conflict: Bool = lock.withLock {
                createRequest = req
                createCount += 1
                if let parsedName {
                    createdNames.append(parsedName)
                    existingBuckets.insert(parsedName)
                }
                bucketExists = true
                return forceCreateConflict
            }
            if conflict {
                return LoopbackResponse(statusLine: "409 Conflict", body: Data("{\"error\":\"bucket already exists\"}".utf8))
            }
            return LoopbackResponse(statusLine: "200 OK", body: Data("{\"name\":\"\(parsedName ?? "demo-cloud-gauge-usage")\"}".utf8))
        }

        let targetBucket = Self.bucketName(from: req.target)
        if let targetBucket, lock.withLock({ forbiddenBuckets.contains(targetBucket) }) {
            return LoopbackResponse(statusLine: "403 Forbidden", body: Data("{\"error\":\"storage API disabled\"}".utf8))
        }

        // Require target bucket to exist for all bucket/object operations
        let bucketPresent: Bool = lock.withLock {
            guard bucketExists else { return false }
            if let targetBucket { return existingBuckets.contains(targetBucket) }
            return !existingBuckets.isEmpty
        }
        if !bucketPresent {
            return LoopbackResponse(
                statusLine: "404 Not Found",
                body: Data("{\"error\":{\"code\":404,\"message\":\"The specified bucket does not exist.\"}}".utf8)
            )
        }

        // GET /storage/v1/b/<bucket> (bucket metadata probe without /o)
        if req.method == "GET", req.target.hasPrefix("/storage/v1/b/"), !req.target.contains("/o") {
            return LoopbackResponse(
                statusLine: "200 OK",
                body: Data("{\"name\":\"\(targetBucket ?? "demo-cloud-gauge-usage")\"}".utf8)
            )
        }

        // DELETE /storage/v1/b/<bucket>/o/<encodedName>
        if req.method == "DELETE", let range = req.target.range(of: "/o/") {
            let encoded = String(req.target[range.upperBound...])
            let decoded = encoded.removingPercentEncoding ?? encoded
            let removed = lock.withLock { () -> Bool in
                _ = objectETags.removeValue(forKey: decoded)
                return objects.removeValue(forKey: decoded) != nil
            }
            return removed
                ? LoopbackResponse(statusLine: "204 No Content", body: Data())
                : LoopbackResponse(
                    statusLine: "404 Not Found",
                    body: Data("{\"error\":{\"code\":404,\"message\":\"No such object: \(targetBucket ?? "")/\(decoded)\"}}".utf8)
                )
        }

        // DELETE /storage/v1/b/<bucket>
        if req.method == "DELETE", req.target.hasPrefix("/storage/v1/b/"), !req.target.contains("/o") {
            let empty = lock.withLock { objects.isEmpty }
            if !empty {
                return LoopbackResponse(statusLine: "409 Conflict", body: Data("{\"error\":\"bucket not empty\"}".utf8))
            }
            lock.withLock {
                if let targetBucket { existingBuckets.remove(targetBucket) }
                if existingBuckets.isEmpty { bucketExists = false }
            }
            return LoopbackResponse(statusLine: "204 No Content", body: Data())
        }

        // POST /upload/storage/v1/b/<bucket>/o?uploadType=media&name=...
        if req.method == "POST", req.target.hasPrefix("/upload/storage/v1/b/") {
            if let comps = URLComponents(string: "http://127.0.0.1" + req.target),
               let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                let etag = Self.computeETag(for: req.body)
                lock.withLock {
                    uploadCalls += 1
                    objects[name] = req.body
                    objectETags[name] = etag
                }
                return LoopbackResponse(
                    statusLine: "200 OK",
                    headers: ["Content-Type": "application/json", "ETag": "\"\(etag)\""],
                    body: Data("{\"name\":\"\(name)\",\"etag\":\"\(etag)\"}".utf8)
                )
            }
            return LoopbackResponse(statusLine: "400 Bad Request", body: Data("{\"error\":\"missing name\"}".utf8))
        }

        // GET /storage/v1/b/<bucket>/o (with or without query)
        if req.method == "GET", req.target.contains("/o"), !req.target.contains("alt=media") {
            let comps = URLComponents(string: "http://127.0.0.1" + req.target)
            let prefix = comps?.queryItems?.first(where: { $0.name == "prefix" })?.value
            let entries: [(String, String)] = lock.withLock {
                listCalls += 1
                return objects.keys
                    .filter { prefix == nil || $0.hasPrefix(prefix!) }
                    .sorted()
                    .map { ($0, objectETags[$0] ?? "") }
            }
            let items = entries.map { "{\"name\":\"\($0.0)\",\"etag\":\"\($0.1)\"}" }.joined(separator: ",")
            return LoopbackResponse(statusLine: "200 OK", body: Data("{\"items\":[\(items)]}".utf8))
        }

        // GET /storage/v1/b/<bucket>/o/<encodedName>?alt=media
        if req.method == "GET", req.target.contains("alt=media") {
            if let range = req.target.range(of: "/o/"),
               let qIdx = req.target.firstIndex(of: "?") {
                let encoded = String(req.target[range.upperBound..<qIdx])
                let decoded = encoded.removingPercentEncoding ?? encoded
                let fetched: (Data, String)? = lock.withLock {
                    downloadCalls += 1
                    guard let data = objects[decoded] else { return nil }
                    return (data, objectETags[decoded] ?? Self.computeETag(for: data))
                }
                if let (data, etag) = fetched {
                    if let inm = req.headers["if-none-match"] {
                        let norm = Self.normalizeETag(inm)
                        if norm == "*" || norm == etag {
                            lock.withLock { notModifiedCalls += 1 }
                            return LoopbackResponse(
                                statusLine: "304 Not Modified",
                                headers: ["ETag": "\"\(etag)\""],
                                body: Data()
                            )
                        }
                    }
                    return LoopbackResponse(
                        statusLine: "200 OK",
                        headers: ["Content-Type": "application/json", "ETag": "\"\(etag)\""],
                        body: data
                    )
                }
                lock.withLock { notFoundObjectCalls += 1 }
                return LoopbackResponse(
                    statusLine: "404 Not Found",
                    body: Data("{\"error\":{\"code\":404,\"message\":\"No such object: \(targetBucket ?? "")/\(decoded)\"}}".utf8)
                )
            }
            return LoopbackResponse(
                statusLine: "404 Not Found",
                body: Data("{\"error\":{\"code\":404,\"message\":\"No such object\"}}".utf8)
            )
        }

        return LoopbackResponse(statusLine: "404 Not Found", body: Data("{\"error\":\"unhandled \(req.method) \(req.target)\"}".utf8))
    }
}

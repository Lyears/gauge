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
        final class Timeline: @unchecked Sendable {
            private let lock = NSLock()
            var events: [String] = []
            func add(_ e: String) { lock.withLock { events.append(e) } }
            func snapshot() -> [String] { lock.withLock { events } }
        }
        let timeline = Timeline()
        let slowGCS = AgyGCSSync(
            deps: deps,
            localGcloud: { throw ProviderError.notConfigured("no local gcloud") },
            sshRelay: { _, _ in
                timeline.add("cleanup-start")
                try? await Task.sleep(for: .milliseconds(160))
                timeline.add("cleanup-end")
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
                timeline.add("refresh-ssh")
                return AgyUsageShard(deviceId: "ssh-\(host)", deviceName: host, sourceKind: .ssh, updatedAt: Date(), days: [:])
            }
        )
        try await AgySyncConfig(enabled: true, deviceName: "Studio Mac", autoDiscoverSSH: true, cloudSyncEnabled: false).save(to: store)
        let cleanupTask = Task { await serialTracker.disableCloudSyncAndCleanup() }
        try await Task.sleep(for: .milliseconds(35))
        let concurrentRefreshTask = Task { await serialTracker.refresh(includeRemote: true, force: true) }
        _ = await cleanupTask.value
        let afterConcurrent = await concurrentRefreshTask.value
        let seq = timeline.snapshot()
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
        let createBodyStr = String(decoding: createReq.body, as: UTF8.self)
        #expect(createBodyStr.contains("enforced") && createBodyStr.contains("uniformBucketLevelAccess"))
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

        final class SSHMode: @unchecked Sendable {
            private let lock = NSLock()
            var offline = true
            func isOffline() -> Bool { lock.withLock { offline } }
            func setOffline(_ v: Bool) { lock.withLock { offline = v } }
        }
        let sshMode = SSHMode()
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
                if sshMode.isOffline() { throw ProviderError.network("connection refused") }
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
        sshMode.setOffline(false)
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
            if case .synced(_, let bucket, _, _, let uploaded) = outcome {
                #expect(bucket == "demo-cloud-gauge-usage")
                #expect(uploaded == 1)
            } else {
                Issue.record("expected .synced outcome")
            }
        }
        #expect(mockAbsent.bucketCreateCount == 1)
        #expect(mockAbsent.createdBucketNames == ["demo-cloud-gauge-usage"])
        #expect(mockAbsent.object(named: "shards/studio-mac.json") != nil)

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
        if case .synced(_, let bucket, _, _, let uploaded) = conflictOutcome {
            #expect(bucket == "demo-cloud-gauge-usage")
            #expect(uploaded == 1)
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

        final class OAuthToggle: @unchecked Sendable {
            private let lock = NSLock()
            var signedIn = false
            func isSignedIn() -> Bool { lock.withLock { signedIn } }
            func setSignedIn(_ v: Bool) { lock.withLock { signedIn = v } }
        }
        let oauthState = OAuthToggle()

        let gcs = AgyGCSSync(
            deps: deps,
            apiBase: baseURL,
            resourceManagerBase: baseURL,
            localGcloud: { throw ProviderError.notConfigured("no local gcloud") },
            sshRelay: { _, _ in Data(#"{"ok":false,"code":"no_gcloud","error":"missing"}"#.utf8) },
            oauthProvider: {
                guard oauthState.isSignedIn() else { throw ProviderError.notConfigured("not signed in") }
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
        oauthState.setSignedIn(true)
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
}

// MARK: - Mock GCS & Resource Manager State (backed by shared LoopbackHTTPServer in TestSupport.swift)

private final class MockGCSState: @unchecked Sendable {
    private let lock = NSLock()
    private var bucketExists: Bool
    private var existingBuckets: Set<String>
    private var forbiddenBuckets: Set<String>
    private var activeProjects: [String]
    private var objects: [String: Data]
    private var forceStatus: Int?
    private var forceCreateConflict: Bool
    private var createRequest: LoopbackRequest?
    private var createCount = 0
    private var createdNames: [String] = []
    private var projectsCalls = 0
    private var projectsUserProjectHeaderSeen = false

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
        self.forceCreateConflict = forceCreateConflict
        self.activeProjects = activeProjects
        self.existingBuckets = existingBuckets ?? (bucketExists ? ["demo-cloud-gauge-usage"] : [])
        self.forbiddenBuckets = forbiddenBuckets
    }

    var isBucketPresent: Bool { lock.withLock { bucketExists && !existingBuckets.isEmpty } }
    var capturedCreateRequest: LoopbackRequest? { lock.withLock { createRequest } }
    var bucketCreateCount: Int { lock.withLock { createCount } }
    var createdBucketNames: [String] { lock.withLock { createdNames } }
    var projectsListCallCount: Int { lock.withLock { projectsCalls } }
    var projectsListHadUserProjectHeader: Bool { lock.withLock { projectsUserProjectHeaderSeen } }
    func object(named name: String) -> Data? { lock.withLock { objects[name] } }
    func setObject(_ name: String, data: Data) { lock.withLock { objects[name] = data } }
    func removeObject(_ name: String) { lock.withLock { _ = objects.removeValue(forKey: name) } }
    func setBucketPresent(_ v: Bool) {
        lock.withLock {
            bucketExists = v
            if v { existingBuckets.insert("demo-cloud-gauge-usage") } else { existingBuckets.removeAll() }
        }
    }
    func setForceStatus(_ code: Int?) { lock.withLock { forceStatus = code } }

    private static func bucketName(from target: String) -> String? {
        guard let marker = target.range(of: "/b/") else { return nil }
        let rest = target[marker.upperBound...]
        let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? rest.endIndex
        let name = String(rest[..<end])
        return name.isEmpty ? nil : name
    }

    func handle(_ req: LoopbackRequest) -> LoopbackResponse {
        if let code = lock.withLock({ forceStatus }) {
            return LoopbackResponse(statusLine: "\(code) Error", body: Data("{\"error\":\"forced \(code)\"}".utf8))
        }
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
            return LoopbackResponse(statusLine: "404 Not Found", body: Data("{\"error\":\"bucket not found\"}".utf8))
        }

        // DELETE /storage/v1/b/<bucket>/o/<encodedName>
        if req.method == "DELETE", let range = req.target.range(of: "/o/") {
            let encoded = String(req.target[range.upperBound...])
            let decoded = encoded.removingPercentEncoding ?? encoded
            let removed = lock.withLock { objects.removeValue(forKey: decoded) != nil }
            return removed
                ? LoopbackResponse(statusLine: "204 No Content", body: Data())
                : LoopbackResponse(statusLine: "404 Not Found", body: Data("{\"error\":\"object not found\"}".utf8))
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
                lock.withLock { objects[name] = req.body }
                return LoopbackResponse(statusLine: "200 OK", body: Data("{\"name\":\"\(name)\"}".utf8))
            }
            return LoopbackResponse(statusLine: "400 Bad Request", body: Data("{\"error\":\"missing name\"}".utf8))
        }

        // GET /storage/v1/b/<bucket>/o (with or without query)
        if req.method == "GET", req.target.contains("/o"), !req.target.contains("alt=media") {
            let comps = URLComponents(string: "http://127.0.0.1" + req.target)
            let prefix = comps?.queryItems?.first(where: { $0.name == "prefix" })?.value
            let names = lock.withLock {
                Array(objects.keys).filter { prefix == nil || $0.hasPrefix(prefix!) }.sorted()
            }
            let items = names.map { "{\"name\":\"\($0)\"}" }.joined(separator: ",")
            return LoopbackResponse(statusLine: "200 OK", body: Data("{\"items\":[\(items)]}".utf8))
        }

        // GET /storage/v1/b/<bucket>/o/<encodedName>?alt=media
        if req.method == "GET", req.target.contains("alt=media") {
            if let range = req.target.range(of: "/o/"),
               let qIdx = req.target.firstIndex(of: "?") {
                let encoded = String(req.target[range.upperBound..<qIdx])
                let decoded = encoded.removingPercentEncoding ?? encoded
                if let data = lock.withLock({ objects[decoded] }) {
                    return LoopbackResponse(statusLine: "200 OK", body: data)
                }
            }
            return LoopbackResponse(statusLine: "404 Not Found", body: Data("{\"error\":\"not found\"}".utf8))
        }

        return LoopbackResponse(statusLine: "404 Not Found", body: Data("{\"error\":\"unhandled \(req.method) \(req.target)\"}".utf8))
    }
}

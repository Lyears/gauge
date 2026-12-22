import CryptoKit
import Foundation

// MARK: - Local Incremental Transcript Scanner

public struct AgyLocalScanReport: Equatable, Sendable {
    public var shard: AgyUsageShard
    public var parsedFiles: Int
    public var cachedFiles: Int

    public init(shard: AgyUsageShard, parsedFiles: Int = 0, cachedFiles: Int = 0) {
        self.shard = shard
        self.parsedFiles = parsedFiles
        self.cachedFiles = cachedFiles
    }
}

public actor AgyLocalScanner {
    private struct FileCache: Codable {
        var schema: Int = 2
        var files: [String: CachedEntry] = [:]
    }

    private struct CachedEntry: Codable, Equatable {
        var mtimeMicros: Int64
        var sizeBytes: Int64
        var days: [String: [String: AgyTokenCounts]]
        var hours: [String: [String: AgyTokenCounts]]
    }

    private struct TranscriptLine: Decodable {
        let type: String?
        let model: String?
        let step_index: Int?
        let created_at: String?
        let input_tokens: Int64?
        let cache_read_tokens: Int64?
        let output_tokens: Int64?
    }

    private struct StepRecord {
        let day: String
        let utcHour: String
        let model: String
        let counts: AgyTokenCounts
    }

    private static let inputTokensNeedle = Data(#""input_tokens""#.utf8)

    public static func defaultBrainDirs(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [
            home.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true),
            home.appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true),
        ]
    }

    public let brainDirs: [URL]
    public var brainDir: URL { brainDirs[0] }
    public let cacheFile: URL
    private var cache: FileCache?

    public init(brainDir: URL? = nil, cacheFile: URL) {
        self.brainDirs = brainDir.map { [$0] } ?? Self.defaultBrainDirs()
        self.cacheFile = cacheFile
    }

    public init(brainDirs: [URL], cacheFile: URL) {
        self.brainDirs = brainDirs.isEmpty ? Self.defaultBrainDirs() : brainDirs
        self.cacheFile = cacheFile
    }

    public func scan(
        deviceId: String,
        deviceName: String,
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> AgyLocalScanReport {
        var fileCache = loadCacheIfNeeded()
        let fm = FileManager.default

        var activeKeys = Set<String>()
        var seenPaths = Set<String>()
        var parsedFiles = 0
        var cachedFiles = 0
        var cacheDirty = false
        var mergedDays: [String: [String: AgyTokenCounts]] = [:]
        var mergedHours: [String: [String: AgyTokenCounts]] = [:]

        for rootDir in brainDirs {
            guard let convDirs = try? fm.contentsOfDirectory(
                at: rootDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for convDir in convDirs {
                let transcriptURL = convDir
                    .appendingPathComponent(".system_generated", isDirectory: true)
                    .appendingPathComponent("logs", isDirectory: true)
                    .appendingPathComponent("transcript.jsonl", isDirectory: false)
                guard let values = try? transcriptURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                      values.isRegularFile == true else { continue }

                let canonicalPath = transcriptURL.resolvingSymlinksInPath().path
                guard seenPaths.insert(canonicalPath).inserted else { continue }

                let mtime = values.contentModificationDate ?? now
                let mtimeMicros = Int64((mtime.timeIntervalSince1970 * 1_000_000.0).rounded())
                let sizeBytes = Int64(values.fileSize ?? 0)
                let key = Self.cacheKey(for: canonicalPath)
                activeKeys.insert(key)

                let fileDays: [String: [String: AgyTokenCounts]]
                let fileHours: [String: [String: AgyTokenCounts]]
                if let cached = fileCache.files[key],
                   cached.mtimeMicros == mtimeMicros,
                   cached.sizeBytes == sizeBytes {
                    fileDays = cached.days
                    fileHours = cached.hours
                    cachedFiles += 1
                } else {
                    let parsed = Self.parseTranscriptFile(at: transcriptURL, fallbackDate: mtime, calendar: calendar)
                    fileDays = parsed.days
                    fileHours = parsed.hours
                    fileCache.files[key] = CachedEntry(mtimeMicros: mtimeMicros, sizeBytes: sizeBytes, days: fileDays, hours: fileHours)
                    parsedFiles += 1
                    cacheDirty = true
                }

                Self.mergeBuckets(into: &mergedDays, from: fileDays)
                Self.mergeBuckets(into: &mergedHours, from: fileHours)
            }
        }

        let staleKeys = fileCache.files.keys.filter { !activeKeys.contains($0) }
        if !staleKeys.isEmpty {
            for k in staleKeys { fileCache.files.removeValue(forKey: k) }
            cacheDirty = true
        }

        if cacheDirty {
            cache = fileCache
            persistCache(fileCache)
        } else if cache == nil {
            cache = fileCache
        }

        let prunedHours = AgyUsageSnapshot.pruneRecentHours(mergedHours, now: now, keepHours: 48)
        let shard = AgyUsageShard(
            schema: 1,
            deviceId: deviceId,
            deviceName: deviceName,
            sourceKind: .local,
            deviceIcon: AgyUsageShard.detectLocalDeviceIcon(deviceName: deviceName),
            updatedAt: now,
            days: mergedDays,
            hours: prunedHours
        )
        return AgyLocalScanReport(shard: shard, parsedFiles: parsedFiles, cachedFiles: cachedFiles)
    }

    private func loadCacheIfNeeded() -> FileCache {
        if let cache { return cache }
        if let data = try? Data(contentsOf: cacheFile),
           let decoded = try? JSONCoding.decode(FileCache.self, from: data),
           decoded.schema == 2 {
            cache = decoded
            return decoded
        }
        let fresh = FileCache()
        cache = fresh
        return fresh
    }

    private func persistCache(_ fileCache: FileCache) {
        let dir = cacheFile.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONCoding.encode(fileCache) {
            try? data.write(to: cacheFile, options: .atomic)
        }
    }

    private static func cacheKey(for dirName: String) -> String {
        let digest = SHA256.hash(data: Data(dirName.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func parseTranscriptFile(
        at url: URL,
        fallbackDate: Date,
        calendar: Calendar = .current
    ) -> (days: [String: [String: AgyTokenCounts]], hours: [String: [String: AgyTokenCounts]]) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else {
            return ([:], [:])
        }
        let fallbackDay = AgyUsageSnapshot.dayString(from: fallbackDate, calendar: calendar)
        let fallbackUTCHour = AgyUsageSnapshot.utcHourString(from: fallbackDate)
        let decoder = JSONDecoder()

        var byStep: [Int: StepRecord] = [:]
        var unindexed: [StepRecord] = []

        var lineStart = data.startIndex
        let end = data.endIndex
        while lineStart < end {
            let lineEnd = data[lineStart..<end].firstIndex(of: 0x0A) ?? end
            let slice = data[lineStart..<lineEnd]
            lineStart = lineEnd < end ? data.index(after: lineEnd) : end

            guard !slice.isEmpty, slice.range(of: inputTokensNeedle) != nil else { continue }
            guard let row = try? decoder.decode(TranscriptLine.self, from: Data(slice)) else { continue }
            if row.type == "CHECKPOINT" { continue }

            let inp = max(0, row.input_tokens ?? 0)
            let cr = max(0, row.cache_read_tokens ?? 0)
            let out = max(0, row.output_tokens ?? 0)
            guard inp > 0 || cr > 0 || out > 0 else { continue }

            let day: String
            let utcHour: String
            if let rawCreated = row.created_at, let parsed = JSONCoding.parseRFC3339(rawCreated) {
                day = AgyUsageSnapshot.dayString(from: parsed, calendar: calendar)
                utcHour = AgyUsageSnapshot.utcHourString(from: parsed)
            } else {
                day = fallbackDay
                utcHour = fallbackUTCHour
            }

            let rawModel = (row.model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let model = rawModel.isEmpty ? "unknown" : rawModel
            let record = StepRecord(
                day: day,
                utcHour: utcHour,
                model: model,
                counts: AgyTokenCounts(input: inp, cacheRead: cr, output: out, calls: 1)
            )

            if let stepIdx = row.step_index {
                byStep[stepIdx] = record
            } else {
                unindexed.append(record)
            }
        }

        var daysResult: [String: [String: AgyTokenCounts]] = [:]
        var hoursResult: [String: [String: AgyTokenCounts]] = [:]
        func accumulate(_ record: StepRecord) {
            var dModels = daysResult[record.day] ?? [:]
            dModels[record.model] = (dModels[record.model] ?? AgyTokenCounts()).adding(record.counts)
            daysResult[record.day] = dModels

            var hModels = hoursResult[record.utcHour] ?? [:]
            hModels[record.model] = (hModels[record.model] ?? AgyTokenCounts()).adding(record.counts)
            hoursResult[record.utcHour] = hModels
        }
        for record in byStep.values { accumulate(record) }
        for record in unindexed { accumulate(record) }
        return (daysResult, hoursResult)
    }

    private static func mergeBuckets(
        into target: inout [String: [String: AgyTokenCounts]],
        from source: [String: [String: AgyTokenCounts]]
    ) {
        for (bucket, models) in source {
            var existing = target[bucket] ?? [:]
            for (model, counts) in models {
                existing[model] = (existing[model] ?? AgyTokenCounts()).adding(counts)
            }
            target[bucket] = existing
        }
    }
}

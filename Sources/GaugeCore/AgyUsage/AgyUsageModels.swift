import Darwin
import Foundation

// MARK: - Core Token & Shard Models

public struct AgyTokenCounts: Codable, Equatable, Hashable, Sendable {
    public var input: Int64
    public var cacheRead: Int64
    public var output: Int64
    public var calls: Int64

    enum CodingKeys: String, CodingKey {
        case input
        case cacheRead = "cache_read"
        case output
        case calls
    }

    public init(input: Int64 = 0, cacheRead: Int64 = 0, output: Int64 = 0, calls: Int64 = 0) {
        self.input = max(0, input)
        self.cacheRead = max(0, cacheRead)
        self.output = max(0, output)
        self.calls = max(0, calls)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        input = max(0, try c.decodeIfPresent(Int64.self, forKey: .input) ?? 0)
        cacheRead = max(0, try c.decodeIfPresent(Int64.self, forKey: .cacheRead) ?? 0)
        output = max(0, try c.decodeIfPresent(Int64.self, forKey: .output) ?? 0)
        calls = max(0, try c.decodeIfPresent(Int64.self, forKey: .calls) ?? 0)
    }

    public var total: Int64 { input + cacheRead + output }
    public var totalInput: Int64 { input + cacheRead }
    public var isEmpty: Bool { input == 0 && cacheRead == 0 && output == 0 && calls == 0 }

    public var cacheHitRate: Double? {
        let denom = totalInput
        guard denom > 0 else { return nil }
        return Double(cacheRead) / Double(denom)
    }

    public func adding(_ other: AgyTokenCounts) -> AgyTokenCounts {
        AgyTokenCounts(
            input: input + other.input,
            cacheRead: cacheRead + other.cacheRead,
            output: output + other.output,
            calls: calls + other.calls
        )
    }

    public mutating func add(_ other: AgyTokenCounts) {
        input += other.input
        cacheRead += other.cacheRead
        output += other.output
        calls += other.calls
    }
}

public enum AgySourceKind: String, Codable, Equatable, Hashable, Sendable {
    case local
    case ssh
    case cloud
}

/// Pure aggregate usage shard for one terminal (no prompts, file paths, or credentials).
public struct AgyUsageShard: Codable, Equatable, Sendable {
    public var schema: Int
    public var deviceId: String
    public var deviceName: String
    public var sourceKind: AgySourceKind
    public var deviceIcon: String?
    public var updatedAt: Date
    /// Map of local calendar day ("YYYY-MM-DD") -> raw model id -> counts.
    public var days: [String: [String: AgyTokenCounts]]
    /// Map of recent UTC hour ("YYYY-MM-DDTHH", last 48h) -> raw model id -> counts.
    public var hours: [String: [String: AgyTokenCounts]]

    enum CodingKeys: String, CodingKey {
        case schema
        case deviceId = "device_id"
        case deviceName = "device_name"
        case sourceKind = "source_kind"
        case deviceIcon = "device_icon"
        case updatedAt = "updated_at"
        case days
        case hours
    }

    public init(
        schema: Int = 1,
        deviceId: String,
        deviceName: String,
        sourceKind: AgySourceKind = .local,
        deviceIcon: String? = nil,
        updatedAt: Date = Date(),
        days: [String: [String: AgyTokenCounts]] = [:],
        hours: [String: [String: AgyTokenCounts]] = [:]
    ) {
        self.schema = schema
        self.deviceId = Self.sanitizeDeviceId(deviceId)
        self.deviceName = deviceName.isEmpty ? self.deviceId : deviceName
        self.sourceKind = sourceKind
        self.deviceIcon = Self.sanitizeDeviceIcon(deviceIcon)
        self.updatedAt = updatedAt
        self.days = days
        self.hours = hours
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        let rawId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? "device"
        deviceId = Self.sanitizeDeviceId(rawId)
        let rawName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        deviceName = rawName.isEmpty ? deviceId : rawName
        sourceKind = try c.decodeIfPresent(AgySourceKind.self, forKey: .sourceKind) ?? .cloud
        deviceIcon = Self.sanitizeDeviceIcon(try c.decodeIfPresent(String.self, forKey: .deviceIcon))
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(timeIntervalSince1970: 0)
        days = try c.decodeIfPresent([String: [String: AgyTokenCounts]].self, forKey: .days) ?? [:]
        hours = try c.decodeIfPresent([String: [String: AgyTokenCounts]].self, forKey: .hours) ?? [:]
    }

    public var hasAnyUsage: Bool {
        days.values.contains { $0.values.contains { !$0.isEmpty } }
            || hours.values.contains { $0.values.contains { !$0.isEmpty } }
    }

    public static let allowedDeviceIcons: Set<String> = [
        "macmini", "macstudio", "macpro.gen3", "desktopcomputer", "laptopcomputer", "terminal", "icloud",
    ]

    public static let localHardwareModel: String = {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 else { return "" }
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }()

    private static let macMiniModelIDs: Set<String> = ["mac14,3", "mac14,12", "mac16,10", "mac16,11"]
    private static let macStudioModelIDs: Set<String> = ["mac13,1", "mac13,2", "mac14,13", "mac14,14", "mac15,14", "mac16,9"]
    private static let macProModelIDs: Set<String> = ["mac14,8"]
    private static let iMacModelIDs: Set<String> = ["mac15,4", "mac15,5", "mac16,2", "mac16,3"]

    public static func sanitizeDeviceIcon(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              allowedDeviceIcons.contains(trimmed) else { return nil }
        return trimmed
    }

    private static func iconFromDeviceName(_ deviceName: String) -> String? {
        let name = deviceName.lowercased()
        if name.contains("macbook") { return "laptopcomputer" }
        if name.contains("macmini") || name.contains("mac mini") { return "macmini" }
        if name.contains("macstudio") || name.contains("mac studio") { return "macstudio" }
        if name.contains("macpro") || name.contains("mac pro") { return "macpro.gen3" }
        if name.contains("imac") { return "desktopcomputer" }
        return nil
    }

    public static func detectLocalDeviceIcon(deviceName: String = "", hardwareModel: String? = nil) -> String {
        if let byName = iconFromDeviceName(deviceName) { return byName }
        let model = (hardwareModel ?? localHardwareModel).lowercased()
        if model.contains("macmini") || macMiniModelIDs.contains(model) { return "macmini" }
        if model.contains("macstudio") || macStudioModelIDs.contains(model) { return "macstudio" }
        if model.contains("macpro") || macProModelIDs.contains(model) { return "macpro.gen3" }
        if model.contains("imac") || iMacModelIDs.contains(model) { return "desktopcomputer" }
        return "laptopcomputer"
    }

    public static func resolveDeviceIcon(
        stored: String?,
        sourceKind: AgySourceKind,
        deviceName: String = "",
        hardwareModel: String? = nil
    ) -> String {
        if let valid = sanitizeDeviceIcon(stored) { return valid }
        if sourceKind == .ssh { return "terminal" }
        if let byName = iconFromDeviceName(deviceName) { return byName }
        if sourceKind == .local {
            return detectLocalDeviceIcon(deviceName: deviceName, hardwareModel: hardwareModel)
        }
        return "icloud"
    }

    public static func sanitizeDeviceId(_ raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        out.reserveCapacity(min(lowered.count, 64))
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            let v = scalar.value
            let isAlphaNum = (v >= 97 && v <= 122) || (v >= 48 && v <= 57)
            let isExtra = v == 45 || v == 95 || v == 46 // - _ .
            if isAlphaNum || isExtra {
                if v == 46 && out.isEmpty { continue }
                out.unicodeScalars.append(scalar)
                prevDash = (v == 45)
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
            if out.count >= 64 { break }
        }
        while out.hasSuffix("-") || out.hasSuffix(".") { out.removeLast() }
        return out.isEmpty ? "device" : out
    }

    /// Canonical host/device key stripping any leading "ssh-" prefix so SSH and GCS shards for the same host dedupe cleanly.
    public static func canonicalHostKey(for raw: String) -> String {
        let s = sanitizeDeviceId(raw)
        if s.hasPrefix("ssh-"), s.count > 4 {
            return String(s.dropFirst(4))
        }
        return s
    }
}

public enum AgyUsageRange: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case today
    case week
    case month

    public var label: String {
        switch self {
        case .today: "Today"
        case .week: "7d"
        case .month: "30d"
        }
    }

    public var summaryDays: Int {
        switch self {
        case .today: 1
        case .week: 7
        case .month: 30
        }
    }

    public var chartDays: Int {
        switch self {
        case .today: 24
        case .week: 7
        case .month: 30
        }
    }
}

public struct AgyDailyPoint: Equatable, Hashable, Identifiable, Sendable {
    public var id: String { date }
    /// Bucket key: `"00"`..`"23"` for `.today` hourly view, or `"YYYY-MM-DD"` for `.week`/`.month`.
    public var date: String
    /// Short axis label (`"00"`..`"23"` or `"Dec 15"`).
    public var label: String
    /// Detail/hover label (`"21:00–22:00"` or `"Dec 15"`).
    public var detailLabel: String
    public var tokens: Int64
    public var costUSD: Double
    /// Highlights the current local hour in `.today`, or today's bar in `.week`/`.month`.
    public var isToday: Bool

    public init(
        date: String,
        tokens: Int64 = 0,
        costUSD: Double = 0,
        isToday: Bool = false,
        label: String = "",
        detailLabel: String = ""
    ) {
        self.date = date
        self.tokens = tokens
        self.costUSD = costUSD
        self.isToday = isToday
        self.label = label.isEmpty ? date : label
        self.detailLabel = detailLabel.isEmpty ? self.label : detailLabel
    }
}

public struct AgyTerminalBreakdown: Equatable, Hashable, Identifiable, Sendable {
    public var id: String { deviceId }
    public var deviceId: String
    public var name: String
    public var sourceKind: AgySourceKind
    public var deviceIcon: String?
    public var tokens: Int64
    public var costUSD: Double
    public var calls: Int64
    public var updatedAt: Date?
    public var online: Bool
    public var error: String?

    public init(
        deviceId: String,
        name: String,
        sourceKind: AgySourceKind,
        deviceIcon: String? = nil,
        tokens: Int64 = 0,
        costUSD: Double = 0,
        calls: Int64 = 0,
        updatedAt: Date? = nil,
        online: Bool = true,
        error: String? = nil
    ) {
        self.deviceId = deviceId
        self.name = name
        self.sourceKind = sourceKind
        self.deviceIcon = AgyUsageShard.sanitizeDeviceIcon(deviceIcon)
        self.tokens = tokens
        self.costUSD = costUSD
        self.calls = calls
        self.updatedAt = updatedAt
        self.online = online
        self.error = error
    }
}

public struct AgyModelBreakdown: Equatable, Hashable, Identifiable, Sendable {
    public var id: String { model }
    public var model: String
    public var displayName: String
    public var tokens: Int64
    public var input: Int64
    public var cacheRead: Int64
    public var output: Int64
    public var calls: Int64
    public var costUSD: Double
    public var cacheHitRate: Double?

    public init(
        model: String,
        displayName: String,
        tokens: Int64 = 0,
        input: Int64 = 0,
        cacheRead: Int64 = 0,
        output: Int64 = 0,
        calls: Int64 = 0,
        costUSD: Double = 0,
        cacheHitRate: Double? = nil
    ) {
        self.model = model
        self.displayName = displayName
        self.tokens = tokens
        self.input = input
        self.cacheRead = cacheRead
        self.output = output
        self.calls = calls
        self.costUSD = costUSD
        self.cacheHitRate = cacheHitRate
    }
}

public struct AgyUsageSummary: Equatable, Sendable {
    public var range: AgyUsageRange
    public var totalTokens: Int64
    public var inputTokens: Int64
    public var cacheReadTokens: Int64
    public var outputTokens: Int64
    public var calls: Int64
    public var cacheHitRate: Double?
    public var estimatedCostUSD: Double
    public var dailySeries: [AgyDailyPoint]
    public var terminals: [AgyTerminalBreakdown]
    public var models: [AgyModelBreakdown]
    /// Non-nil when drilling down into a single bar (`"21:00–22:00"` or `"Dec 10"`).
    public var activeBucketLabel: String?

    public init(
        range: AgyUsageRange = .today,
        totalTokens: Int64 = 0,
        inputTokens: Int64 = 0,
        cacheReadTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        calls: Int64 = 0,
        cacheHitRate: Double? = nil,
        estimatedCostUSD: Double = 0,
        dailySeries: [AgyDailyPoint] = [],
        terminals: [AgyTerminalBreakdown] = [],
        models: [AgyModelBreakdown] = [],
        activeBucketLabel: String? = nil
    ) {
        self.range = range
        self.totalTokens = totalTokens
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.outputTokens = outputTokens
        self.calls = calls
        self.cacheHitRate = cacheHitRate
        self.estimatedCostUSD = estimatedCostUSD
        self.dailySeries = dailySeries
        self.terminals = terminals
        self.models = models
        self.activeBucketLabel = activeBucketLabel
    }
}

// MARK: - Sync Config & Snapshot

public struct AgySyncConfig: Equatable, Codable, Sendable {
    public static let enabledKey = "agy_usage_enabled"
    public static let deviceNameKey = "agy_usage_device_name"
    public static let autoDiscoverSSHKey = "agy_usage_auto_ssh"
    public static let extraSSHHostsKey = "agy_usage_extra_ssh_hosts"
    public static let disabledSSHHostsKey = "agy_usage_disabled_ssh_hosts"
    public static let cloudSyncEnabledKey = "agy_usage_cloud_sync"

    static let legacyGCSBucketKey = "agy_usage_gcs_bucket"
    static let legacyGCSProjectKey = "agy_usage_gcs_project"

    public var enabled: Bool
    public var deviceName: String
    public var autoDiscoverSSH: Bool
    public var extraSSHHosts: [String]
    public var disabledSSHHosts: [String]
    public var cloudSyncEnabled: Bool

    public init(
        enabled: Bool = true,
        deviceName: String = "",
        autoDiscoverSSH: Bool = true,
        extraSSHHosts: [String] = [],
        disabledSSHHosts: [String] = [],
        cloudSyncEnabled: Bool = true
    ) {
        self.enabled = enabled
        self.deviceName = deviceName
        self.autoDiscoverSSH = autoDiscoverSSH
        self.extraSSHHosts = extraSSHHosts
        self.disabledSSHHosts = disabledSSHHosts
        self.cloudSyncEnabled = cloudSyncEnabled
    }

    public var effectiveDeviceName: String {
        let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return Self.defaultDeviceName()
    }

    public var effectiveDeviceId: String {
        AgyUsageShard.sanitizeDeviceId(effectiveDeviceName)
    }

    public static func defaultDeviceName() -> String {
        let raw = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let stripped = raw.hasSuffix(".local") ? String(raw.dropLast(6)) : raw
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Mac" : trimmed
    }

    public static func from(snapshot: [String: String]) -> AgySyncConfig {
        let enabled = (snapshot[enabledKey]?.lowercased() ?? "on") != "off"
        let deviceName = (snapshot[deviceNameKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let autoSSH = (snapshot[autoDiscoverSSHKey]?.lowercased() ?? "on") != "off"
        let extra = decodeHostList(snapshot[extraSSHHostsKey])
        let disabled = decodeHostList(snapshot[disabledSSHHostsKey])
        let cloudSync = (snapshot[cloudSyncEnabledKey]?.lowercased() ?? "on") != "off"
        return AgySyncConfig(
            enabled: enabled,
            deviceName: deviceName,
            autoDiscoverSSH: autoSSH,
            extraSSHHosts: extra,
            disabledSSHHosts: disabled,
            cloudSyncEnabled: cloudSync
        )
    }

    public static func load(from store: any QuotaStore) async -> AgySyncConfig {
        from(snapshot: await store.allSettingsSnapshot())
    }

    public func normalized() -> AgySyncConfig {
        var copy = self
        copy.deviceName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.extraSSHHosts = AgySSHScanner.dedupeValidHosts(extraSSHHosts)
        copy.disabledSSHHosts = AgySSHScanner.dedupeValidHosts(disabledSSHHosts)
        return copy
    }

    public func save(to store: any QuotaStore) async throws {
        let clean = normalized()
        try await store.set(Self.enabledKey, value: clean.enabled ? "on" : "off")
        try await store.set(Self.autoDiscoverSSHKey, value: clean.autoDiscoverSSH ? "on" : "off")
        try await store.set(Self.cloudSyncEnabledKey, value: clean.cloudSyncEnabled ? "on" : "off")
        try await Self.writeOptional(clean.deviceName, key: Self.deviceNameKey, to: store)
        if clean.extraSSHHosts.isEmpty {
            try await store.delete(Self.extraSSHHostsKey)
        } else {
            try await store.set(Self.extraSSHHostsKey, value: try JSONCoding.encodeString(clean.extraSSHHosts))
        }
        if clean.disabledSSHHosts.isEmpty {
            try await store.delete(Self.disabledSSHHostsKey)
        } else {
            try await store.set(Self.disabledSSHHostsKey, value: try JSONCoding.encodeString(clean.disabledSSHHosts))
        }
        // Clean up retired manual bucket/project keys.
        try? await store.delete(Self.legacyGCSBucketKey)
        try? await store.delete(Self.legacyGCSProjectKey)
    }

    private static func writeOptional(_ value: String, key: String, to store: any QuotaStore) async throws {
        if value.isEmpty { try await store.delete(key) }
        else { try await store.set(key, value: value) }
    }

    private static func decodeHostList(_ raw: String?) -> [String] {
        guard let raw, !raw.isEmpty else { return [] }
        if let arr = try? JSONCoding.decode([String].self, from: raw) {
            return AgySSHScanner.dedupeValidHosts(arr)
        }
        let parts = raw.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == " " }).map(String.init)
        return AgySSHScanner.dedupeValidHosts(parts)
    }
}

/// Persisted cloud sync state (`agy-sync-state.json`) used to avoid redundant Class A GCS List/Write ops across restarts.
public struct AgySyncState: Codable, Equatable, Sendable {
    public static let currentSchema = 1

    public var schema: Int
    public var lastUploadedHashes: [String: String]
    public var lastUploadedAt: [String: Date]
    public var lastUploadedBucket: String
    public var lastUploadedProject: String
    public var lastLocalCanonKey: String
    public var lastListedAt: Date?
    public var knownRemoteKeys: [String]
    public var remoteETags: [String: String]

    enum CodingKeys: String, CodingKey {
        case schema
        case lastUploadedHashes = "last_uploaded_hashes"
        case lastUploadedAt = "last_uploaded_at"
        case lastUploadedBucket = "last_uploaded_bucket"
        case lastUploadedProject = "last_uploaded_project"
        case lastLocalCanonKey = "last_local_canon_key"
        case lastListedAt = "last_listed_at"
        case knownRemoteKeys = "known_remote_keys"
        case remoteETags = "remote_etags"
    }

    public init(
        schema: Int = AgySyncState.currentSchema,
        lastUploadedHashes: [String: String] = [:],
        lastUploadedAt: [String: Date] = [:],
        lastUploadedBucket: String = "",
        lastUploadedProject: String = "",
        lastLocalCanonKey: String = "",
        lastListedAt: Date? = nil,
        knownRemoteKeys: [String] = [],
        remoteETags: [String: String] = [:]
    ) {
        self.schema = schema
        self.lastUploadedHashes = lastUploadedHashes
        self.lastUploadedAt = lastUploadedAt
        self.lastUploadedBucket = lastUploadedBucket
        self.lastUploadedProject = lastUploadedProject
        self.lastLocalCanonKey = lastLocalCanonKey
        self.lastListedAt = lastListedAt
        self.knownRemoteKeys = knownRemoteKeys
        self.remoteETags = remoteETags
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.schema) {
            guard let decodedSchema = try? c.decode(Int.self, forKey: .schema),
                  (1...Self.currentSchema).contains(decodedSchema) else {
                self = AgySyncState()
                return
            }
        }
        schema = Self.currentSchema
        let bucket = ((try? c.decodeIfPresent(String.self, forKey: .lastUploadedBucket)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let project = ((try? c.decodeIfPresent(String.self, forKey: .lastUploadedProject)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if bucket.isEmpty || !AgyGCSSync.isValidBucketName(bucket) {
            lastUploadedBucket = ""
            lastUploadedProject = ""
            lastLocalCanonKey = ""
            lastUploadedHashes = [:]
            lastUploadedAt = [:]
            lastListedAt = nil
            knownRemoteKeys = []
            remoteETags = [:]
        } else {
            lastUploadedBucket = bucket
            lastUploadedProject = project
            let rawLocal = ((try? c.decodeIfPresent(String.self, forKey: .lastLocalCanonKey)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            lastLocalCanonKey = rawLocal.isEmpty ? "" : AgyUsageShard.canonicalHostKey(for: rawLocal)
            lastUploadedHashes = (try? c.decodeIfPresent([String: String].self, forKey: .lastUploadedHashes)) ?? [:]
            lastUploadedAt = (try? c.decodeIfPresent([String: Date].self, forKey: .lastUploadedAt)) ?? [:]
            lastListedAt = try? c.decodeIfPresent(Date.self, forKey: .lastListedAt)
            let rawKeys = (try? c.decodeIfPresent([String].self, forKey: .knownRemoteKeys)) ?? []
            knownRemoteKeys = Array(
                Set(rawKeys.map { AgyUsageShard.canonicalHostKey(for: $0) }.filter { !$0.isEmpty })
            ).sorted()
            let rawETags = (try? c.decodeIfPresent([String: String].self, forKey: .remoteETags)) ?? [:]
            var cleanETags: [String: String] = [:]
            for (k, v) in rawETags {
                let canon = AgyUsageShard.canonicalHostKey(for: k)
                let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !canon.isEmpty, !trimmed.isEmpty {
                    cleanETags[canon] = trimmed
                }
            }
            remoteETags = cleanETags
        }
    }

    public mutating func resetForBucketSwitch(bucket: String = "", project: String = "") {
        lastUploadedHashes.removeAll()
        lastUploadedAt.removeAll()
        lastUploadedBucket = bucket
        lastUploadedProject = project
        lastLocalCanonKey = ""
        lastListedAt = nil
        knownRemoteKeys.removeAll()
        remoteETags.removeAll()
    }
}

public struct AgySyncStatus: Equatable, Sendable {
    public var lastSyncedAt: Date?
    public var discoveredSSHHosts: [String]
    public var explicitSSHHosts: Set<String>
    public var sshErrors: [String: String]
    public var cloudSyncStatus: String
    public var cloudSyncBucket: String
    public var cloudSyncRelay: String
    public var cloudSyncError: String?
    public var isRefreshing: Bool
    public var isCleaningUpCloud: Bool
    public var needsCloudSignIn: Bool

    public init(
        lastSyncedAt: Date? = nil,
        discoveredSSHHosts: [String] = [],
        explicitSSHHosts: Set<String> = [],
        sshErrors: [String: String] = [:],
        cloudSyncStatus: String = "",
        cloudSyncBucket: String = "",
        cloudSyncRelay: String = "",
        cloudSyncError: String? = nil,
        isRefreshing: Bool = false,
        isCleaningUpCloud: Bool = false,
        needsCloudSignIn: Bool = false
    ) {
        self.lastSyncedAt = lastSyncedAt
        self.discoveredSSHHosts = discoveredSSHHosts
        self.explicitSSHHosts = explicitSSHHosts
        self.sshErrors = sshErrors
        self.cloudSyncStatus = cloudSyncStatus
        self.cloudSyncBucket = cloudSyncBucket
        self.cloudSyncRelay = cloudSyncRelay
        self.cloudSyncError = cloudSyncError
        self.isRefreshing = isRefreshing
        self.isCleaningUpCloud = isCleaningUpCloud
        self.needsCloudSignIn = needsCloudSignIn
    }
}

public struct AgyUsageSnapshot: Equatable, Sendable {
    public var shards: [AgyUsageShard]
    public var status: AgySyncStatus

    public init(shards: [AgyUsageShard] = [], status: AgySyncStatus = AgySyncStatus()) {
        self.shards = shards
        self.status = status
    }

    /// Aggregates shards into a summary for the selected time range using the supplied calendar & clock.
    /// When `selectedBucketKey` matches a bar (`"00"`..`"23"` for `.today`, or `"YYYY-MM-DD"` for `.week`/`.month`),
    /// hero metrics, terminals, and models drill down to that single bucket while `dailySeries` keeps the full chart.
    public func summary(
        for range: AgyUsageRange,
        now: Date = Date(),
        calendar: Calendar = .current,
        selectedBucketKey: String? = nil
    ) -> AgyUsageSummary {
        let todayKey = Self.dayString(from: now, calendar: calendar)
        let currentHour = calendar.component(.hour, from: now)
        let hourKeys = (0..<24).map { String(format: "%02d", $0) }
        let hourKeySet = Set(hourKeys)

        let chartDayList = range == .today ? [] : Self.recentDayStrings(count: range.chartDays, now: now, calendar: calendar)
        let chartDaySet = Set(chartDayList)

        let selectedHourKey: String? = (range == .today && selectedBucketKey.map { hourKeySet.contains($0) } == true)
            ? selectedBucketKey
            : nil
        let selectedDayKey: String? = (range != .today && selectedBucketKey.map { chartDaySet.contains($0) } == true)
            ? selectedBucketKey
            : nil

        let activeDays: Set<String>
        if let selectedDayKey {
            activeDays = [selectedDayKey]
        } else if range == .today {
            activeDays = selectedHourKey == nil ? [todayKey] : []
        } else {
            activeDays = Set(Self.recentDayStrings(count: range.summaryDays, now: now, calendar: calendar))
        }

        let activeBucketLabel: String?
        if let selectedHourKey, let h = Int(selectedHourKey) {
            activeBucketLabel = Self.hourDetailLabel(hour: h)
        } else if let selectedDayKey {
            activeBucketLabel = Self.shortDayLabel(from: selectedDayKey)
        } else {
            activeBucketLabel = nil
        }

        var totalCounts = AgyTokenCounts()
        var totalCost = 0.0
        var bucketTotals: [String: (tokens: Int64, cost: Double)] = [:]
        var modelAccum: [String: (display: String, counts: AgyTokenCounts, cost: Double)] = [:]
        var terminals: [AgyTerminalBreakdown] = []
        var seenTerminalIds = Set<String>()
        var sshHostsCovered = Set<String>()

        func accumulateSummary(rawModel: String, counts: AgyTokenCounts, cost: Double, termCounts: inout AgyTokenCounts, termCost: inout Double) {
            totalCounts.add(counts)
            totalCost += cost
            termCounts.add(counts)
            termCost += cost

            let normKey = AgyPricing.normalizedModelKey(for: rawModel)
            let display = AgyPricing.displayName(for: rawModel)
            var entry = modelAccum[normKey] ?? (display: display, counts: AgyTokenCounts(), cost: 0)
            entry.counts.add(counts)
            entry.cost += cost
            modelAccum[normKey] = entry
        }

        for shard in shards {
            if shard.sourceKind != .local && !shard.hasAnyUsage { continue }
            guard seenTerminalIds.insert(shard.deviceId).inserted else { continue }
            var termCounts = AgyTokenCounts()
            var termCost = 0.0

            if range == .today {
                // Always aggregate today's 24 local hourly bars from UTC hours across terminals.
                for (utcHourKey, models) in shard.hours {
                    guard let utcDate = Self.parseUTCHourString(utcHourKey) else { continue }
                    let localDay = Self.dayString(from: utcDate, calendar: calendar)
                    guard localDay == todayKey else { continue }
                    let localHour = calendar.component(.hour, from: utcDate)
                    let hKey = String(format: "%02d", localHour)

                    var hourTokens: Int64 = 0
                    var hourCost = 0.0
                    let drillThisHour = (selectedHourKey == hKey)
                    for (rawModel, counts) in models where !counts.isEmpty {
                        let cost = AgyPricing.costUSD(model: rawModel, counts: counts)
                        hourTokens += counts.total
                        hourCost += cost
                        if drillThisHour {
                            accumulateSummary(rawModel: rawModel, counts: counts, cost: cost, termCounts: &termCounts, termCost: &termCost)
                        }
                    }
                    let prev = bucketTotals[hKey] ?? (0, 0)
                    bucketTotals[hKey] = (prev.tokens + hourTokens, prev.cost + hourCost)
                }

                // When no specific hour is selected, aggregate hero/terminals/models from days[todayKey]
                // so legacy shards without `hours` still contribute accurately to Today's total.
                if selectedHourKey == nil, let todayModels = shard.days[todayKey] {
                    for (rawModel, counts) in todayModels where !counts.isEmpty {
                        let cost = AgyPricing.costUSD(model: rawModel, counts: counts)
                        accumulateSummary(rawModel: rawModel, counts: counts, cost: cost, termCounts: &termCounts, termCost: &termCost)
                    }
                }
            } else {
                for (day, models) in shard.days {
                    let inSummary = activeDays.contains(day)
                    let inChart = chartDaySet.contains(day)
                    guard inSummary || inChart else { continue }

                    var dayTokens: Int64 = 0
                    var dayCost = 0.0
                    for (rawModel, counts) in models where !counts.isEmpty {
                        let cost = AgyPricing.costUSD(model: rawModel, counts: counts)
                        dayTokens += counts.total
                        dayCost += cost
                        if inSummary {
                            accumulateSummary(rawModel: rawModel, counts: counts, cost: cost, termCounts: &termCounts, termCost: &termCost)
                        }
                    }

                    if inChart {
                        let prev = bucketTotals[day] ?? (0, 0)
                        bucketTotals[day] = (prev.tokens + dayTokens, prev.cost + dayCost)
                    }
                }
            }

            var err: String?
            var online = true
            switch shard.sourceKind {
            case .local:
                online = true
            case .ssh:
                sshHostsCovered.insert(shard.deviceName)
                sshHostsCovered.insert(shard.deviceId)
                sshHostsCovered.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceId))
                sshHostsCovered.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceName))
                err = status.sshErrors[shard.deviceName] ?? status.sshErrors[shard.deviceId]
                online = (err == nil)
            case .cloud:
                sshHostsCovered.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceId))
                online = true
            }

            terminals.append(AgyTerminalBreakdown(
                deviceId: shard.deviceId,
                name: shard.deviceName,
                sourceKind: shard.sourceKind,
                deviceIcon: shard.deviceIcon,
                tokens: termCounts.total,
                costUSD: termCost,
                calls: termCounts.calls,
                updatedAt: shard.updatedAt,
                online: online,
                error: err
            ))
        }

        let discoveredSet = Set(status.discoveredSSHHosts)
        for (host, errMsg) in status.sshErrors {
            let sshId = AgyUsageShard.sanitizeDeviceId("ssh-\(host)")
            let canon = AgyUsageShard.canonicalHostKey(for: host)
            if sshHostsCovered.contains(host) || sshHostsCovered.contains(sshId) || sshHostsCovered.contains(canon) { continue }
            // Suppress Overview noise for auto-discovered IDE SSH hosts that have never recorded any usage.
            if discoveredSet.contains(host) && !status.explicitSSHHosts.contains(host) { continue }
            guard seenTerminalIds.insert(sshId).inserted else { continue }
            terminals.append(AgyTerminalBreakdown(
                deviceId: sshId,
                name: host,
                sourceKind: .ssh,
                tokens: 0,
                costUSD: 0,
                calls: 0,
                updatedAt: nil,
                online: false,
                error: errMsg
            ))
        }

        terminals.sort { a, b in
            if (a.sourceKind == .local) != (b.sourceKind == .local) { return a.sourceKind == .local }
            if a.tokens != b.tokens { return a.tokens > b.tokens }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        let dailySeries: [AgyDailyPoint]
        if range == .today {
            dailySeries = (0..<24).map { h in
                let hKey = String(format: "%02d", h)
                let agg = bucketTotals[hKey] ?? (0, 0)
                return AgyDailyPoint(
                    date: hKey,
                    tokens: agg.tokens,
                    costUSD: agg.cost,
                    isToday: h == currentHour,
                    label: hKey,
                    detailLabel: Self.hourDetailLabel(hour: h)
                )
            }
        } else {
            dailySeries = chartDayList.map { day in
                let agg = bucketTotals[day] ?? (0, 0)
                let short = Self.shortDayLabel(from: day)
                return AgyDailyPoint(
                    date: day,
                    tokens: agg.tokens,
                    costUSD: agg.cost,
                    isToday: day == todayKey,
                    label: day == todayKey ? "Today" : short,
                    detailLabel: short
                )
            }
        }

        let models = modelAccum.map { key, entry in
            AgyModelBreakdown(
                model: key,
                displayName: entry.display,
                tokens: entry.counts.total,
                input: entry.counts.input,
                cacheRead: entry.counts.cacheRead,
                output: entry.counts.output,
                calls: entry.counts.calls,
                costUSD: entry.cost,
                cacheHitRate: entry.counts.cacheHitRate
            )
        }.sorted { a, b in
            if a.tokens != b.tokens { return a.tokens > b.tokens }
            if a.costUSD != b.costUSD { return a.costUSD > b.costUSD }
            return a.displayName < b.displayName
        }

        return AgyUsageSummary(
            range: range,
            totalTokens: totalCounts.total,
            inputTokens: totalCounts.input,
            cacheReadTokens: totalCounts.cacheRead,
            outputTokens: totalCounts.output,
            calls: totalCounts.calls,
            cacheHitRate: totalCounts.cacheHitRate,
            estimatedCostUSD: totalCost,
            dailySeries: dailySeries,
            terminals: terminals,
            models: models,
            activeBucketLabel: activeBucketLabel
        )
    }

    private static let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    private static let shortMonthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    public static func utcHourString(from date: Date) -> String {
        let c = utcCalendar.dateComponents([.year, .month, .day, .hour], from: date)
        return String(format: "%04d-%02d-%02dT%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1, c.hour ?? 0)
    }

    public static func parseUTCHourString(_ raw: String) -> Date? {
        guard raw.count == 13 else { return nil }
        let bytes = Array(raw.utf8)
        guard bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x54 else { return nil }
        guard let year = Int(String(decoding: bytes[0..<4], as: UTF8.self)),
              let month = Int(String(decoding: bytes[5..<7], as: UTF8.self)),
              let day = Int(String(decoding: bytes[8..<10], as: UTF8.self)),
              let hour = Int(String(decoding: bytes[11..<13], as: UTF8.self)),
              (1...12).contains(month),
              (1...31).contains(day),
              (0...23).contains(hour) else { return nil }
        var comps = DateComponents()
        comps.calendar = utcCalendar
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = 0
        comps.second = 0
        return utcCalendar.date(from: comps)
    }

    /// Retains only the most recent `keepHours` (default 48) UTC hour buckets relative to `now`.
    public static func pruneRecentHours(
        _ hours: [String: [String: AgyTokenCounts]],
        now: Date = Date(),
        keepHours: Int = 48
    ) -> [String: [String: AgyTokenCounts]] {
        let cutoff = now.addingTimeInterval(-TimeInterval(max(1, keepHours)) * 3600)
        let upper = now.addingTimeInterval(3600)
        var out: [String: [String: AgyTokenCounts]] = [:]
        for (k, v) in hours where !v.isEmpty {
            guard let dt = parseUTCHourString(k), dt >= cutoff, dt <= upper else { continue }
            out[k] = v
        }
        return out
    }

    public static func hourDetailLabel(hour: Int) -> String {
        let h = max(0, min(23, hour))
        return String(format: "%02d:00–%02d:00", h, h + 1)
    }

    public static func shortDayLabel(from dayKey: String) -> String {
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3,
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              (1...12).contains(month) else { return dayKey }
        return "\(shortMonthNames[month - 1]) \(day)"
    }

    public static func dayString(from date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    public static func recentDayStrings(count: Int, now: Date, calendar: Calendar = .current) -> [String] {
        guard count > 0 else { return [] }
        let startOfToday = calendar.startOfDay(for: now)
        var out: [String] = []
        out.reserveCapacity(count)
        for offset in stride(from: -(count - 1), through: 0, by: 1) {
            if let d = calendar.date(byAdding: .day, value: offset, to: startOfToday) {
                out.append(dayString(from: d, calendar: calendar))
            }
        }
        return out
    }
}

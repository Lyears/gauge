import Foundation

// MARK: - Scheduling & Persistence Actor

public actor AgyUsageTracker {
    public static let defaultBaseInterval: TimeInterval = 300
    public static let localIntervalRatio: Double = 0.2
    public static let remoteIntervalRatio: Double = 2.0

    /// Scales local scan (1/5x, floor 60s) and remote SSH/GCS sync (2x, floor 5m) proportionally
    /// to Gauge's configured Antigravity refresh interval (`refresh_antigravity_minutes`).
    public static func scaledIntervals(antigravityBase: TimeInterval) -> (local: TimeInterval, remote: TimeInterval) {
        let base = max(defaultBaseInterval, antigravityBase)
        return (
            local: max(60, (base * localIntervalRatio).rounded()),
            remote: max(300, (base * remoteIntervalRatio).rounded())
        )
    }

    public let store: any QuotaStore
    public let deps: ProviderDeps
    public let cacheDir: URL
    public let localScanner: AgyLocalScanner
    public let gcsSync: AgyGCSSync

    private let shardsFile: URL
    private let localIntervalOverride: TimeInterval?
    private let remoteIntervalOverride: TimeInterval?
    private let sshDiscover: @Sendable () -> [String]
    private let sshCollect: @Sendable (String) async throws -> AgyUsageShard

    private var cachedShards: [String: AgyUsageShard] = [:]
    private var lastUploadedHashes: [String: String] = [:]
    private var lastUploadedBucket = ""
    private var preferredRelayHost: String?
    private var resolvedOAuthTarget: (project: String, bucket: String)?
    private var snapshot = AgyUsageSnapshot()
    private var lastLocalScanAt: Date?
    private var lastRemoteSyncAt: Date?
    private var inFlightTask: Task<AgyUsageSnapshot, Never>?
    private var cleanupTask: Task<AgyCloudCleanupResult, Never>?
    private var pendingForceLocal = false
    private var pendingForceRemote = false
    private var started = false
    private var loopTask: Task<Void, Never>?
    private var onChange: (@Sendable (AgyUsageSnapshot) -> Void)?

    public init(
        store: any QuotaStore,
        deps: ProviderDeps,
        cacheDir: URL,
        brainDir: URL? = nil,
        gcsSync: AgyGCSSync? = nil,
        localInterval: TimeInterval? = nil,
        remoteInterval: TimeInterval? = nil,
        sshDiscover: (@Sendable () -> [String])? = nil,
        sshCollect: (@Sendable (String) async throws -> AgyUsageShard)? = nil,
        onChange: (@Sendable (AgyUsageSnapshot) -> Void)? = nil
    ) {
        self.store = store
        self.deps = deps
        self.cacheDir = cacheDir
        self.localScanner = AgyLocalScanner(
            brainDir: brainDir,
            cacheFile: cacheDir.appendingPathComponent("agy-usage-cache.json")
        )
        self.gcsSync = gcsSync ?? AgyGCSSync(deps: deps)
        self.shardsFile = cacheDir.appendingPathComponent("agy-usage-shards.json")
        self.localIntervalOverride = localInterval
        self.remoteIntervalOverride = remoteInterval
        self.sshDiscover = sshDiscover ?? { AgySSHScanner.discoverHosts() }
        self.sshCollect = sshCollect ?? { host in try await AgySSHScanner.collect(host: host) }
        self.onChange = onChange
    }

    public func effectiveIntervals() async -> (local: TimeInterval, remote: TimeInterval) {
        let base = await deps.intervalOverride(for: "antigravity", default: Self.defaultBaseInterval)
        let scaled = Self.scaledIntervals(antigravityBase: base)
        return (
            local: localIntervalOverride ?? scaled.local,
            remote: remoteIntervalOverride ?? scaled.remote
        )
    }

    public func setOnChange(_ handler: (@Sendable (AgyUsageSnapshot) -> Void)?) {
        self.onChange = handler
    }

    public func currentSnapshot() -> AgyUsageSnapshot { snapshot }

    public func start() async {
        guard !started else { return }
        started = true
        loadCachedShards()
        emit()

        loopTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.refresh(includeRemote: true, force: true)
            while !Task.isCancelled {
                let sleepSec = await self.effectiveIntervals().local
                try? await Task.sleep(for: .seconds(sleepSec))
                if Task.isCancelled { break }
                _ = await self.refreshIfStale()
            }
        }
    }

    public func stop() {
        started = false
        loopTask?.cancel()
        loopTask = nil
        inFlightTask?.cancel()
        inFlightTask = nil
        cleanupTask?.cancel()
        cleanupTask = nil
        pendingForceLocal = false
        pendingForceRemote = false
    }

    @discardableResult
    public func refreshIfStale() async -> AgyUsageSnapshot {
        while let cleaning = cleanupTask {
            _ = await cleaning.value
        }
        let now = Date()
        let intervals = await effectiveIntervals()
        let needLocal = lastLocalScanAt.map { now.timeIntervalSince($0) >= intervals.local } ?? true
        let needRemote = lastRemoteSyncAt.map { now.timeIntervalSince($0) >= intervals.remote } ?? true
        guard needLocal || needRemote else { return snapshot }
        return await refresh(includeRemote: needRemote, force: false)
    }

    @discardableResult
    public func refresh(includeRemote: Bool = true, force: Bool = true) async -> AgyUsageSnapshot {
        // Strictly serialize against any in-progress cloud cleanup before reading config or mutating shards.
        while let cleaning = cleanupTask {
            _ = await cleaning.value
        }
        if let existing = inFlightTask {
            if force {
                pendingForceLocal = true
                if includeRemote { pendingForceRemote = true }
            }
            return await existing.value
        }

        let task = Task<AgyUsageSnapshot, Never> { [weak self] in
            guard let self else { return AgyUsageSnapshot() }
            return await self.runRefreshLoop(initialIncludeRemote: includeRemote, initialForce: force)
        }
        inFlightTask = task
        return await task.value
    }

    /// Disables cloud sync, deletes remote shards for this Mac + managed SSH hosts (and the bucket if now empty),
    /// and clears all local `.cloud` cached shards and retired settings keys.
    /// Mutually exclusive with `refresh()`.
    public func disableCloudSyncAndCleanup() async -> AgyCloudCleanupResult {
        if let existingCleanup = cleanupTask {
            return await existingCleanup.value
        }

        let task = Task<AgyCloudCleanupResult, Never> { [weak self] in
            guard let self else {
                return AgyCloudCleanupResult(remoteReached: false, message: "Cloud sync off")
            }
            return await self.performCloudCleanup()
        }
        cleanupTask = task
        return await task.value
    }

    private func performCloudCleanup() async -> AgyCloudCleanupResult {
        defer { cleanupTask = nil }
        while let running = inFlightTask {
            pendingForceLocal = false
            pendingForceRemote = false
            _ = await running.value
        }

        let config = await AgySyncConfig.load(from: store)
        let discovered = config.autoDiscoverSSH ? sshDiscover() : []
        let relayHosts = candidateRelayHosts(config: config, discovered: discovered)

        var managedKeys = Set<String>()
        managedKeys.insert(AgyUsageShard.canonicalHostKey(for: config.effectiveDeviceId))
        for (_, shard) in cachedShards where shard.sourceKind == .local || shard.sourceKind == .ssh {
            managedKeys.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceId))
        }
        for host in discovered + config.extraSSHHosts where AgySSHScanner.isValidSSHHost(host) {
            managedKeys.insert(AgyUsageShard.canonicalHostKey(for: host))
        }

        snapshot.status.isCleaningUpCloud = true
        snapshot.status.cloudSyncError = nil
        emit()

        let result = await gcsSync.cleanup(
            canonicalKeys: managedKeys,
            relayHosts: relayHosts,
            preferredTarget: resolvedOAuthTarget
        )

        cachedShards = cachedShards.filter { $0.value.sourceKind != .cloud }
        lastUploadedHashes.removeAll()
        lastUploadedBucket = ""
        preferredRelayHost = nil
        resolvedOAuthTarget = nil
        try? await store.delete(AgySyncConfig.legacyGCSBucketKey)
        try? await store.delete(AgySyncConfig.legacyGCSProjectKey)

        snapshot.shards = orderedShards()
        snapshot.status.isCleaningUpCloud = false
        snapshot.status.needsCloudSignIn = false
        snapshot.status.cloudSyncStatus = "Off"
        snapshot.status.cloudSyncBucket = ""
        snapshot.status.cloudSyncRelay = ""
        snapshot.status.cloudSyncError = nil
        persistCachedShards()
        emit()
        return result
    }

    private func candidateRelayHosts(
        config: AgySyncConfig,
        discovered: [String]? = nil,
        deprioritized: Set<String> = []
    ) -> [String] {
        let autoHosts = discovered ?? (config.autoDiscoverSSH ? sshDiscover() : [])
        let disabledSet = Set(config.disabledSSHHosts)
        let disabledKeys = Set(config.disabledSSHHosts.map { AgyUsageShard.canonicalHostKey(for: $0) })

        var healthy: [String] = []
        var degraded: [String] = []
        var seen = Set<String>()
        for h in autoHosts + config.extraSSHHosts {
            let trimmed = h.trimmingCharacters(in: .whitespacesAndNewlines)
            let canon = AgyUsageShard.canonicalHostKey(for: trimmed)
            guard AgySSHScanner.isValidSSHHost(trimmed),
                  !disabledSet.contains(trimmed),
                  !disabledKeys.contains(canon),
                  seen.insert(trimmed).inserted else { continue }
            if deprioritized.contains(trimmed) {
                degraded.append(trimmed)
            } else {
                healthy.append(trimmed)
            }
        }

        if let pref = preferredRelayHost, let idx = healthy.firstIndex(of: pref), idx > 0 {
            healthy.remove(at: idx)
            healthy.insert(pref, at: 0)
        }
        return healthy + degraded
    }

    private func runRefreshLoop(initialIncludeRemote: Bool, initialForce: Bool) async -> AgyUsageSnapshot {
        defer { inFlightTask = nil }
        var nextIncludeRemote = initialIncludeRemote
        var nextForce = initialForce

        while true {
            _ = await performSingleRefresh(includeRemote: nextIncludeRemote, force: nextForce)
            if Task.isCancelled { break }
            if pendingForceLocal || pendingForceRemote {
                nextIncludeRemote = pendingForceRemote
                nextForce = true
                pendingForceLocal = false
                pendingForceRemote = false
                continue
            }
            break
        }
        return snapshot
    }

    private func performSingleRefresh(includeRemote: Bool, force: Bool) async -> AgyUsageSnapshot {
        let config = await AgySyncConfig.load(from: store)
        guard config.enabled else {
            snapshot.status.isRefreshing = false
            emit()
            return snapshot
        }

        let now = Date()
        let intervals = await effectiveIntervals()
        let runLocal = force || (lastLocalScanAt.map { now.timeIntervalSince($0) >= intervals.local } ?? true)
        let runRemote = includeRemote && (force || (lastRemoteSyncAt.map { now.timeIntervalSince($0) >= intervals.remote } ?? true))
        guard runLocal || runRemote else { return snapshot }

        snapshot.status.isRefreshing = true
        emit()
        defer {
            snapshot.status.isRefreshing = false
            emit()
        }

        var activeShardsForUpload: [AgyUsageShard] = []
        let localId = config.effectiveDeviceId
        let localName = config.effectiveDeviceName
        let localCanonKey = AgyUsageShard.canonicalHostKey(for: localId)

        // 1. Local incremental transcript scan
        if runLocal {
            let report = await localScanner.scan(deviceId: localId, deviceName: localName, now: Date())
            cachedShards = cachedShards.filter { key, shard in
                if shard.sourceKind == .local { return key == report.shard.deviceId }
                if shard.sourceKind == .cloud { return AgyUsageShard.canonicalHostKey(for: key) != localCanonKey }
                return true
            }
            cachedShards[report.shard.deviceId] = report.shard
            if report.shard.hasAnyUsage {
                activeShardsForUpload.append(report.shard)
            }
            lastLocalScanAt = Date()
        } else if let existingLocal = cachedShards[localId], existingLocal.hasAnyUsage {
            activeShardsForUpload.append(existingLocal)
        }

        // 2. Remote SSH + zero-config Cloud Sync (GCS)
        if runRemote {
            let discovered = config.autoDiscoverSSH ? sshDiscover() : []
            snapshot.status.discoveredSSHHosts = discovered
            snapshot.status.explicitSSHHosts = Set(config.extraSSHHosts)

            let disabledSet = Set(config.disabledSSHHosts)
            let disabledKeys = Set(config.disabledSSHHosts.map { AgyUsageShard.canonicalHostKey(for: $0) })

            var targetHosts: [String] = []
            var targetHostByKey: [String: String] = [:]
            var targetSSHIds = Set<String>()
            var seenHosts = Set<String>()
            for h in discovered + config.extraSSHHosts {
                let canon = AgyUsageShard.canonicalHostKey(for: h)
                guard AgySSHScanner.isValidSSHHost(h),
                      !disabledSet.contains(h),
                      !disabledKeys.contains(canon),
                      seenHosts.insert(h).inserted else { continue }
                targetHosts.append(h)
                targetHostByKey[canon] = h
                targetSSHIds.insert(AgyUsageShard.sanitizeDeviceId("ssh-\(h)"))
            }

            // Prune removed/disabled/empty remote shards; retain offline cache only for active targets with history.
            cachedShards = cachedShards.filter { key, shard in
                let canon = AgyUsageShard.canonicalHostKey(for: key)
                if shard.sourceKind != .local && !shard.hasAnyUsage {
                    return false
                }
                if shard.sourceKind == .ssh {
                    return targetSSHIds.contains(shard.deviceId)
                }
                if shard.sourceKind == .cloud && disabledKeys.contains(canon) {
                    return false
                }
                return true
            }

            var sshErrors: [String: String] = [:]
            var emptySSHKeys = Set<String>()
            if !targetHosts.isEmpty {
                let collectFn = sshCollect
                let results = await withTaskGroup(of: (String, Result<AgyUsageShard, Error>).self) { group in
                    for host in targetHosts {
                        group.addTask {
                            do { return (host, .success(try await collectFn(host))) }
                            catch { return (host, .failure(error)) }
                        }
                    }
                    var out: [(String, Result<AgyUsageShard, Error>)] = []
                    for await pair in group { out.append(pair) }
                    return out
                }

                for (host, res) in results {
                    switch res {
                    case .success(let shard):
                        let hostCanon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                        cachedShards = cachedShards.filter { k, v in
                            !(v.sourceKind == .cloud && AgyUsageShard.canonicalHostKey(for: k) == hostCanon)
                        }
                        if shard.hasAnyUsage {
                            cachedShards[shard.deviceId] = shard
                            activeShardsForUpload.append(shard)
                        } else {
                            cachedShards.removeValue(forKey: shard.deviceId)
                            emptySSHKeys.insert(hostCanon)
                        }
                    case .failure(let err):
                        sshErrors[host] = err.localizedDescription
                    }
                }
            }
            snapshot.status.sshErrors = sshErrors

            if config.cloudSyncEnabled {
                do {
                    // Change-gated upload on periodic ticks: skip Class A POSTs when a shard's days map hasn't changed.
                    var shardsToUpload: [AgyUsageShard] = []
                    var pendingHashes: [(String, String)] = []
                    var allHashes: [(String, String)] = []
                    for shard in activeShardsForUpload {
                        let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                        let digest = Self.shardDigest(shard)
                        allHashes.append((canon, digest))
                        if force || lastUploadedBucket.isEmpty || lastUploadedHashes[canon] != digest {
                            shardsToUpload.append(shard)
                            pendingHashes.append((canon, digest))
                        }
                    }
                    var freshIds = Set(activeShardsForUpload.map(\.deviceId))
                    freshIds.insert(localId)
                    var freshKeys = Set(activeShardsForUpload.map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) })
                    freshKeys.insert(localCanonKey)
                    freshKeys.formUnion(emptySSHKeys)
                    let relayHosts = candidateRelayHosts(
                        config: config,
                        discovered: discovered,
                        deprioritized: Set(sshErrors.keys)
                    )

                    var outcome = try await gcsSync.sync(
                        localShards: shardsToUpload,
                        skipCanonicalKeys: freshKeys,
                        relayHosts: relayHosts,
                        preferredTarget: resolvedOAuthTarget
                    )

                    // If the resolved target bucket changed (e.g. switched gcloud project/relay), backfill any skipped shards.
                    if case .synced(_, let bucket, let project, _, _) = outcome,
                       !bucket.isEmpty,
                       !lastUploadedBucket.isEmpty,
                       lastUploadedBucket != bucket,
                       shardsToUpload.count < activeShardsForUpload.count {
                        let uploadedKeys = Set(shardsToUpload.map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) })
                        let missing = activeShardsForUpload.filter { !uploadedKeys.contains(AgyUsageShard.canonicalHostKey(for: $0.deviceId)) }
                        if !missing.isEmpty {
                            outcome = try await gcsSync.sync(
                                localShards: missing,
                                skipCanonicalKeys: freshKeys,
                                relayHosts: relayHosts,
                                preferredTarget: project.isEmpty ? resolvedOAuthTarget : (project, bucket)
                            )
                        }
                        lastUploadedHashes.removeAll()
                        pendingHashes = allHashes
                    }

                    switch outcome {
                    case .synced(let remoteShards, let bucket, let project, let relay, _):
                        let isNonSSHRelay = relay == "local gcloud" || relay == "Google sign-in" || relay == "GCP ADC"
                        preferredRelayHost = isNonSSHRelay ? nil : relay
                        if !project.isEmpty && !bucket.isEmpty {
                            resolvedOAuthTarget = (project, bucket)
                        }
                        if !bucket.isEmpty && lastUploadedBucket != bucket {
                            lastUploadedHashes.removeAll()
                            lastUploadedBucket = bucket
                        }
                        for (k, d) in pendingHashes { lastUploadedHashes[k] = d }

                        var mergedCloudCount = 0
                        for shard in remoteShards {
                            guard shard.hasAnyUsage else { continue }
                            let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                            if freshIds.contains(shard.deviceId) || freshKeys.contains(canon) || emptySSHKeys.contains(canon) { continue }
                            if disabledKeys.contains(canon) { continue }
                            if let sshHost = targetHostByKey[canon] {
                                let sshId = AgyUsageShard.sanitizeDeviceId("ssh-\(sshHost)")
                                if let existing = cachedShards[sshId], existing.updatedAt > shard.updatedAt {
                                    continue
                                }
                                cachedShards.removeValue(forKey: shard.deviceId)
                                var adopted = shard
                                adopted.deviceId = sshId
                                adopted.deviceName = sshHost
                                adopted.sourceKind = .ssh
                                cachedShards[sshId] = adopted
                                continue
                            }
                            if let existingPair = cachedShards.first(where: { AgyUsageShard.canonicalHostKey(for: $0.key) == canon }) {
                                if existingPair.value.updatedAt > shard.updatedAt { continue }
                                if existingPair.key != shard.deviceId {
                                    cachedShards.removeValue(forKey: existingPair.key)
                                }
                            }
                            cachedShards[shard.deviceId] = shard
                            mergedCloudCount += 1
                        }
                        let totalTerminals = activeShardsForUpload.count + mergedCloudCount
                        snapshot.status.needsCloudSignIn = false
                        snapshot.status.cloudSyncBucket = bucket
                        snapshot.status.cloudSyncRelay = relay
                        snapshot.status.cloudSyncStatus = "Synced via \(relay) (\(totalTerminals) terminal\(totalTerminals == 1 ? "" : "s")\(mergedCloudCount > 0 ? ", \(mergedCloudCount) cloud" : ""))"
                        snapshot.status.cloudSyncError = nil

                    case .unavailable(let reason):
                        preferredRelayHost = nil
                        resolvedOAuthTarget = nil
                        snapshot.status.needsCloudSignIn = true
                        snapshot.status.cloudSyncBucket = ""
                        snapshot.status.cloudSyncRelay = ""
                        snapshot.status.cloudSyncStatus = reason
                        snapshot.status.cloudSyncError = nil
                    }
                } catch {
                    preferredRelayHost = nil
                    snapshot.status.needsCloudSignIn = false
                    snapshot.status.cloudSyncStatus = "Sync failed"
                    snapshot.status.cloudSyncError = error.localizedDescription
                }
            } else {
                cachedShards = cachedShards.filter { $0.value.sourceKind != .cloud }
                lastUploadedHashes.removeAll()
                lastUploadedBucket = ""
                preferredRelayHost = nil
                resolvedOAuthTarget = nil
                snapshot.status.needsCloudSignIn = false
                snapshot.status.cloudSyncStatus = "Off"
                snapshot.status.cloudSyncBucket = ""
                snapshot.status.cloudSyncRelay = ""
                snapshot.status.cloudSyncError = nil
            }
            lastRemoteSyncAt = Date()
        }

        snapshot.shards = orderedShards()
        snapshot.status.lastSyncedAt = Date()
        snapshot.status.isRefreshing = false
        persistCachedShards()
        return snapshot
    }

    // MARK: - Shard Disk Cache

    private func loadCachedShards() {
        guard let data = try? Data(contentsOf: shardsFile),
              let shards = try? JSONCoding.decode([AgyUsageShard].self, from: data) else { return }
        for s in shards where s.sourceKind == .local || s.hasAnyUsage {
            cachedShards[s.deviceId] = s
        }
        snapshot.shards = orderedShards()
    }

    private func persistCachedShards() {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        if let data = try? JSONCoding.encode(orderedShards()) {
            try? data.write(to: shardsFile, options: .atomic)
        }
    }

    private func orderedShards() -> [AgyUsageShard] {
        cachedShards.values.sorted { a, b in
            if (a.sourceKind == .local) != (b.sourceKind == .local) { return a.sourceKind == .local }
            return a.deviceName.localizedCaseInsensitiveCompare(b.deviceName) == .orderedAscending
        }
    }

    private static func shardDigest(_ shard: AgyUsageShard) -> String {
        var acc = "I:\(shard.deviceIcon ?? "");"
        func appendBuckets(_ buckets: [String: [String: AgyTokenCounts]], tag: String) {
            acc += tag
            for key in buckets.keys.sorted() {
                acc += key + ":"
                if let models = buckets[key] {
                    for m in models.keys.sorted() {
                        if let c = models[m] {
                            acc += "\(m)=\(c.input),\(c.cacheRead),\(c.output),\(c.calls);"
                        }
                    }
                }
            }
        }
        appendBuckets(shard.days, tag: "d|")
        appendBuckets(shard.hours, tag: "|h|")
        return CryptoHelper.shortFingerprint(acc)
    }

    private func emit() {
        onChange?(snapshot)
    }
}

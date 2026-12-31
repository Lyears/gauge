import Foundation

// MARK: - Scheduling & Persistence Actor

public actor AgyUsageTracker {
    public static let defaultBaseInterval: TimeInterval = 300
    public static let localIntervalRatio: Double = 0.2
    public static let remoteIntervalRatio: Double = 2.0
    public static let defaultMinUploadInterval: TimeInterval = 1800    // 30m upload coalescing on background ticks
    public static let defaultDiscoveryInterval: TimeInterval = 21600   // 6h Class A ListObjects discovery cadence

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
    private let syncStateFile: URL
    private let localIntervalOverride: TimeInterval?
    private let remoteIntervalOverride: TimeInterval?
    private let minUploadInterval: TimeInterval
    private let discoveryInterval: TimeInterval
    private let clock: @Sendable () -> Date
    private let sshDiscover: @Sendable () -> [String]
    private let sshCollect: @Sendable (String) async throws -> AgyUsageShard

    private var cachedShards: [String: AgyUsageShard] = [:]
    private var syncState = AgySyncState()
    private var diskStateLoaded = false
    private var preferredRelayHost: String?
    private var resolvedOAuthTarget: (project: String, bucket: String)?
    private var snapshot = AgyUsageSnapshot()
    private var lastLocalScanAt: Date?
    private var lastRemoteSyncAt: Date?
    private var inFlightTask: Task<AgyUsageSnapshot, Never>?
    private var inFlightGeneration: UInt64 = 0
    private var cleanupTask: Task<AgyCloudCleanupResult, Never>?
    private var cleanupGeneration: UInt64 = 0
    private var pendingForceLocal = false
    private var pendingForceRemote = false
    private var pendingIncludeRemote = false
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
        minUploadInterval: TimeInterval = AgyUsageTracker.defaultMinUploadInterval,
        discoveryInterval: TimeInterval = AgyUsageTracker.defaultDiscoveryInterval,
        clock: (@Sendable () -> Date)? = nil,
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
        self.syncStateFile = cacheDir.appendingPathComponent("agy-sync-state.json")
        self.localIntervalOverride = localInterval
        self.remoteIntervalOverride = remoteInterval
        self.minUploadInterval = max(0, minUploadInterval)
        self.discoveryInterval = max(0, discoveryInterval)
        self.clock = clock ?? { Date() }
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
        ensureDiskStateLoaded()
        emit()

        loopTask = Task { [weak self] in
            guard let self else { return }
            // Startup runs an initial local + remote refresh without forcing ListObjects
            // or bypassing upload coalescing when persisted sync state is already fresh.
            _ = await self.refresh(includeRemote: true, force: false)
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
        inFlightGeneration &+= 1
        inFlightTask?.cancel()
        inFlightTask = nil
        cleanupGeneration &+= 1
        cleanupTask?.cancel()
        cleanupTask = nil
        pendingForceLocal = false
        pendingForceRemote = false
        pendingIncludeRemote = false
        if snapshot.status.isRefreshing {
            snapshot.status.isRefreshing = false
            emit()
        }
    }

    @discardableResult
    public func refreshIfStale() async -> AgyUsageSnapshot {
        while let cleaning = cleanupTask {
            _ = await cleaning.value
        }
        ensureDiskStateLoaded()
        let now = clock()
        let intervals = await effectiveIntervals()
        let needLocal = Self.isIntervalElapsed(since: lastLocalScanAt, now: now, interval: intervals.local)
        let needRemote = Self.isIntervalElapsed(since: lastRemoteSyncAt, now: now, interval: intervals.remote)
        guard needLocal || needRemote else { return snapshot }
        return await refresh(includeRemote: needRemote, force: false)
    }

    @discardableResult
    public func refresh(includeRemote: Bool = true, force: Bool = true) async -> AgyUsageSnapshot {
        // Strictly serialize against any in-progress cloud cleanup before reading config or mutating shards.
        while let cleaning = cleanupTask {
            _ = await cleaning.value
        }
        ensureDiskStateLoaded()
        if let existing = inFlightTask {
            if force {
                pendingForceLocal = true
                if includeRemote { pendingForceRemote = true }
            } else if includeRemote {
                pendingIncludeRemote = true
            }
            return await existing.value
        }

        inFlightGeneration &+= 1
        let gen = inFlightGeneration
        let task = Task<AgyUsageSnapshot, Never> { [weak self] in
            guard let self else { return AgyUsageSnapshot() }
            return await self.runRefreshLoop(initialIncludeRemote: includeRemote, initialForce: force, generation: gen)
        }
        inFlightTask = task
        return await task.value
    }

    /// Disables cloud sync, deletes remote shards for this Mac + managed SSH hosts (and the bucket if now empty),
    /// and clears all local `.cloud` cached shards, persisted sync state, and retired settings keys.
    /// Mutually exclusive with `refresh()`.
    public func disableCloudSyncAndCleanup() async -> AgyCloudCleanupResult {
        if let existingCleanup = cleanupTask {
            return await existingCleanup.value
        }

        cleanupGeneration &+= 1
        let gen = cleanupGeneration
        let task = Task<AgyCloudCleanupResult, Never> { [weak self] in
            guard let self else {
                return AgyCloudCleanupResult(remoteReached: false, message: "Cloud sync off")
            }
            return await self.performCloudCleanup(generation: gen)
        }
        cleanupTask = task
        return await task.value
    }

    private func isCancelledOrSuperseded(_ generation: UInt64) -> Bool {
        Task.isCancelled || inFlightGeneration != generation
    }

    private func performCloudCleanup(generation: UInt64) async -> AgyCloudCleanupResult {
        defer {
            if cleanupGeneration == generation {
                cleanupTask = nil
            }
        }
        while let running = inFlightTask {
            pendingForceLocal = false
            pendingForceRemote = false
            pendingIncludeRemote = false
            _ = await running.value
        }
        ensureDiskStateLoaded()

        let config = await AgySyncConfig.load(from: store)
        let discovered = config.autoDiscoverSSH ? sshDiscover() : []
        let relayHosts = candidateRelayHosts(config: config, discovered: discovered)

        var managedKeys = Set<String>()
        managedKeys.insert(AgyUsageShard.canonicalHostKey(for: config.effectiveDeviceId))
        if !syncState.lastLocalCanonKey.isEmpty {
            managedKeys.insert(syncState.lastLocalCanonKey)
        }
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
        clearSyncState()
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

    private func activeSSHHosts(config: AgySyncConfig, discovered: [String]) -> (hosts: [String], disabledKeys: Set<String>) {
        let disabledSet = Set(config.disabledSSHHosts)
        let disabledKeys = Set(config.disabledSSHHosts.map { AgyUsageShard.canonicalHostKey(for: $0) })

        var hosts: [String] = []
        var seen = Set<String>()
        for h in discovered + config.extraSSHHosts {
            let trimmed = h.trimmingCharacters(in: .whitespacesAndNewlines)
            let canon = AgyUsageShard.canonicalHostKey(for: trimmed)
            guard AgySSHScanner.isValidSSHHost(trimmed),
                  !disabledSet.contains(trimmed),
                  !disabledKeys.contains(canon),
                  seen.insert(trimmed).inserted else { continue }
            hosts.append(trimmed)
        }
        return (hosts, disabledKeys)
    }

    private func candidateRelayHosts(
        config: AgySyncConfig,
        discovered: [String]? = nil,
        deprioritized: Set<String> = []
    ) -> [String] {
        let autoHosts = discovered ?? (config.autoDiscoverSSH ? sshDiscover() : [])
        let active = activeSSHHosts(config: config, discovered: autoHosts).hosts

        var healthy: [String] = []
        var degraded: [String] = []
        for host in active {
            if deprioritized.contains(host) {
                degraded.append(host)
            } else {
                healthy.append(host)
            }
        }

        if let pref = preferredRelayHost, let idx = healthy.firstIndex(of: pref), idx > 0 {
            healthy.remove(at: idx)
            healthy.insert(pref, at: 0)
        }
        return healthy + degraded
    }

    private func runRefreshLoop(initialIncludeRemote: Bool, initialForce: Bool, generation: UInt64) async -> AgyUsageSnapshot {
        defer {
            if inFlightGeneration == generation {
                inFlightTask = nil
            }
        }
        var nextIncludeRemote = initialIncludeRemote
        var nextForce = initialForce

        while true {
            _ = await performSingleRefresh(includeRemote: nextIncludeRemote, force: nextForce, generation: generation)
            if isCancelledOrSuperseded(generation) { break }
            if pendingForceLocal || pendingForceRemote {
                nextIncludeRemote = pendingForceRemote || pendingIncludeRemote
                nextForce = true
                pendingForceLocal = false
                pendingForceRemote = false
                pendingIncludeRemote = false
                continue
            }
            if pendingIncludeRemote {
                nextIncludeRemote = true
                nextForce = false
                pendingIncludeRemote = false
                continue
            }
            break
        }
        return snapshot
    }

    private func performSingleRefresh(includeRemote: Bool, force: Bool, generation: UInt64) async -> AgyUsageSnapshot {
        let config = await AgySyncConfig.load(from: store)
        if isCancelledOrSuperseded(generation) { return snapshot }
        guard config.enabled else {
            snapshot.status.isRefreshing = false
            emit()
            return snapshot
        }

        let now = clock()
        let intervals = await effectiveIntervals()
        if isCancelledOrSuperseded(generation) { return snapshot }
        let runLocal = force || Self.isIntervalElapsed(since: lastLocalScanAt, now: now, interval: intervals.local)
        let runRemote = includeRemote && (force || Self.isIntervalElapsed(since: lastRemoteSyncAt, now: now, interval: intervals.remote))
        guard runLocal || runRemote else { return snapshot }

        snapshot.status.isRefreshing = true
        emit()
        defer {
            if inFlightGeneration == generation {
                snapshot.status.isRefreshing = false
                emit()
            }
        }

        var activeShardsForUpload: [AgyUsageShard] = []
        let localId = config.effectiveDeviceId
        let localName = config.effectiveDeviceName
        let localCanonKey = AgyUsageShard.canonicalHostKey(for: localId)

        // 1. Local incremental transcript scan
        if runLocal {
            let scanNow = clock()
            let report = await localScanner.scan(deviceId: localId, deviceName: localName, now: scanNow)
            if isCancelledOrSuperseded(generation) { return snapshot }
            cachedShards = cachedShards.filter { key, shard in
                if shard.sourceKind == .local { return key == report.shard.deviceId }
                if shard.sourceKind == .cloud { return AgyUsageShard.canonicalHostKey(for: key) != localCanonKey }
                return true
            }
            cachedShards[report.shard.deviceId] = report.shard
            if report.shard.hasAnyUsage {
                activeShardsForUpload.append(report.shard)
            }
            lastLocalScanAt = scanNow
        } else if let existingLocal = cachedShards[localId], existingLocal.hasAnyUsage {
            activeShardsForUpload.append(existingLocal)
        }

        // 2. Remote SSH + zero-config Cloud Sync (GCS)
        if runRemote {
            let discovered = config.autoDiscoverSSH ? sshDiscover() : []
            snapshot.status.discoveredSSHHosts = discovered
            snapshot.status.explicitSSHHosts = Set(config.extraSSHHosts)

            let (targetHosts, disabledKeys) = activeSSHHosts(config: config, discovered: discovered)
            var targetHostByKey: [String: String] = [:]
            var targetSSHIds = Set<String>()
            for h in targetHosts {
                targetHostByKey[AgyUsageShard.canonicalHostKey(for: h)] = h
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
                if isCancelledOrSuperseded(generation) { return snapshot }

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
                        if err is CancellationError { continue }
                        sshErrors[host] = err.localizedDescription
                    }
                }
            }
            snapshot.status.sshErrors = sshErrors

            // Re-check latest cloudSyncEnabled & queued cleanup after slow SSH probes so we never upload after OFF.
            let latestConfig = await AgySyncConfig.load(from: store)
            if isCancelledOrSuperseded(generation) { return snapshot }
            if cleanupTask == nil && latestConfig.enabled && latestConfig.cloudSyncEnabled {
                await performCloudSync(
                    config: latestConfig,
                    discovered: discovered,
                    activeShardsForUpload: activeShardsForUpload,
                    localCanonKey: localCanonKey,
                    targetHostByKey: targetHostByKey,
                    disabledKeys: disabledKeys,
                    emptySSHKeys: emptySSHKeys,
                    sshErrors: sshErrors,
                    force: force,
                    generation: generation
                )
                if isCancelledOrSuperseded(generation) { return snapshot }
            } else if cleanupTask == nil && !latestConfig.cloudSyncEnabled {
                cachedShards = cachedShards.filter { $0.value.sourceKind != .cloud }
                clearSyncState()
                snapshot.status.needsCloudSignIn = false
                snapshot.status.cloudSyncStatus = "Off"
                snapshot.status.cloudSyncBucket = ""
                snapshot.status.cloudSyncRelay = ""
                snapshot.status.cloudSyncError = nil
            }
            lastRemoteSyncAt = clock()
        }

        if isCancelledOrSuperseded(generation) { return snapshot }
        snapshot.shards = orderedShards()
        snapshot.status.lastSyncedAt = clock()
        snapshot.status.isRefreshing = false
        persistCachedShards()
        return snapshot
    }

    private func performCloudSync(
        config: AgySyncConfig,
        discovered: [String],
        activeShardsForUpload: [AgyUsageShard],
        localCanonKey: String,
        targetHostByKey: [String: String],
        disabledKeys: Set<String>,
        emptySSHKeys: Set<String>,
        sshErrors: [String: String],
        force: Bool,
        generation: UInt64
    ) async {
        do {
            let syncNow = clock()
            let hasKnownBucket = !syncState.lastUploadedBucket.isEmpty

            var freshKeys = Set(activeShardsForUpload.map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) })
            freshKeys.insert(localCanonKey)
            freshKeys.formUnion(emptySSHKeys)

            // If this Mac's deviceName (and thus canonical ID) changed, exclude the retired key from remote merge
            // so we never re-download our own old shard as a duplicate `.cloud` peer, and delete it after upload.
            let retiredLocalKey: String? = (!syncState.lastLocalCanonKey.isEmpty
                && syncState.lastLocalCanonKey != localCanonKey
                && hasKnownBucket)
                ? syncState.lastLocalCanonKey
                : nil
            if let retired = retiredLocalKey {
                freshKeys.insert(retired)
                cachedShards = cachedShards.filter { key, shard in
                    guard shard.sourceKind == .cloud else { return true }
                    return AgyUsageShard.canonicalHostKey(for: key) != retired
                        && AgyUsageShard.canonicalHostKey(for: shard.deviceId) != retired
                }
                syncState.knownRemoteKeys.removeAll { $0 == retired }
                syncState.remoteETags.removeValue(forKey: retired)
                syncState.lastUploadedHashes.removeValue(forKey: retired)
                syncState.lastUploadedAt.removeValue(forKey: retired)
            }

            // Change-gated + coalesced upload:
            // 1. NEVER upload a shard whose digest already matches lastUploadedHashes[canon] for the same bucket.
            // 2. On background ticks (force == false), coalesce dirty writes within minUploadInterval.
            var shardsToUpload: [AgyUsageShard] = []
            var pendingHashes: [(String, String)] = []
            var allHashes: [(String, String)] = []
            for shard in activeShardsForUpload {
                let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                let digest = Self.shardDigest(shard)
                allHashes.append((canon, digest))
                if hasKnownBucket && syncState.lastUploadedHashes[canon] == digest {
                    continue
                }
                if !force && hasKnownBucket, let lastUp = syncState.lastUploadedAt[canon] {
                    let elapsed = syncNow.timeIntervalSince(lastUp)
                    if elapsed >= 0 && elapsed < minUploadInterval {
                        continue
                    }
                }
                shardsToUpload.append(shard)
                pendingHashes.append((canon, digest))
            }
            var uploadedKeys = Set(shardsToUpload.map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) })

            let relayHosts = candidateRelayHosts(
                config: config,
                discovered: discovered,
                deprioritized: Set(sshErrors.keys)
            )

            // Discovery cadence: trigger ListObjects only on first init, after discoveryInterval, or on manual Refresh.
            let discoveryIsFresh: Bool
            if hasKnownBucket, let lastListed = syncState.lastListedAt {
                let elapsed = syncNow.timeIntervalSince(lastListed)
                discoveryIsFresh = elapsed >= 0 && elapsed < discoveryInterval
            } else {
                discoveryIsFresh = false
            }
            let shouldDiscover = force || !discoveryIsFresh

            let cachedCanonicalKeys = Set(
                cachedShards.values.filter(\.hasAnyUsage).map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) }
            )
            let hintKnownKeys = syncState.knownRemoteKeys.filter { key in
                !key.isEmpty && !freshKeys.contains(key) && !disabledKeys.contains(key)
            }
            var hintETags: [String: String] = [:]
            for (key, etag) in syncState.remoteETags {
                // Only send If-None-Match when we actually hold the cached shard body locally.
                guard !etag.isEmpty,
                      !freshKeys.contains(key),
                      !disabledKeys.contains(key),
                      cachedCanonicalKeys.contains(key) else { continue }
                hintETags[key] = etag
            }
            let hints = AgyCloudSyncHints(
                knownRemoteKeys: hintKnownKeys,
                knownETags: hintETags,
                forceDiscovery: shouldDiscover,
                allowSkipListObjects: !shouldDiscover
            )

            let initialOutcome = try await gcsSync.sync(
                localShards: shardsToUpload,
                skipCanonicalKeys: freshKeys,
                relayHosts: relayHosts,
                preferredTarget: resolvedOAuthTarget,
                hints: hints
            )
            if isCancelledOrSuperseded(generation) { return }

            // Backfill skipped shards on bucket switch (without duplicate ListObjects when initial discovery ran)
            // OR when discovery reports an active local/SSH shard missing (recreated same-name bucket / external delete).
            var bucketSwitched = false
            var effectiveOutcome = initialOutcome
            if case .synced(var initialResult) = initialOutcome {
                let switched = !initialResult.bucket.isEmpty
                    && !syncState.lastUploadedBucket.isEmpty
                    && syncState.lastUploadedBucket != initialResult.bucket
                let backfillTarget = initialResult.project.isEmpty
                    ? resolvedOAuthTarget
                    : (initialResult.project, initialResult.bucket)

                if switched {
                    bucketSwitched = true
                    let missing = activeShardsForUpload.filter {
                        !uploadedKeys.contains(AgyUsageShard.canonicalHostKey(for: $0.deviceId))
                    }
                    if !initialResult.didDiscover {
                        effectiveOutcome = try await gcsSync.sync(
                            localShards: missing,
                            skipCanonicalKeys: freshKeys,
                            relayHosts: relayHosts,
                            preferredTarget: backfillTarget,
                            hints: AgyCloudSyncHints(
                                knownRemoteKeys: [],
                                knownETags: [:],
                                forceDiscovery: true,
                                allowSkipListObjects: false
                            )
                        )
                        if isCancelledOrSuperseded(generation) { return }
                    } else if !missing.isEmpty {
                        // Discovery already ran on the new bucket; perform upload-only backfill (0 extra ListObjects).
                        let backfillOutcome = try await gcsSync.sync(
                            localShards: missing,
                            skipCanonicalKeys: freshKeys,
                            relayHosts: relayHosts,
                            preferredTarget: backfillTarget,
                            hints: AgyCloudSyncHints(
                                knownRemoteKeys: [],
                                knownETags: [:],
                                forceDiscovery: false,
                                allowSkipListObjects: true
                            )
                        )
                        if isCancelledOrSuperseded(generation) { return }
                        if case .synced(let backfillResult) = backfillOutcome {
                            initialResult.uploaded += backfillResult.uploaded
                            if var present = initialResult.presentSkippedKeys {
                                for s in missing { present.insert(AgyUsageShard.canonicalHostKey(for: s.deviceId)) }
                                initialResult.presentSkippedKeys = present
                            }
                            effectiveOutcome = .synced(initialResult)
                        } else {
                            effectiveOutcome = backfillOutcome
                        }
                    }
                    pendingHashes = allHashes
                    for s in missing { uploadedKeys.insert(AgyUsageShard.canonicalHostKey(for: s.deviceId)) }
                } else if initialResult.didDiscover, let presentSkipped = initialResult.presentSkippedKeys {
                    let missingRemote = activeShardsForUpload.filter { shard in
                        let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                        return !uploadedKeys.contains(canon) && !presentSkipped.contains(canon)
                    }
                    if !missingRemote.isEmpty {
                        let backfillOutcome = try await gcsSync.sync(
                            localShards: missingRemote,
                            skipCanonicalKeys: freshKeys,
                            relayHosts: relayHosts,
                            preferredTarget: backfillTarget,
                            hints: AgyCloudSyncHints(
                                knownRemoteKeys: [],
                                knownETags: [:],
                                forceDiscovery: false,
                                allowSkipListObjects: true
                            )
                        )
                        if isCancelledOrSuperseded(generation) { return }
                        if case .synced(let backfillResult) = backfillOutcome {
                            initialResult.uploaded += backfillResult.uploaded
                            var updatedPresent = presentSkipped
                            for shard in missingRemote {
                                let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                                updatedPresent.insert(canon)
                                uploadedKeys.insert(canon)
                                pendingHashes.append((canon, Self.shardDigest(shard)))
                            }
                            initialResult.presentSkippedKeys = updatedPresent
                            effectiveOutcome = .synced(initialResult)
                        }
                    }
                }
            }

            switch effectiveOutcome {
            case .synced(let result):
                let isNonSSHRelay = result.relay == "local gcloud" || result.relay == "Google sign-in" || result.relay == "GCP ADC"
                preferredRelayHost = isNonSSHRelay ? nil : result.relay
                if !result.project.isEmpty && !result.bucket.isEmpty {
                    resolvedOAuthTarget = (result.project, result.bucket)
                }

                let completedAt = clock()
                let previousKnownKeys = syncState.knownRemoteKeys
                let previousETags = syncState.remoteETags
                let switched = bucketSwitched || (!result.bucket.isEmpty && !syncState.lastUploadedBucket.isEmpty && syncState.lastUploadedBucket != result.bucket)

                // After new shard is uploaded on the same bucket, delete any retired local shard from an earlier deviceName rename.
                var retiredCleanedOrAbsent = (retiredLocalKey == nil) || switched
                if !switched, let retired = retiredLocalKey {
                    if result.didDiscover, let present = result.presentSkippedKeys, !present.contains(retired) {
                        retiredCleanedOrAbsent = true
                    } else {
                        let cleanupRes = await gcsSync.cleanup(
                            canonicalKeys: [retired],
                            relayHosts: relayHosts,
                            preferredTarget: result.project.isEmpty ? resolvedOAuthTarget : (result.project, result.bucket)
                        )
                        if isCancelledOrSuperseded(generation) { return }
                        retiredCleanedOrAbsent = cleanupRes.remoteReached
                    }
                }
                if switched {
                    syncState.resetForBucketSwitch(bucket: result.bucket, project: result.project)
                    cachedShards = cachedShards.filter { $0.value.sourceKind != .cloud }
                } else {
                    if !result.bucket.isEmpty { syncState.lastUploadedBucket = result.bucket }
                    if !result.project.isEmpty { syncState.lastUploadedProject = result.project }
                }
                for (k, d) in pendingHashes {
                    syncState.lastUploadedHashes[k] = d
                    syncState.lastUploadedAt[k] = completedAt
                }
                if result.didDiscover {
                    syncState.lastListedAt = completedAt
                }
                if retiredCleanedOrAbsent {
                    if !result.bucket.isEmpty {
                        syncState.lastLocalCanonKey = localCanonKey
                    }
                } else if let retired = retiredLocalKey {
                    syncState.lastLocalCanonKey = retired
                }

                // Single-pass prune of deleted (404) or vanished (authoritative discovery) `.cloud` shards.
                var liveDiscovered: Set<String>? = nil
                if result.didDiscover {
                    var live = Set(result.knownRemoteKeys.map { AgyUsageShard.canonicalHostKey(for: $0) })
                    live.formUnion(result.unchangedKeys.map { AgyUsageShard.canonicalHostKey(for: $0) })
                    for shard in result.shards {
                        live.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceId))
                    }
                    liveDiscovered = live
                }
                if !result.missingKeys.isEmpty || liveDiscovered != nil {
                    cachedShards = cachedShards.filter { key, shard in
                        guard shard.sourceKind == .cloud else { return true }
                        let k1 = AgyUsageShard.canonicalHostKey(for: key)
                        let k2 = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                        if result.missingKeys.contains(k1) || result.missingKeys.contains(k2) { return false }
                        if let live = liveDiscovered, !live.contains(k1) && !live.contains(k2) { return false }
                        return true
                    }
                }

                // Merge downloaded/updated remote shards; 304 unchanged shards remain preserved in cachedShards.
                // For `.cloud` replacing `.cloud`, GCS is authoritative (accept unconditionally so peer clock skew cannot desync ETag & body).
                var emptyDownloadedKeys = Set<String>()
                for shard in result.shards {
                    let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                    guard shard.hasAnyUsage else {
                        emptyDownloadedKeys.insert(canon)
                        continue
                    }
                    if freshKeys.contains(canon) || disabledKeys.contains(canon) { continue }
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
                        if existingPair.value.sourceKind != .cloud, existingPair.value.updatedAt > shard.updatedAt {
                            continue
                        }
                        if existingPair.key != shard.deviceId {
                            cachedShards.removeValue(forKey: existingPair.key)
                        }
                    }
                    cachedShards[shard.deviceId] = shard
                }

                // Reconcile persisted knownRemoteKeys & remoteETags.
                // Trust result.knownRemoteKeys as authoritative (preserves isCanonical filtering for legacy ssh-* objects).
                var nextKnown = Set(result.knownRemoteKeys.map { AgyUsageShard.canonicalHostKey(for: $0) })
                if !switched {
                    // Retain previously known peer keys skipped solely because live SSH covered them on this tick.
                    for prev in previousKnownKeys where freshKeys.contains(prev) {
                        nextKnown.insert(prev)
                    }
                }
                // Track active non-local SSH shards uploaded by this Mac (or confirmed present) so walking off LAN
                // fetches their cloud shard immediately without waiting 6h (0 extra GETs while online via SSH).
                for key in uploadedKeys where key != localCanonKey {
                    nextKnown.insert(key)
                }
                if let present = result.presentSkippedKeys {
                    for key in present where key != localCanonKey && targetHostByKey[key] != nil {
                        nextKnown.insert(key)
                    }
                }
                nextKnown.remove(localCanonKey)
                if let retired = retiredLocalKey { nextKnown.remove(retired) }
                nextKnown.subtract(disabledKeys)
                nextKnown.subtract(emptySSHKeys)
                nextKnown.subtract(emptyDownloadedKeys)
                nextKnown.subtract(result.missingKeys)
                nextKnown.remove("")
                syncState.knownRemoteKeys = nextKnown.sorted()

                var nextETags: [String: String] = [:]
                for key in syncState.knownRemoteKeys {
                    if let fresh = result.remoteETags[key], !fresh.isEmpty {
                        nextETags[key] = fresh
                    } else if !switched,
                              !uploadedKeys.contains(key),
                              let prev = previousETags[key], !prev.isEmpty,
                              result.unchangedKeys.contains(key) || freshKeys.contains(key) {
                        nextETags[key] = prev
                    }
                }
                syncState.remoteETags = nextETags

                // Prune stale upload metadata outside currently managed devices.
                var managedUploadKeys = Set(targetHostByKey.keys)
                managedUploadKeys.insert(localCanonKey)
                for shard in activeShardsForUpload {
                    managedUploadKeys.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceId))
                }
                syncState.lastUploadedHashes = syncState.lastUploadedHashes.filter { managedUploadKeys.contains($0.key) }
                syncState.lastUploadedAt = syncState.lastUploadedAt.filter { managedUploadKeys.contains($0.key) }
                persistSyncState()

                // Count all live terminals (local + active/offline SSH with history + all live/304 `.cloud` shards).
                let mergedCloudCount = cachedShards.values.filter { $0.sourceKind == .cloud && $0.hasAnyUsage }.count
                let totalTerminals = cachedShards.values.filter { $0.sourceKind == .local || $0.hasAnyUsage }.count
                snapshot.status.needsCloudSignIn = false
                snapshot.status.cloudSyncBucket = result.bucket
                snapshot.status.cloudSyncRelay = result.relay
                snapshot.status.cloudSyncStatus = "Synced via \(result.relay) (\(totalTerminals) terminal\(totalTerminals == 1 ? "" : "s")\(mergedCloudCount > 0 ? ", \(mergedCloudCount) cloud" : ""))"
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
        } catch is CancellationError {
            return
        } catch {
            if isCancelledOrSuperseded(generation) { return }
            preferredRelayHost = nil
            snapshot.status.needsCloudSignIn = false
            snapshot.status.cloudSyncStatus = "Sync failed"
            snapshot.status.cloudSyncError = error.localizedDescription
        }
    }

    // MARK: - Shard & Sync State Disk Cache

    private func ensureDiskStateLoaded() {
        guard !diskStateLoaded else { return }
        diskStateLoaded = true
        loadCachedShards()
        loadSyncState()
    }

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

    private func loadSyncState() {
        guard let data = try? Data(contentsOf: syncStateFile),
              let decoded = try? JSONCoding.decode(AgySyncState.self, from: data) else {
            syncState = AgySyncState()
            return
        }
        syncState = decoded
        if !decoded.lastUploadedProject.isEmpty && !decoded.lastUploadedBucket.isEmpty {
            resolvedOAuthTarget = (decoded.lastUploadedProject, decoded.lastUploadedBucket)
        }
    }

    private func persistSyncState() {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        if let data = try? JSONCoding.encode(syncState) {
            try? data.write(to: syncStateFile, options: .atomic)
        }
    }

    private func clearSyncState() {
        syncState = AgySyncState()
        preferredRelayHost = nil
        resolvedOAuthTarget = nil
        try? FileManager.default.removeItem(at: syncStateFile)
    }

    private func orderedShards() -> [AgyUsageShard] {
        cachedShards.values.sorted { a, b in
            if (a.sourceKind == .local) != (b.sourceKind == .local) { return a.sourceKind == .local }
            return a.deviceName.localizedCaseInsensitiveCompare(b.deviceName) == .orderedAscending
        }
    }

    private static func isIntervalElapsed(since previous: Date?, now: Date, interval: TimeInterval) -> Bool {
        guard let previous else { return true }
        let elapsed = now.timeIntervalSince(previous)
        return elapsed < 0 || elapsed >= interval
    }

    /// Computes a deterministic digest over `deviceName`, `deviceIcon`, and `days` (intentionally excluding
    /// the rolling 48h `hours` window, which is strictly a subset of `days` and otherwise causes phantom hourly writes).
    static func shardDigest(_ shard: AgyUsageShard) -> String {
        var acc = "N:\(shard.deviceName.utf8.count):\(shard.deviceName);I:\(shard.deviceIcon ?? "");d|"
        for key in shard.days.keys.sorted() {
            guard let models = shard.days[key] else { continue }
            let nonEmpty = models.keys.sorted().compactMap { m -> (String, AgyTokenCounts)? in
                guard let c = models[m], !c.isEmpty else { return nil }
                return (m, c)
            }
            guard !nonEmpty.isEmpty else { continue }
            acc += key + ":"
            for (m, c) in nonEmpty {
                acc += "\(m)=\(c.input),\(c.cacheRead),\(c.output),\(c.calls);"
            }
        }
        return CryptoHelper.shortFingerprint(acc)
    }

    private func emit() {
        onChange?(snapshot)
    }
}

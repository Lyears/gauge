import Foundation

// MARK: - Scheduling & Persistence Actor (Imperative Shell over AgySyncMachine)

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

    private var coreState = AgySyncCoreState()
    private var diskStateLoaded = false
    private var snapshot = AgyUsageSnapshot()
    private var lastLocalScanAt: Date?
    private var lastRemoteSyncAt: Date?
    private var inFlightTask: Task<AgyUsageSnapshot, Never>?
    private var inFlightGeneration: UInt64 = 0
    private var cleanupTask: Task<AgyCloudCleanupResult, Never>?
    private var cleanupGeneration: UInt64 = 0
    private var pendingRefresh = AgyPendingRefreshState()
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
        pendingRefresh = AgyPendingRefreshState()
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
        let needLocal = AgySyncMachine.isIntervalElapsed(since: lastLocalScanAt, now: now, interval: intervals.local)
        let needRemote = AgySyncMachine.isIntervalElapsed(since: lastRemoteSyncAt, now: now, interval: intervals.remote)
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
            pendingRefresh = AgySyncMachine.enqueueRefresh(
                pending: pendingRefresh,
                includeRemote: includeRemote,
                force: force
            )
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
            pendingRefresh = AgyPendingRefreshState()
            _ = await running.value
        }
        ensureDiskStateLoaded()

        let config = await AgySyncConfig.load(from: store)
        let discovered = config.autoDiscoverSSH ? sshDiscover() : []
        let relayHosts = candidateRelayHosts(config: config, discovered: discovered)
        let managedKeys = AgySyncMachine.cleanupManagedKeys(
            state: coreState,
            config: config,
            discovered: discovered
        )

        snapshot.status.isCleaningUpCloud = true
        snapshot.status.cloudSyncError = nil
        emit()

        let result = await gcsSync.cleanup(
            canonicalKeys: managedKeys,
            relayHosts: relayHosts,
            preferredTarget: coreState.resolvedTarget?.tuple
        )

        applyTransition(AgySyncMachine.applyCloudSyncDisabled(state: coreState))
        try? await store.delete(AgySyncConfig.legacyGCSBucketKey)
        try? await store.delete(AgySyncConfig.legacyGCSProjectKey)

        snapshot.shards = AgySyncMachine.orderedShards(from: coreState.cachedShards)
        snapshot.status.isCleaningUpCloud = false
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
        let activeHosts = AgySyncMachine.activeSSHHosts(config: config, discovered: autoHosts).hosts
        return AgySyncMachine.candidateRelayHosts(
            activeHosts: activeHosts,
            preferredRelayHost: coreState.preferredRelayHost,
            deprioritized: deprioritized
        )
    }

    private func runRefreshLoop(initialIncludeRemote: Bool, initialForce: Bool, generation: UInt64) async -> AgyUsageSnapshot {
        defer {
            if inFlightGeneration == generation {
                inFlightTask = nil
            }
        }
        var nextRequest = AgyRefreshRequest(includeRemote: initialIncludeRemote, force: initialForce)

        while true {
            _ = await performSingleRefresh(
                includeRemote: nextRequest.includeRemote,
                force: nextRequest.force,
                generation: generation
            )
            if isCancelledOrSuperseded(generation) { break }
            let consumed = AgySyncMachine.consumePendingRefresh(pendingRefresh)
            pendingRefresh = consumed.remaining
            guard let pendingNext = consumed.next else { break }
            nextRequest = pendingNext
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
        let runLocal = force || AgySyncMachine.isIntervalElapsed(since: lastLocalScanAt, now: now, interval: intervals.local)
        let runRemote = includeRemote && (force || AgySyncMachine.isIntervalElapsed(since: lastRemoteSyncAt, now: now, interval: intervals.remote))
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
            coreState.cachedShards = coreState.cachedShards.filter { key, shard in
                if shard.sourceKind == .local { return key == report.shard.deviceId }
                if shard.sourceKind == .cloud { return AgyUsageShard.canonicalHostKey(for: key) != localCanonKey }
                return true
            }
            coreState.cachedShards[report.shard.deviceId] = report.shard
            if report.shard.hasAnyUsage {
                activeShardsForUpload.append(report.shard)
            }
            lastLocalScanAt = scanNow
        } else if let existingLocal = coreState.cachedShards[localId], existingLocal.hasAnyUsage {
            activeShardsForUpload.append(existingLocal)
        }

        // 2. Remote SSH + zero-config Cloud Sync (GCS)
        if runRemote {
            let discovered = config.autoDiscoverSSH ? sshDiscover() : []
            snapshot.status.discoveredSSHHosts = discovered
            snapshot.status.explicitSSHHosts = Set(config.extraSSHHosts)

            let (targetHosts, disabledKeys) = AgySyncMachine.activeSSHHosts(config: config, discovered: discovered)
            var targetHostByKey: [String: String] = [:]
            var targetSSHIds = Set<String>()
            for host in targetHosts {
                targetHostByKey[AgyUsageShard.canonicalHostKey(for: host)] = host
                targetSSHIds.insert(AgyUsageShard.sanitizeDeviceId("ssh-\(host)"))
            }

            // Prune removed/disabled/empty remote shards; retain offline cache only for active targets with history.
            coreState.cachedShards = coreState.cachedShards.filter { key, shard in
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
                        coreState.cachedShards = coreState.cachedShards.filter { k, v in
                            !(v.sourceKind == .cloud && AgyUsageShard.canonicalHostKey(for: k) == hostCanon)
                        }
                        if shard.hasAnyUsage {
                            coreState.cachedShards[shard.deviceId] = shard
                            activeShardsForUpload.append(shard)
                        } else {
                            coreState.cachedShards.removeValue(forKey: shard.deviceId)
                            emptySSHKeys.insert(hostCanon)
                        }
                    case .failure(let err):
                        if err is CancellationError { continue }
                        sshErrors[host] = err.localizedDescription
                    }
                }
            }
            snapshot.status.sshErrors = sshErrors

            // Re-check latest cloudSyncEnabled & queued cleanup after slow SSH probes so we never upload after OFF
            // and never wipe `resolvedTarget` / `lastLocalCanonKey` before queued cleanup runs.
            let latestConfig = await AgySyncConfig.load(from: store)
            if isCancelledOrSuperseded(generation) { return snapshot }
            switch AgySyncMachine.decidePostSSHExit(
                cleanupQueued: cleanupTask != nil,
                latestEnabled: latestConfig.enabled,
                latestCloudSyncEnabled: latestConfig.cloudSyncEnabled
            ) {
            case .sync:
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
            case .disableAndClearState:
                applyTransition(AgySyncMachine.applyCloudSyncDisabled(state: coreState))
            case .skipPreserveState:
                break
            }
            lastRemoteSyncAt = clock()
        }

        if isCancelledOrSuperseded(generation) { return snapshot }
        snapshot.shards = AgySyncMachine.orderedShards(from: coreState.cachedShards)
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
            let decision = AgySyncMachine.planCloudSync(
                state: coreState,
                cleanupQueued: cleanupTask != nil,
                enabled: config.enabled,
                cloudSyncEnabled: config.cloudSyncEnabled,
                activeShardsForUpload: activeShardsForUpload,
                localCanonKey: localCanonKey,
                disabledKeys: disabledKeys,
                emptySSHKeys: emptySSHKeys,
                force: force,
                now: clock(),
                minUploadInterval: minUploadInterval,
                discoveryInterval: discoveryInterval
            )
            guard case .sync(let plan) = decision else {
                if case .skip(let clearState) = decision, clearState {
                    applyTransition(AgySyncMachine.applyCloudSyncDisabled(state: coreState))
                }
                return
            }

            coreState = plan.preparedState
            let relayHosts = candidateRelayHosts(
                config: config,
                discovered: discovered,
                deprioritized: Set(sshErrors.keys)
            )

            let initialOutcome = try await gcsSync.sync(
                localShards: plan.shardsToUpload,
                skipCanonicalKeys: plan.skipCanonicalKeys,
                relayHosts: relayHosts,
                preferredTarget: plan.preferredTarget?.tuple,
                hints: plan.hints
            )
            if isCancelledOrSuperseded(generation) { return }

            let followUp = AgySyncMachine.planPostSyncFollowUp(
                plan: plan,
                initialOutcome: initialOutcome,
                activeShardsForUpload: activeShardsForUpload
            )

            let backfillOutcome: AgyCloudSyncOutcome?
            switch followUp.backfill {
            case .none:
                backfillOutcome = nil
            case .bucketSwitchDiscoverAndUpload(let shards, let skipKeys, let hints, let target),
                 .bucketSwitchUploadOnly(let shards, let skipKeys, let hints, let target),
                 .selfHealUploadOnly(let shards, let skipKeys, let hints, let target):
                backfillOutcome = try await gcsSync.sync(
                    localShards: shards,
                    skipCanonicalKeys: skipKeys,
                    relayHosts: relayHosts,
                    preferredTarget: target?.tuple,
                    hints: hints
                )
                if isCancelledOrSuperseded(generation) { return }
            }

            let execution = AgySyncMachine.mergeBackfillOutcome(
                plan: plan,
                initialOutcome: initialOutcome,
                followUp: followUp,
                backfillOutcome: backfillOutcome
            )

            var retiredCleanupReached: Bool? = nil
            if case .synced = execution.outcome,
               case .delete(let retiredKey, let target) = followUp.retiredKeyCleanup {
                let cleanupRes = await gcsSync.cleanup(
                    canonicalKeys: [retiredKey],
                    relayHosts: relayHosts,
                    preferredTarget: target?.tuple
                )
                if isCancelledOrSuperseded(generation) { return }
                retiredCleanupReached = cleanupRes.remoteReached
            }

            let transition = AgySyncMachine.applyCloudSyncResult(
                plan: plan,
                execution: execution,
                activeShardsForUpload: activeShardsForUpload,
                targetHostByKey: targetHostByKey,
                retiredCleanupReached: retiredCleanupReached,
                completedAt: clock()
            )
            applyTransition(transition)
        } catch is CancellationError {
            return
        } catch {
            if isCancelledOrSuperseded(generation) { return }
            applyTransition(
                AgySyncMachine.applyCloudSyncError(
                    state: coreState,
                    errorMessage: error.localizedDescription
                )
            )
        }
    }

    private func applyTransition(_ transition: AgyCloudSyncTransition) {
        coreState = transition.state
        transition.status.apply(to: &snapshot.status)
        if transition.shouldRemoveSyncStateFile {
            try? FileManager.default.removeItem(at: syncStateFile)
        } else if transition.shouldPersistSyncState {
            persistSyncState()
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
        for shard in shards where shard.sourceKind == .local || shard.hasAnyUsage {
            coreState.cachedShards[shard.deviceId] = shard
        }
        snapshot.shards = AgySyncMachine.orderedShards(from: coreState.cachedShards)
    }

    private func persistCachedShards() {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        if let data = try? JSONCoding.encode(AgySyncMachine.orderedShards(from: coreState.cachedShards)) {
            try? data.write(to: shardsFile, options: .atomic)
        }
    }

    private func loadSyncState() {
        guard let data = try? Data(contentsOf: syncStateFile),
              let decoded = try? JSONCoding.decode(AgySyncState.self, from: data) else {
            coreState.syncState = AgySyncState()
            coreState.resolvedTarget = nil
            return
        }
        coreState = AgySyncMachine.restoreLoadedSyncState(
            decoded,
            existingCachedShards: coreState.cachedShards
        )
    }

    private func persistSyncState() {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        if let data = try? JSONCoding.encode(coreState.syncState) {
            try? data.write(to: syncStateFile, options: .atomic)
        }
    }

    static func shardDigest(_ shard: AgyUsageShard) -> String {
        AgySyncMachine.shardDigest(shard)
    }

    private func emit() {
        onChange?(snapshot)
    }
}

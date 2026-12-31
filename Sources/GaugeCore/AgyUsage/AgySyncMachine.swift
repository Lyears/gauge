import Foundation

// MARK: - Pure Functional Core for Cloud Sync State Machine (Zero IO, Zero Async, Zero Date())

public struct AgyOAuthTarget: Equatable, Hashable, Sendable {
    public var project: String
    public var bucket: String

    public init(project: String, bucket: String) {
        self.project = project
        self.bucket = bucket
    }

    public var tuple: (project: String, bucket: String) {
        (project, bucket)
    }
}

public struct AgySyncCoreState: Equatable, Sendable {
    public var syncState: AgySyncState
    public var cachedShards: [String: AgyUsageShard]
    public var preferredRelayHost: String?
    public var resolvedTarget: AgyOAuthTarget?

    public init(
        syncState: AgySyncState = AgySyncState(),
        cachedShards: [String: AgyUsageShard] = [:],
        preferredRelayHost: String? = nil,
        resolvedTarget: AgyOAuthTarget? = nil
    ) {
        self.syncState = syncState
        self.cachedShards = cachedShards
        self.preferredRelayHost = preferredRelayHost
        self.resolvedTarget = resolvedTarget
    }
}

public struct AgyPendingRefreshState: Equatable, Sendable {
    public var forceLocal: Bool
    public var forceRemote: Bool
    public var includeRemote: Bool

    public init(
        forceLocal: Bool = false,
        forceRemote: Bool = false,
        includeRemote: Bool = false
    ) {
        self.forceLocal = forceLocal
        self.forceRemote = forceRemote
        self.includeRemote = includeRemote
    }

    public var isEmpty: Bool {
        !forceLocal && !forceRemote && !includeRemote
    }
}

public struct AgyRefreshRequest: Equatable, Sendable {
    public var includeRemote: Bool
    public var force: Bool

    public init(includeRemote: Bool, force: Bool) {
        self.includeRemote = includeRemote
        self.force = force
    }
}

public enum AgySyncPostSSHDecision: Equatable, Sendable {
    /// Proceed with cloud sync.
    case sync
    /// Skip cloud sync while preserving `syncState`, `cachedShards`, `preferredRelayHost`, and `resolvedTarget`.
    /// Crucial when cloud cleanup is queued so `performCloudCleanup` retains `resolvedTarget` and `lastLocalCanonKey`.
    case skipPreserveState
    /// Cloud sync is disabled and no cleanup is queued: clear `.cloud` shards and reset persisted sync state.
    case disableAndClearState
}

public struct AgyCloudSyncPlan: Equatable, Sendable {
    public var preparedState: AgySyncCoreState
    public var shardsToUpload: [AgyUsageShard]
    public var skipCanonicalKeys: Set<String>
    public var hints: AgyCloudSyncHints
    public var preferredTarget: AgyOAuthTarget?
    public var localCanonKey: String
    public var disabledKeys: Set<String>
    public var emptySSHKeys: Set<String>
    public var retiredLocalKey: String?
    public var uploadedKeys: Set<String>
    public var pendingHashes: [String: String]
    public var allHashes: [String: String]

    public init(
        preparedState: AgySyncCoreState,
        shardsToUpload: [AgyUsageShard],
        skipCanonicalKeys: Set<String>,
        hints: AgyCloudSyncHints,
        preferredTarget: AgyOAuthTarget?,
        localCanonKey: String,
        disabledKeys: Set<String>,
        emptySSHKeys: Set<String>,
        retiredLocalKey: String?,
        uploadedKeys: Set<String>,
        pendingHashes: [String: String],
        allHashes: [String: String]
    ) {
        self.preparedState = preparedState
        self.shardsToUpload = shardsToUpload
        self.skipCanonicalKeys = skipCanonicalKeys
        self.hints = hints
        self.preferredTarget = preferredTarget
        self.localCanonKey = localCanonKey
        self.disabledKeys = disabledKeys
        self.emptySSHKeys = emptySSHKeys
        self.retiredLocalKey = retiredLocalKey
        self.uploadedKeys = uploadedKeys
        self.pendingHashes = pendingHashes
        self.allHashes = allHashes
    }
}

public enum AgyCloudSyncDecision: Equatable, Sendable {
    case skip(clearState: Bool)
    case sync(AgyCloudSyncPlan)
}

public enum AgyCloudBackfillAction: Equatable, Sendable {
    case none
    /// Bucket switched on a fast-path tick (`didDiscover == false`): upload missing shards and force discovery.
    case bucketSwitchDiscoverAndUpload(
        shards: [AgyUsageShard],
        skipCanonicalKeys: Set<String>,
        hints: AgyCloudSyncHints,
        preferredTarget: AgyOAuthTarget?
    )
    /// Bucket switched after discovery already ran (`didDiscover == true`): upload-only backfill (0 extra ListObjects).
    case bucketSwitchUploadOnly(
        shards: [AgyUsageShard],
        skipCanonicalKeys: Set<String>,
        hints: AgyCloudSyncHints,
        preferredTarget: AgyOAuthTarget?
    )
    /// Same bucket after discovery reported active local/SSH shards missing remotely: upload-only self-heal.
    case selfHealUploadOnly(
        shards: [AgyUsageShard],
        skipCanonicalKeys: Set<String>,
        hints: AgyCloudSyncHints,
        preferredTarget: AgyOAuthTarget?
    )
}

public enum AgyRetiredKeyCleanupAction: Equatable, Sendable {
    case none
    case skipAlreadyAbsent
    case delete(key: String, preferredTarget: AgyOAuthTarget?)
}

public struct AgyPostSyncFollowUpPlan: Equatable, Sendable {
    public var bucketSwitched: Bool
    public var backfill: AgyCloudBackfillAction
    public var retiredKeyCleanup: AgyRetiredKeyCleanupAction

    public init(
        bucketSwitched: Bool,
        backfill: AgyCloudBackfillAction,
        retiredKeyCleanup: AgyRetiredKeyCleanupAction
    ) {
        self.bucketSwitched = bucketSwitched
        self.backfill = backfill
        self.retiredKeyCleanup = retiredKeyCleanup
    }
}

public struct AgyMergedSyncExecution: Equatable, Sendable {
    public var outcome: AgyCloudSyncOutcome
    public var bucketSwitched: Bool
    public var uploadedKeys: Set<String>
    public var pendingHashes: [String: String]

    public init(
        outcome: AgyCloudSyncOutcome,
        bucketSwitched: Bool = false,
        uploadedKeys: Set<String> = [],
        pendingHashes: [String: String] = [:]
    ) {
        self.outcome = outcome
        self.bucketSwitched = bucketSwitched
        self.uploadedKeys = uploadedKeys
        self.pendingHashes = pendingHashes
    }
}

public struct AgyCloudSyncStatusUpdate: Equatable, Sendable {
    public var needsCloudSignIn: Bool
    public var cloudSyncStatus: String
    /// `nil` means preserve existing status value; `""` clears it.
    public var cloudSyncBucket: String?
    /// `nil` means preserve existing status value; `""` clears it.
    public var cloudSyncRelay: String?
    public var cloudSyncError: String?
    public var totalTerminals: Int
    public var mergedCloudCount: Int

    public init(
        needsCloudSignIn: Bool,
        cloudSyncStatus: String,
        cloudSyncBucket: String?,
        cloudSyncRelay: String?,
        cloudSyncError: String?,
        totalTerminals: Int,
        mergedCloudCount: Int
    ) {
        self.needsCloudSignIn = needsCloudSignIn
        self.cloudSyncStatus = cloudSyncStatus
        self.cloudSyncBucket = cloudSyncBucket
        self.cloudSyncRelay = cloudSyncRelay
        self.cloudSyncError = cloudSyncError
        self.totalTerminals = totalTerminals
        self.mergedCloudCount = mergedCloudCount
    }

    public func apply(to status: inout AgySyncStatus) {
        status.needsCloudSignIn = needsCloudSignIn
        status.cloudSyncStatus = cloudSyncStatus
        if let cloudSyncBucket {
            status.cloudSyncBucket = cloudSyncBucket
        }
        if let cloudSyncRelay {
            status.cloudSyncRelay = cloudSyncRelay
        }
        status.cloudSyncError = cloudSyncError
    }
}

public struct AgyCloudSyncTransition: Equatable, Sendable {
    public var state: AgySyncCoreState
    public var status: AgyCloudSyncStatusUpdate
    public var shouldPersistSyncState: Bool
    public var shouldRemoveSyncStateFile: Bool

    public init(
        state: AgySyncCoreState,
        status: AgyCloudSyncStatusUpdate,
        shouldPersistSyncState: Bool,
        shouldRemoveSyncStateFile: Bool
    ) {
        self.state = state
        self.status = status
        self.shouldPersistSyncState = shouldPersistSyncState
        self.shouldRemoveSyncStateFile = shouldRemoveSyncStateFile
    }
}

// MARK: - AgySyncMachine

public enum AgySyncMachine {
    /// Decides what to do after SSH collection finishes and latest config/cleanup state is checked.
    /// Invariant: when `cleanupQueued == true`, NEVER clears `resolvedTarget`, `lastLocalCanonKey`, or `preferredRelayHost`.
    public static func decidePostSSHExit(
        cleanupQueued: Bool,
        latestEnabled: Bool,
        latestCloudSyncEnabled: Bool
    ) -> AgySyncPostSSHDecision {
        if !cleanupQueued && latestEnabled && latestCloudSyncEnabled {
            return .sync
        }
        if !cleanupQueued && !latestCloudSyncEnabled {
            return .disableAndClearState
        }
        return .skipPreserveState
    }

    /// Computes a deterministic cloud sync plan (upload filtering, coalescing, discovery cadence,
    /// retired local key handling, and cache-backed ETag hints) without performing IO.
    public static func planCloudSync(
        state: AgySyncCoreState,
        cleanupQueued: Bool,
        enabled: Bool,
        cloudSyncEnabled: Bool,
        activeShardsForUpload: [AgyUsageShard],
        localCanonKey: String,
        disabledKeys: Set<String> = [],
        emptySSHKeys: Set<String> = [],
        force: Bool,
        now: Date,
        minUploadInterval: TimeInterval = AgyUsageTracker.defaultMinUploadInterval,
        discoveryInterval: TimeInterval = AgyUsageTracker.defaultDiscoveryInterval
    ) -> AgyCloudSyncDecision {
        switch decidePostSSHExit(
            cleanupQueued: cleanupQueued,
            latestEnabled: enabled,
            latestCloudSyncEnabled: cloudSyncEnabled
        ) {
        case .skipPreserveState:
            return .skip(clearState: false)
        case .disableAndClearState:
            return .skip(clearState: true)
        case .sync:
            break
        }

        var prepared = state
        let hasKnownBucket = !prepared.syncState.lastUploadedBucket.isEmpty

        var skipCanonicalKeys = Set(activeShardsForUpload.map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) })
        skipCanonicalKeys.insert(localCanonKey)
        skipCanonicalKeys.formUnion(emptySSHKeys)

        // If this Mac's deviceName (and thus canonical ID) changed, exclude the retired key from remote merge
        // so we never re-download our own old shard as a duplicate `.cloud` peer, and schedule remote deletion—
        // unless that canonical key is currently owned by an active upload shard (e.g., an active SSH host with usage).
        let activeUploadCanonKeys = Set(
            activeShardsForUpload
                .filter(\.hasAnyUsage)
                .map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) }
        )
        let retiredLocalKey: String? = (!prepared.syncState.lastLocalCanonKey.isEmpty
            && prepared.syncState.lastLocalCanonKey != localCanonKey
            && !activeUploadCanonKeys.contains(prepared.syncState.lastLocalCanonKey)
            && hasKnownBucket)
            ? prepared.syncState.lastLocalCanonKey
            : nil
        if let retired = retiredLocalKey {
            skipCanonicalKeys.insert(retired)
            prepared.cachedShards = prepared.cachedShards.filter { key, shard in
                guard shard.sourceKind == .cloud else { return true }
                return AgyUsageShard.canonicalHostKey(for: key) != retired
                    && AgyUsageShard.canonicalHostKey(for: shard.deviceId) != retired
            }
            prepared.syncState.knownRemoteKeys.removeAll { $0 == retired }
            prepared.syncState.remoteETags.removeValue(forKey: retired)
            prepared.syncState.lastUploadedHashes.removeValue(forKey: retired)
            prepared.syncState.lastUploadedAt.removeValue(forKey: retired)
        }

        // Change-gated + coalesced upload:
        // 1. NEVER upload a shard whose digest already matches lastUploadedHashes[canon] for the same bucket.
        // 2. On background ticks (force == false), coalesce dirty writes within minUploadInterval.
        var shardsToUpload: [AgyUsageShard] = []
        var pendingHashes: [String: String] = [:]
        var allHashes: [String: String] = [:]
        for shard in activeShardsForUpload {
            let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
            let digest = shardDigest(shard)
            allHashes[canon] = digest
            if hasKnownBucket && prepared.syncState.lastUploadedHashes[canon] == digest {
                continue
            }
            if !force && hasKnownBucket, let lastUp = prepared.syncState.lastUploadedAt[canon] {
                let elapsed = now.timeIntervalSince(lastUp)
                if elapsed >= 0 && elapsed < minUploadInterval {
                    continue
                }
            }
            shardsToUpload.append(shard)
            pendingHashes[canon] = digest
        }
        let uploadedKeys = Set(shardsToUpload.map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) })

        // Discovery cadence: trigger ListObjects only on first init, after discoveryInterval, or on manual Refresh.
        let discoveryIsFresh: Bool
        if hasKnownBucket, let lastListed = prepared.syncState.lastListedAt {
            let elapsed = now.timeIntervalSince(lastListed)
            discoveryIsFresh = elapsed >= 0 && elapsed < discoveryInterval
        } else {
            discoveryIsFresh = false
        }
        let shouldDiscover = force || !discoveryIsFresh

        let cachedCanonicalKeys = Set(
            prepared.cachedShards.values
                .filter(\.hasAnyUsage)
                .map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) }
        )
        let hintKnownKeys = prepared.syncState.knownRemoteKeys.filter { key in
            !key.isEmpty && !skipCanonicalKeys.contains(key) && !disabledKeys.contains(key)
        }
        var hintETags: [String: String] = [:]
        for (key, etag) in prepared.syncState.remoteETags {
            // Only send If-None-Match when we actually hold the cached shard body locally.
            guard !etag.isEmpty,
                  !skipCanonicalKeys.contains(key),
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

        return .sync(
            AgyCloudSyncPlan(
                preparedState: prepared,
                shardsToUpload: shardsToUpload,
                skipCanonicalKeys: skipCanonicalKeys,
                hints: hints,
                preferredTarget: prepared.resolvedTarget,
                localCanonKey: localCanonKey,
                disabledKeys: disabledKeys,
                emptySSHKeys: emptySSHKeys,
                retiredLocalKey: retiredLocalKey,
                uploadedKeys: uploadedKeys,
                pendingHashes: pendingHashes,
                allHashes: allHashes
            )
        )
    }

    /// Computes post-initial-sync follow-up actions:
    /// - bucket-switch backfill (upload-only when `didDiscover == true`, discovery+upload otherwise),
    /// - `presentSkippedKeys` self-heal upload-only backfill for externally deleted/recreated buckets,
    /// - retired `deviceName` cleanup (skipping remote delete when `presentSkippedKeys` proves absence).
    public static func planPostSyncFollowUp(
        plan: AgyCloudSyncPlan,
        initialOutcome: AgyCloudSyncOutcome,
        activeShardsForUpload: [AgyUsageShard]
    ) -> AgyPostSyncFollowUpPlan {
        guard case .synced(let initialResult) = initialOutcome else {
            return AgyPostSyncFollowUpPlan(
                bucketSwitched: false,
                backfill: .none,
                retiredKeyCleanup: .none
            )
        }

        let switched = !initialResult.bucket.isEmpty
            && !plan.preparedState.syncState.lastUploadedBucket.isEmpty
            && plan.preparedState.syncState.lastUploadedBucket != initialResult.bucket
        let target: AgyOAuthTarget? = initialResult.project.isEmpty
            ? plan.preferredTarget
            : AgyOAuthTarget(project: initialResult.project, bucket: initialResult.bucket)

        let backfill: AgyCloudBackfillAction
        if switched {
            let missing = activeShardsForUpload.filter {
                !plan.uploadedKeys.contains(AgyUsageShard.canonicalHostKey(for: $0.deviceId))
            }
            if !initialResult.didDiscover {
                backfill = .bucketSwitchDiscoverAndUpload(
                    shards: missing,
                    skipCanonicalKeys: plan.skipCanonicalKeys,
                    hints: AgyCloudSyncHints(
                        knownRemoteKeys: [],
                        knownETags: [:],
                        forceDiscovery: true,
                        allowSkipListObjects: false
                    ),
                    preferredTarget: target
                )
            } else if !missing.isEmpty {
                backfill = .bucketSwitchUploadOnly(
                    shards: missing,
                    skipCanonicalKeys: plan.skipCanonicalKeys,
                    hints: AgyCloudSyncHints(
                        knownRemoteKeys: [],
                        knownETags: [:],
                        forceDiscovery: false,
                        allowSkipListObjects: true
                    ),
                    preferredTarget: target
                )
            } else {
                backfill = .none
            }
        } else if initialResult.didDiscover, let presentSkipped = initialResult.presentSkippedKeys {
            let presentCanon = Set(presentSkipped.map { AgyUsageShard.canonicalHostKey(for: $0) })
            let missingRemote = activeShardsForUpload.filter { shard in
                let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                return !plan.uploadedKeys.contains(canon) && !presentCanon.contains(canon)
            }
            if !missingRemote.isEmpty {
                backfill = .selfHealUploadOnly(
                    shards: missingRemote,
                    skipCanonicalKeys: plan.skipCanonicalKeys,
                    hints: AgyCloudSyncHints(
                        knownRemoteKeys: [],
                        knownETags: [:],
                        forceDiscovery: false,
                        allowSkipListObjects: true
                    ),
                    preferredTarget: target
                )
            } else {
                backfill = .none
            }
        } else {
            backfill = .none
        }

        let retiredCleanup: AgyRetiredKeyCleanupAction
        if switched || plan.retiredLocalKey == nil {
            retiredCleanup = .none
        } else if let retired = plan.retiredLocalKey {
            if initialResult.didDiscover,
               let present = initialResult.presentSkippedKeys,
               !present.contains(where: { AgyUsageShard.canonicalHostKey(for: $0) == retired }) {
                retiredCleanup = .skipAlreadyAbsent
            } else {
                retiredCleanup = .delete(key: retired, preferredTarget: target)
            }
        } else {
            retiredCleanup = .none
        }

        return AgyPostSyncFollowUpPlan(
            bucketSwitched: switched,
            backfill: backfill,
            retiredKeyCleanup: retiredCleanup
        )
    }

    /// Merges the initial sync outcome with an optional backfill outcome into a unified execution result.
    public static func mergeBackfillOutcome(
        plan: AgyCloudSyncPlan,
        initialOutcome: AgyCloudSyncOutcome,
        followUp: AgyPostSyncFollowUpPlan,
        backfillOutcome: AgyCloudSyncOutcome?
    ) -> AgyMergedSyncExecution {
        guard case .synced(var initialResult) = initialOutcome else {
            return AgyMergedSyncExecution(
                outcome: initialOutcome,
                bucketSwitched: false,
                uploadedKeys: plan.uploadedKeys,
                pendingHashes: plan.pendingHashes
            )
        }

        var uploadedKeys = plan.uploadedKeys
        var pendingHashes = plan.pendingHashes
        var effectiveOutcome: AgyCloudSyncOutcome = .synced(initialResult)

        switch followUp.backfill {
        case .none:
            if followUp.bucketSwitched {
                pendingHashes = plan.allHashes
            }

        case .bucketSwitchDiscoverAndUpload(let missing, _, _, _):
            if let backfillOutcome {
                effectiveOutcome = backfillOutcome
                if case .synced = backfillOutcome {
                    pendingHashes = plan.allHashes
                    for shard in missing {
                        uploadedKeys.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceId))
                    }
                }
            }

        case .bucketSwitchUploadOnly(let missing, _, _, _):
            if let backfillOutcome {
                if case .synced(let backfillResult) = backfillOutcome {
                    initialResult.uploaded += backfillResult.uploaded
                    if var present = initialResult.presentSkippedKeys {
                        for shard in missing {
                            present.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceId))
                        }
                        initialResult.presentSkippedKeys = present
                    }
                    effectiveOutcome = .synced(initialResult)
                    pendingHashes = plan.allHashes
                    for shard in missing {
                        uploadedKeys.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceId))
                    }
                } else {
                    effectiveOutcome = backfillOutcome
                }
            }

        case .selfHealUploadOnly(let missingRemote, _, _, _):
            if let backfillOutcome {
                if case .synced(let backfillResult) = backfillOutcome {
                    initialResult.uploaded += backfillResult.uploaded
                    var updatedPresent = initialResult.presentSkippedKeys ?? []
                    for shard in missingRemote {
                        let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                        updatedPresent.insert(canon)
                        uploadedKeys.insert(canon)
                        pendingHashes[canon] = shardDigest(shard)
                    }
                    initialResult.presentSkippedKeys = updatedPresent
                    effectiveOutcome = .synced(initialResult)
                } else {
                    effectiveOutcome = backfillOutcome
                }
            }
        }

        return AgyMergedSyncExecution(
            outcome: effectiveOutcome,
            bucketSwitched: followUp.bucketSwitched,
            uploadedKeys: uploadedKeys,
            pendingHashes: pendingHashes
        )
    }

    /// Convenience reducer overload accepting `plan` and `execution`.
    public static func applyCloudSyncResult(
        plan: AgyCloudSyncPlan,
        execution: AgyMergedSyncExecution,
        activeShardsForUpload: [AgyUsageShard],
        targetHostByKey: [String: String],
        retiredCleanupReached: Bool? = nil,
        completedAt: Date
    ) -> AgyCloudSyncTransition {
        applyCloudSyncResult(
            state: plan.preparedState,
            outcome: execution.outcome,
            localCanonKey: plan.localCanonKey,
            activeShardsForUpload: activeShardsForUpload,
            targetHostByKey: targetHostByKey,
            freshKeys: plan.skipCanonicalKeys,
            disabledKeys: plan.disabledKeys,
            emptySSHKeys: plan.emptySSHKeys,
            retiredLocalKey: plan.retiredLocalKey,
            retiredCleanupReached: retiredCleanupReached,
            bucketSwitched: execution.bucketSwitched,
            uploadedKeys: execution.uploadedKeys,
            pendingHashes: execution.pendingHashes,
            completedAt: completedAt
        )
    }

    /// Pure reducer applying a cloud sync outcome (`synced` or `unavailable`) to `AgySyncCoreState`
    /// and computing status updates and persistence intent.
    public static func applyCloudSyncResult(
        state: AgySyncCoreState,
        outcome: AgyCloudSyncOutcome,
        localCanonKey: String,
        activeShardsForUpload: [AgyUsageShard],
        targetHostByKey: [String: String],
        freshKeys: Set<String>,
        disabledKeys: Set<String>,
        emptySSHKeys: Set<String>,
        retiredLocalKey: String?,
        retiredCleanupReached: Bool?,
        bucketSwitched: Bool,
        uploadedKeys: Set<String>,
        pendingHashes: [String: String],
        completedAt: Date
    ) -> AgyCloudSyncTransition {
        var next = state

        switch outcome {
        case .synced(let result):
            let isNonSSHRelay = result.relay == "local gcloud"
                || result.relay == "Google sign-in"
                || result.relay == "GCP ADC"
            next.preferredRelayHost = isNonSSHRelay ? nil : result.relay
            if !result.project.isEmpty && !result.bucket.isEmpty {
                next.resolvedTarget = AgyOAuthTarget(project: result.project, bucket: result.bucket)
            }

            let previousKnownKeys = next.syncState.knownRemoteKeys
            let previousETags = next.syncState.remoteETags
            let switched = bucketSwitched
                || (!result.bucket.isEmpty
                    && !next.syncState.lastUploadedBucket.isEmpty
                    && next.syncState.lastUploadedBucket != result.bucket)

            let retiredCleanedOrAbsent: Bool
            if retiredLocalKey == nil || switched {
                retiredCleanedOrAbsent = true
            } else if let retired = retiredLocalKey,
                      result.didDiscover,
                      let present = result.presentSkippedKeys,
                      !present.contains(where: { AgyUsageShard.canonicalHostKey(for: $0) == retired }) {
                retiredCleanedOrAbsent = true
            } else {
                retiredCleanedOrAbsent = retiredCleanupReached ?? false
            }

            if switched {
                next.syncState.resetForBucketSwitch(bucket: result.bucket, project: result.project)
                next.cachedShards = next.cachedShards.filter { $0.value.sourceKind != .cloud }
            } else {
                if !result.bucket.isEmpty { next.syncState.lastUploadedBucket = result.bucket }
                if !result.project.isEmpty { next.syncState.lastUploadedProject = result.project }
            }

            for (key, digest) in pendingHashes {
                next.syncState.lastUploadedHashes[key] = digest
                next.syncState.lastUploadedAt[key] = completedAt
            }
            if result.didDiscover {
                next.syncState.lastListedAt = completedAt
            }
            if retiredCleanedOrAbsent {
                if !result.bucket.isEmpty {
                    next.syncState.lastLocalCanonKey = localCanonKey
                }
            } else if let retired = retiredLocalKey {
                next.syncState.lastLocalCanonKey = retired
            }

            let missingCanon = Set(result.missingKeys.map { AgyUsageShard.canonicalHostKey(for: $0) })
            let unchangedCanon = Set(result.unchangedKeys.map { AgyUsageShard.canonicalHostKey(for: $0) })

            // Single-pass prune of deleted (404) or vanished (authoritative discovery) `.cloud` shards.
            var liveDiscovered: Set<String>? = nil
            if result.didDiscover {
                var live = Set(result.knownRemoteKeys.map { AgyUsageShard.canonicalHostKey(for: $0) })
                live.formUnion(unchangedCanon)
                for shard in result.shards {
                    live.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceId))
                }
                liveDiscovered = live
            }
            if !missingCanon.isEmpty || liveDiscovered != nil {
                next.cachedShards = next.cachedShards.filter { key, shard in
                    guard shard.sourceKind == .cloud else { return true }
                    let k1 = AgyUsageShard.canonicalHostKey(for: key)
                    let k2 = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                    if missingCanon.contains(k1) || missingCanon.contains(k2) { return false }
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
                    if let existing = next.cachedShards[sshId], existing.updatedAt > shard.updatedAt {
                        continue
                    }
                    next.cachedShards.removeValue(forKey: shard.deviceId)
                    var adopted = shard
                    adopted.deviceId = sshId
                    adopted.deviceName = sshHost
                    adopted.sourceKind = .ssh
                    next.cachedShards[sshId] = adopted
                    continue
                }
                if let existingKey = next.cachedShards.keys.sorted().first(where: {
                    AgyUsageShard.canonicalHostKey(for: $0) == canon
                }), let existingShard = next.cachedShards[existingKey] {
                    if existingShard.sourceKind != .cloud, existingShard.updatedAt > shard.updatedAt {
                        continue
                    }
                    if existingKey != shard.deviceId {
                        next.cachedShards.removeValue(forKey: existingKey)
                    }
                }
                next.cachedShards[shard.deviceId] = shard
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
                for rawKey in present {
                    let key = AgyUsageShard.canonicalHostKey(for: rawKey)
                    if key != localCanonKey && targetHostByKey[key] != nil {
                        nextKnown.insert(key)
                    }
                }
            }
            nextKnown.remove(localCanonKey)
            if let retired = retiredLocalKey { nextKnown.remove(retired) }
            nextKnown.subtract(disabledKeys)
            nextKnown.subtract(emptySSHKeys)
            nextKnown.subtract(emptyDownloadedKeys)
            nextKnown.subtract(missingCanon)
            nextKnown.remove("")
            next.syncState.knownRemoteKeys = nextKnown.sorted()

            var resultETagsByCanon: [String: String] = [:]
            for rawKey in result.remoteETags.keys.sorted() {
                guard let etag = result.remoteETags[rawKey], !etag.isEmpty else { continue }
                let canon = AgyUsageShard.canonicalHostKey(for: rawKey)
                guard !canon.isEmpty else { continue }
                if resultETagsByCanon[canon] == nil || rawKey == canon {
                    resultETagsByCanon[canon] = etag
                }
            }
            var nextETags: [String: String] = [:]
            for key in next.syncState.knownRemoteKeys {
                if let fresh = resultETagsByCanon[key], !fresh.isEmpty {
                    nextETags[key] = fresh
                } else if !switched,
                          !uploadedKeys.contains(key),
                          let prev = previousETags[key], !prev.isEmpty,
                          unchangedCanon.contains(key) || freshKeys.contains(key) {
                    nextETags[key] = prev
                }
            }
            next.syncState.remoteETags = nextETags

            // Prune stale upload metadata outside currently managed devices.
            var managedUploadKeys = Set(targetHostByKey.keys)
            managedUploadKeys.insert(localCanonKey)
            for shard in activeShardsForUpload {
                managedUploadKeys.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceId))
            }
            next.syncState.lastUploadedHashes = next.syncState.lastUploadedHashes.filter { managedUploadKeys.contains($0.key) }
            next.syncState.lastUploadedAt = next.syncState.lastUploadedAt.filter { managedUploadKeys.contains($0.key) }

            let (totalTerminals, mergedCloudCount) = terminalCounts(in: next.cachedShards)
            let statusText = "Synced via \(result.relay) (\(totalTerminals) terminal\(totalTerminals == 1 ? "" : "s")\(mergedCloudCount > 0 ? ", \(mergedCloudCount) cloud" : ""))"
            return AgyCloudSyncTransition(
                state: next,
                status: AgyCloudSyncStatusUpdate(
                    needsCloudSignIn: false,
                    cloudSyncStatus: statusText,
                    cloudSyncBucket: result.bucket,
                    cloudSyncRelay: result.relay,
                    cloudSyncError: nil,
                    totalTerminals: totalTerminals,
                    mergedCloudCount: mergedCloudCount
                ),
                shouldPersistSyncState: true,
                shouldRemoveSyncStateFile: false
            )

        case .unavailable(let reason):
            next.preferredRelayHost = nil
            next.resolvedTarget = nil
            let (totalTerminals, mergedCloudCount) = terminalCounts(in: next.cachedShards)
            return AgyCloudSyncTransition(
                state: next,
                status: AgyCloudSyncStatusUpdate(
                    needsCloudSignIn: true,
                    cloudSyncStatus: reason,
                    cloudSyncBucket: "",
                    cloudSyncRelay: "",
                    cloudSyncError: nil,
                    totalTerminals: totalTerminals,
                    mergedCloudCount: mergedCloudCount
                ),
                shouldPersistSyncState: false,
                shouldRemoveSyncStateFile: false
            )
        }
    }

    /// Pure reducer for a transport/runtime error during cloud sync (clears preferred relay only).
    public static func applyCloudSyncError(
        state: AgySyncCoreState,
        errorMessage: String
    ) -> AgyCloudSyncTransition {
        var next = state
        next.preferredRelayHost = nil
        let (totalTerminals, mergedCloudCount) = terminalCounts(in: next.cachedShards)
        return AgyCloudSyncTransition(
            state: next,
            status: AgyCloudSyncStatusUpdate(
                needsCloudSignIn: false,
                cloudSyncStatus: "Sync failed",
                cloudSyncBucket: nil,
                cloudSyncRelay: nil,
                cloudSyncError: errorMessage,
                totalTerminals: totalTerminals,
                mergedCloudCount: mergedCloudCount
            ),
            shouldPersistSyncState: false,
            shouldRemoveSyncStateFile: false
        )
    }

    /// Pure reducer when cloud sync is disabled or after cloud cleanup finishes.
    public static func applyCloudSyncDisabled(state: AgySyncCoreState) -> AgyCloudSyncTransition {
        var next = state
        next.cachedShards = next.cachedShards.filter { $0.value.sourceKind != .cloud }
        next.syncState = AgySyncState()
        next.preferredRelayHost = nil
        next.resolvedTarget = nil
        let (totalTerminals, mergedCloudCount) = terminalCounts(in: next.cachedShards)
        return AgyCloudSyncTransition(
            state: next,
            status: AgyCloudSyncStatusUpdate(
                needsCloudSignIn: false,
                cloudSyncStatus: "Off",
                cloudSyncBucket: "",
                cloudSyncRelay: "",
                cloudSyncError: nil,
                totalTerminals: totalTerminals,
                mergedCloudCount: mergedCloudCount
            ),
            shouldPersistSyncState: false,
            shouldRemoveSyncStateFile: true
        )
    }

    // MARK: - Pending Refresh Queue & Cadence Helpers

    public static func enqueueRefresh(
        pending: AgyPendingRefreshState,
        includeRemote: Bool,
        force: Bool
    ) -> AgyPendingRefreshState {
        var next = pending
        if force {
            next.forceLocal = true
            if includeRemote { next.forceRemote = true }
        } else if includeRemote {
            next.includeRemote = true
        }
        return next
    }

    public static func consumePendingRefresh(
        _ pending: AgyPendingRefreshState
    ) -> (next: AgyRefreshRequest?, remaining: AgyPendingRefreshState) {
        if pending.forceLocal || pending.forceRemote {
            return (
                AgyRefreshRequest(includeRemote: pending.forceRemote || pending.includeRemote, force: true),
                AgyPendingRefreshState()
            )
        }
        if pending.includeRemote {
            return (
                AgyRefreshRequest(includeRemote: true, force: false),
                AgyPendingRefreshState()
            )
        }
        return (nil, pending)
    }

    public static func isIntervalElapsed(since previous: Date?, now: Date, interval: TimeInterval) -> Bool {
        guard let previous else { return true }
        let elapsed = now.timeIntervalSince(previous)
        return elapsed < 0 || elapsed >= interval
    }

    // MARK: - Pure Digest, Restoration, Host & Ordering Helpers

    /// Computes a deterministic digest over `deviceName`, `deviceIcon`, and `days` (intentionally excluding
    /// the rolling 48h `hours` window, which is strictly a subset of `days` and otherwise causes phantom hourly writes).
    public static func shardDigest(_ shard: AgyUsageShard) -> String {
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

    /// Reconstructs and sanitizes `AgySyncCoreState` from a decoded persisted `AgySyncState` and cached shards.
    /// Enforces bucket validity, canonical `lastLocalCanonKey`, `lastLocalCanonKey ∉ knownRemoteKeys`,
    /// and `remoteETags.keys ⊆ knownRemoteKeys` with non-empty trimmed values.
    public static func restoreLoadedSyncState(
        _ decoded: AgySyncState,
        existingCachedShards: [String: AgyUsageShard] = [:]
    ) -> AgySyncCoreState {
        let bucket = decoded.lastUploadedBucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = decoded.lastUploadedProject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bucket.isEmpty, AgyGCSSync.isValidBucketName(bucket) else {
            return AgySyncCoreState(
                syncState: AgySyncState(),
                cachedShards: existingCachedShards,
                preferredRelayHost: nil,
                resolvedTarget: nil
            )
        }

        var sanitized = decoded
        sanitized.lastUploadedBucket = bucket
        sanitized.lastUploadedProject = project

        let rawLocal = decoded.lastLocalCanonKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLocal = rawLocal.isEmpty ? "" : AgyUsageShard.canonicalHostKey(for: rawLocal)
        sanitized.lastLocalCanonKey = cleanLocal

        var cleanKnown = Set<String>()
        for rawKey in decoded.knownRemoteKeys {
            let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let canon = AgyUsageShard.canonicalHostKey(for: trimmed)
            guard !canon.isEmpty, canon != cleanLocal else { continue }
            cleanKnown.insert(canon)
        }
        sanitized.knownRemoteKeys = cleanKnown.sorted()

        var cleanETags: [String: String] = [:]
        for rawKey in decoded.remoteETags.keys.sorted() {
            guard let rawVal = decoded.remoteETags[rawKey] else { continue }
            let trimmedKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedVal = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty, !trimmedVal.isEmpty else { continue }
            let canon = AgyUsageShard.canonicalHostKey(for: trimmedKey)
            guard cleanKnown.contains(canon) else { continue }
            if cleanETags[canon] == nil || trimmedKey == canon {
                cleanETags[canon] = trimmedVal
            }
        }
        sanitized.remoteETags = cleanETags

        let target: AgyOAuthTarget? = (!project.isEmpty && !bucket.isEmpty)
            ? AgyOAuthTarget(project: project, bucket: bucket)
            : nil
        return AgySyncCoreState(
            syncState: sanitized,
            cachedShards: existingCachedShards,
            preferredRelayHost: nil,
            resolvedTarget: target
        )
    }

    public static func activeSSHHosts(
        config: AgySyncConfig,
        discovered: [String]
    ) -> (hosts: [String], disabledKeys: Set<String>) {
        let disabledSet = Set(config.disabledSSHHosts)
        let disabledKeys = Set(config.disabledSSHHosts.map { AgyUsageShard.canonicalHostKey(for: $0) })

        var hosts: [String] = []
        var seen = Set<String>()
        for host in discovered + config.extraSSHHosts {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            let canon = AgyUsageShard.canonicalHostKey(for: trimmed)
            guard AgySSHScanner.isValidSSHHost(trimmed),
                  !disabledSet.contains(trimmed),
                  !disabledKeys.contains(canon),
                  seen.insert(trimmed).inserted else { continue }
            hosts.append(trimmed)
        }
        return (hosts, disabledKeys)
    }

    public static func candidateRelayHosts(
        activeHosts: [String],
        preferredRelayHost: String?,
        deprioritized: Set<String> = []
    ) -> [String] {
        var healthy: [String] = []
        var degraded: [String] = []
        for host in activeHosts {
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

    public static func cleanupManagedKeys(
        state: AgySyncCoreState,
        config: AgySyncConfig,
        discovered: [String]
    ) -> Set<String> {
        var managedKeys = Set<String>()
        managedKeys.insert(AgyUsageShard.canonicalHostKey(for: config.effectiveDeviceId))
        if !state.syncState.lastLocalCanonKey.isEmpty {
            managedKeys.insert(state.syncState.lastLocalCanonKey)
        }
        for (_, shard) in state.cachedShards where shard.sourceKind == .local || shard.sourceKind == .ssh {
            managedKeys.insert(AgyUsageShard.canonicalHostKey(for: shard.deviceId))
        }
        for host in discovered + config.extraSSHHosts where AgySSHScanner.isValidSSHHost(host) {
            managedKeys.insert(AgyUsageShard.canonicalHostKey(for: host))
        }
        return managedKeys
    }

    public static func orderedShards(from cachedShards: [String: AgyUsageShard]) -> [AgyUsageShard] {
        cachedShards.values.sorted { a, b in
            if (a.sourceKind == .local) != (b.sourceKind == .local) { return a.sourceKind == .local }
            return a.deviceName.localizedCaseInsensitiveCompare(b.deviceName) == .orderedAscending
        }
    }

    private static func terminalCounts(in cachedShards: [String: AgyUsageShard]) -> (total: Int, cloud: Int) {
        let cloud = cachedShards.values.filter { $0.sourceKind == .cloud && $0.hasAnyUsage }.count
        let total = cachedShards.values.filter { $0.sourceKind == .local || $0.hasAnyUsage }.count
        return (total, cloud)
    }
}

import CryptoKit
import Foundation
@testable import GaugeCore
import Testing

@Suite("AgySyncMachine Property & Differential Verification")
struct AgySyncMachineTests {

    // MARK: - 1. 10,000-Step Seeded Model-Based / Property-Based Verification (20 seeds × 500 steps)

    @Test("20 seeds x 500 randomized steps (10,000 steps) satisfy all 7 hard invariants and SSH/backfill/dirty-restart properties non-vacuously")
    func tenThousandStepModelBasedProperties() throws {
        let seedCount = 20
        let stepsPerSeed = 500
        let totalExpectedSteps = seedCount * stepsPerSeed

        var coverage = SimulationCoverage()
        let startTime = ContinuousClock.now

        for seedIdx in 0..<seedCount {
            let seed = UInt64(0x5A17_C0DE_0000_0001) &+ UInt64(seedIdx) &* 0x9E37_79B9_7F4A_7C15
            var runner = SyncSimulationRunner(seed: seed)
            for step in 0..<stepsPerSeed {
                try runner.executeRandomStep(stepIndex: step, coverage: &coverage)
            }
        }

        let elapsed = ContinuousClock.now - startTime
        #expect(coverage.totalSteps == totalExpectedSteps)

        // Non-vacuity: every randomized event kind must actually fire across the 10,000 steps.
        for kind in SimEventKind.allCases {
            let count = coverage.eventCounts[kind, default: 0]
            #expect(count > 0, "Event kind \(kind.rawValue) never fired (vacuous coverage)")
        }

        // Non-vacuity: every single one of the 7 hard invariants + Round 2 SSH/backfill/sanitization branches must fire.
        #expect(coverage.i1BlockedSyncCount > 0, "I1 never actively blocked a sync")
        #expect(coverage.i2PreservedDuringCleanupCount > 0, "I2 never actively preserved target/key/relay during queued cleanup")
        #expect(coverage.i3CleanDigestSkippedUploadCount > 0, "I3 never skipped a clean digest upload")
        #expect(coverage.i3HoursRollOffZeroUploadCount > 0, "I3 never verified 0-upload on 48h hours roll-off")
        #expect(coverage.i3SelfHealBackfillCount > 0, "I3 never exercised presentSkippedKeys external-wipe self-heal")
        #expect(coverage.i4FastPathZeroListCount > 0, "I4 never exercised 0-ListObjects fast path")
        #expect(coverage.i4ZeroOtherDevicesZeroListCount > 0, "I4 never exercised 0-other-devices 0-ListObjects fast path")
        #expect(coverage.i4CoalescedUploadCount > 0, "I4 never exercised 30m background upload coalescing")
        #expect(coverage.i4ManualDirtyFlushCount > 0, "I4 never exercised manual dirty flush inside 30m window")
        #expect(coverage.i4Bucket404FallbackCount > 0, "I4 never exercised bucket-404 auto-recreate fallback")
        #expect(coverage.i5ClockRollbackUpdatedCount > 0, "I5 never exercised .cloud peer clock rollback cache+ETag update")
        #expect(coverage.i5NotFoundPrunedCount > 0, "I5 never exercised 404 object pruning")
        #expect(coverage.i5NotModifiedCount > 0, "I5 never exercised 304 Not Modified retention")
        #expect(coverage.i5LegacyShardPreservedCount > 0, "I5 never verified legacy shards/ssh-*.json preservation")
        #expect(coverage.i6RenameCleanupScheduledCount > 0, "I6 never scheduled retired key cleanup after rename")
        #expect(coverage.i6RenameSkipAlreadyAbsentCount > 0, "I6 never skipped retired cleanup when presentSkippedKeys proved absence")
        #expect(coverage.i6RenameRetryRetainedCount > 0, "I6 never exercised retiredCleanupReached=false retry retention")
        #expect(coverage.i7RestartZeroListZeroUploadCount > 0, "I7 never verified 0-list/0-upload after JSON round-trip restart")
        #expect(coverage.bucketSwitchUploadOnlyCount > 0, "Never exercised upload-only bucket-switch backfill")
        #expect(coverage.bucketSwitchDiscoverBackfillCount > 0, "Never exercised discover+upload bucket-switch backfill")

        // Round 2 non-vacuity assertions (SSH lifecycle, Finding #1, #2, #3)
        #expect(coverage.sshOnlineUploadTrackedCount > 0, "Never tracked uploaded SSH shard in knownRemoteKeys")
        #expect(coverage.sshPreUploadETagEvictedCount > 0, "Never verified pre-upload ETag eviction for SSH key")
        #expect(coverage.sshCleanETagRetainedCount > 0, "Never verified clean SSH ETag retention while online")
        #expect(coverage.sshEmptyPrunedCount > 0, "Never exercised emptySSHKeys pruning")
        #expect(coverage.sshDisabledPrunedCount > 0, "Never exercised disabledKeys pruning")
        #expect(coverage.sshWalkOffLANFastFetchCount > 0, "Never verified off-LAN immediate 0-ListObjects .cloud fetch for SSH host")
        #expect(coverage.f1RenameSSHCollisionProtectedCount > 0, "Finding #1: never exercised rename collision with active SSH host")
        #expect(coverage.f2BackfillUnavailableCount > 0, "Finding #2: never exercised .unavailable/nil backfill propagation")
        #expect(coverage.f3DirtyRestartSanitizedCount > 0, "Finding #3: never exercised dirty AgySyncState restart sanitization")

        // Sanity bound: 10,000 pure steps should execute very quickly.
        #expect(elapsed < .seconds(30))

        let eventSummary = SimEventKind.allCases
            .map { "\($0.rawValue)=\(coverage.eventCounts[$0, default: 0])" }
            .joined(separator: ", ")
        print("[AgySyncMachine 10k-step] steps=\(coverage.totalSteps) elapsed=\(elapsed) | events: \(eventSummary)")
        print("[AgySyncMachine invariants] I1(blocked)=\(coverage.i1BlockedSyncCount) I2(preserved)=\(coverage.i2PreservedDuringCleanupCount) I3(cleanSkip=\(coverage.i3CleanDigestSkippedUploadCount),hoursRollOff=\(coverage.i3HoursRollOffZeroUploadCount),selfHeal=\(coverage.i3SelfHealBackfillCount)) I4(fast0List=\(coverage.i4FastPathZeroListCount),zeroPeers0List=\(coverage.i4ZeroOtherDevicesZeroListCount),coalesced=\(coverage.i4CoalescedUploadCount),manualFlush=\(coverage.i4ManualDirtyFlushCount),bucket404=\(coverage.i4Bucket404FallbackCount)) I5(rollback=\(coverage.i5ClockRollbackUpdatedCount),404prune=\(coverage.i5NotFoundPrunedCount),304keep=\(coverage.i5NotModifiedCount),legacyKeep=\(coverage.i5LegacyShardPreservedCount)) I6(renameDel=\(coverage.i6RenameCleanupScheduledCount),renameSkipAbsent=\(coverage.i6RenameSkipAlreadyAbsentCount),renameRetry=\(coverage.i6RenameRetryRetainedCount)) I7(restart0List0Up=\(coverage.i7RestartZeroListZeroUploadCount)) switch(upOnly=\(coverage.bucketSwitchUploadOnlyCount),discUp=\(coverage.bucketSwitchDiscoverBackfillCount)) SSH(tracked=\(coverage.sshOnlineUploadTrackedCount),etagEvict=\(coverage.sshPreUploadETagEvictedCount),etagKeep=\(coverage.sshCleanETagRetainedCount),emptyPrune=\(coverage.sshEmptyPrunedCount),disabledPrune=\(coverage.sshDisabledPrunedCount),walkOffLAN=\(coverage.sshWalkOffLANFastFetchCount)) F1(collision=\(coverage.f1RenameSSHCollisionProtectedCount)) F2(unavailBackfill=\(coverage.f2BackfillUnavailableCount)) F3(dirtyRestart=\(coverage.f3DirtyRestartSanitizedCount))")
    }

    // MARK: - 2. Differential Test: AgySyncMachine Trace vs Real AgyUsageTracker + Loopback Mock GCS

    @Test("Differential test: AgySyncMachine predictions match real AgyUsageTracker + loopback mock GCS across init, 304, coalesce, manual flush, rename, and queued cleanup")
    func differentialTestAgainstRealTrackerAndLoopbackGCS() async throws {
        let dir = try makeTempDir(prefix: "agy-fsm-diff")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try await makeTestStore(in: dir)
        defer { Task { await store.close() } }
        let deps = ProviderDeps(store: store)
        try await AgySyncConfig(
            enabled: true,
            deviceName: "Studio Mac",
            autoDiscoverSSH: true,
            cloudSyncEnabled: true
        ).save(to: store)

        let t0 = JSONCoding.parseRFC3339("2026-12-20T08:00:00Z")!
        let clock = DiffTestClock(t0)
        let today = AgyUsageSnapshot.dayString(from: t0)

        let brainDir = dir.appendingPathComponent("brain", isDirectory: true)
        let logDir = brainDir.appendingPathComponent("conv-diff/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let transcriptURL = logDir.appendingPathComponent("transcript.jsonl")

        var transcript = "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":1,\"created_at\":\"2026-12-20T07:55:00Z\",\"input_tokens\":500,\"cache_read_tokens\":100,\"output_tokens\":50}\n"
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let peerShard = AgyUsageShard(
            deviceId: "tokyo-vps",
            deviceName: "Tokyo VPS",
            sourceKind: .cloud,
            updatedAt: t0,
            days: [today: ["claude-sonnet-4-6": AgyTokenCounts(input: 1000, cacheRead: 2000, output: 100, calls: 2)]]
        )
        let peerData = try JSONCoding.encode(peerShard)
        let mockGCS = DifferentialMockGCS(
            activeProjects: ["demo-cloud"],
            existingBuckets: ["demo-cloud-gauge-usage"],
            initialObjects: ["shards/tokyo-vps.json": peerData]
        )
        let server = try await LoopbackHTTPServer.start { req in mockGCS.handle(req) }
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!

        // Use Tier-3 OAuth mode so Phase 6 also verifies resolvedTarget preservation -> 0 extra /v1/projects scans!
        let gcs = AgyGCSSync(
            deps: deps,
            apiBase: baseURL,
            resourceManagerBase: baseURL,
            localGcloud: { throw ProviderError.notConfigured("no local gcloud") },
            oauthProvider: { ("test-bearer-token", "Google sign-in") }
        )

        let slowSSH = LockedValue(false)
        let sshEntered = LockedValue(false)
        let cacheDir = dir.appendingPathComponent("cache", isDirectory: true)
        let stateURL = cacheDir.appendingPathComponent("agy-sync-state.json")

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
            sshDiscover: { ["slow-box"] },
            sshCollect: { host in
                if slowSSH.get() {
                    sshEntered.set(true)
                    try await Task.sleep(for: .milliseconds(120))
                }
                return AgyUsageShard(deviceId: "ssh-\(host)", deviceName: host, sourceKind: .ssh, updatedAt: clock.now(), days: [:])
            }
        )

        // Pure model state mirrored alongside the real tracker.
        var model = AgySyncCoreState()
        let peerETag = "\"\(mockGCS.etag(for: "shards/tokyo-vps.json") ?? "")\""

        func readPersistedSyncState() throws -> AgySyncState {
            try JSONCoding.decode(AgySyncState.self, from: Data(contentsOf: stateURL))
        }

        func localShardFromSnapshot(_ snap: AgyUsageSnapshot) throws -> AgyUsageShard {
            try #require(snap.shards.first(where: { $0.sourceKind == .local }))
        }

        func assertStateParity(_ snap: AgyUsageSnapshot, expectedStatus: AgyCloudSyncStatusUpdate, phase: String) throws {
            let disk = try readPersistedSyncState()
            #expect(disk == model.syncState, "\(phase): disk syncState diverged from AgySyncMachine model")
            #expect(snap.status.cloudSyncStatus == expectedStatus.cloudSyncStatus, "\(phase): cloudSyncStatus diverged")
            #expect(snap.status.cloudSyncBucket == (expectedStatus.cloudSyncBucket ?? snap.status.cloudSyncBucket), "\(phase): bucket diverged")
            #expect(snap.status.cloudSyncRelay == (expectedStatus.cloudSyncRelay ?? snap.status.cloudSyncRelay), "\(phase): relay diverged")
            let realIDs = snap.shards.map(\.deviceId)
            let modelIDs = AgySyncMachine.orderedShards(from: model.cachedShards).map(\.deviceId)
            #expect(realIDs == modelIDs, "\(phase): ordered shards diverged (real=\(realIDs), model=\(modelIDs))")
        }

        // ------------------------------------------------------------------
        // Phase 1: Init (force: false) -> discovery + upload + download peer
        // ------------------------------------------------------------------
        let snap1 = await tracker.refresh(includeRemote: true, force: false)
        let local1 = try localShardFromSnapshot(snap1)
        model.cachedShards[local1.deviceId] = local1

        let dec1 = AgySyncMachine.planCloudSync(
            state: model,
            cleanupQueued: false,
            enabled: true,
            cloudSyncEnabled: true,
            activeShardsForUpload: [local1],
            localCanonKey: "studio-mac",
            emptySSHKeys: ["slow-box"],
            force: false,
            now: t0,
            minUploadInterval: 1800,
            discoveryInterval: 21600
        )
        guard case .sync(let plan1) = dec1 else {
            Issue.record("Phase 1: expected .sync plan")
            return
        }
        #expect(plan1.hints.forceDiscovery == true)
        #expect(plan1.hints.allowSkipListObjects == false)
        #expect(plan1.shardsToUpload.count == 1)
        #expect(mockGCS.projectsListCallCount == 1)
        #expect(mockGCS.listObjectsCallCount == 1)
        #expect(mockGCS.uploadCallCount == 1)
        #expect(mockGCS.downloadCallCount == 1)
        #expect(mockGCS.notModifiedCount == 0)

        let outcome1 = AgyCloudSyncOutcome.synced(AgyCloudSyncResult(
            shards: [peerShard],
            bucket: "demo-cloud-gauge-usage",
            project: "demo-cloud",
            relay: "Google sign-in",
            uploaded: 1,
            didDiscover: true,
            knownRemoteKeys: ["tokyo-vps"],
            remoteETags: ["tokyo-vps": peerETag],
            unchangedKeys: [],
            missingKeys: [],
            presentSkippedKeys: ["studio-mac"]
        ))
        let follow1 = AgySyncMachine.planPostSyncFollowUp(plan: plan1, initialOutcome: outcome1, activeShardsForUpload: [local1])
        #expect(follow1.backfill == .none)
        #expect(follow1.retiredKeyCleanup == .none)
        let exec1 = AgySyncMachine.mergeBackfillOutcome(plan: plan1, initialOutcome: outcome1, followUp: follow1, backfillOutcome: nil)
        let trans1 = AgySyncMachine.applyCloudSyncResult(
            plan: plan1,
            execution: exec1,
            activeShardsForUpload: [local1],
            targetHostByKey: ["slow-box": "slow-box"],
            completedAt: t0
        )
        model = trans1.state
        try assertStateParity(snap1, expectedStatus: trans1.status, phase: "Phase 1 (init)")

        // ------------------------------------------------------------------
        // Phase 2: 304 Fast Path (+15m, clean digest, inside 6h discovery)
        // ------------------------------------------------------------------
        clock.advance(by: 900)
        let t2 = clock.now()
        let listsBefore2 = mockGCS.listObjectsCallCount
        let uploadsBefore2 = mockGCS.uploadCallCount
        let notModBefore2 = mockGCS.notModifiedCount

        let snap2 = await tracker.refreshIfStale()
        let local2 = try localShardFromSnapshot(snap2)
        model.cachedShards[local2.deviceId] = local2

        let dec2 = AgySyncMachine.planCloudSync(
            state: model,
            cleanupQueued: false,
            enabled: true,
            cloudSyncEnabled: true,
            activeShardsForUpload: [local2],
            localCanonKey: "studio-mac",
            emptySSHKeys: ["slow-box"],
            force: false,
            now: t2,
            minUploadInterval: 1800,
            discoveryInterval: 21600
        )
        guard case .sync(let plan2) = dec2 else {
            Issue.record("Phase 2: expected .sync plan")
            return
        }
        #expect(plan2.hints.forceDiscovery == false)
        #expect(plan2.hints.allowSkipListObjects == true)
        #expect(plan2.shardsToUpload.isEmpty)
        #expect(plan2.hints.knownRemoteKeys == ["tokyo-vps"])
        #expect(plan2.hints.knownETags["tokyo-vps"] == peerETag)
        #expect(mockGCS.listObjectsCallCount == listsBefore2)
        #expect(mockGCS.uploadCallCount == uploadsBefore2)
        #expect(mockGCS.notModifiedCount == notModBefore2 + 1)

        let outcome2 = AgyCloudSyncOutcome.synced(AgyCloudSyncResult(
            shards: [],
            bucket: "demo-cloud-gauge-usage",
            project: "demo-cloud",
            relay: "Google sign-in",
            uploaded: 0,
            didDiscover: false,
            knownRemoteKeys: ["tokyo-vps"],
            remoteETags: ["tokyo-vps": peerETag],
            unchangedKeys: ["tokyo-vps"],
            missingKeys: [],
            presentSkippedKeys: nil
        ))
        let follow2 = AgySyncMachine.planPostSyncFollowUp(plan: plan2, initialOutcome: outcome2, activeShardsForUpload: [local2])
        #expect(follow2.backfill == .none)
        let exec2 = AgySyncMachine.mergeBackfillOutcome(plan: plan2, initialOutcome: outcome2, followUp: follow2, backfillOutcome: nil)
        let trans2 = AgySyncMachine.applyCloudSyncResult(
            plan: plan2,
            execution: exec2,
            activeShardsForUpload: [local2],
            targetHostByKey: ["slow-box": "slow-box"],
            completedAt: t2
        )
        model = trans2.state
        try assertStateParity(snap2, expectedStatus: trans2.status, phase: "Phase 2 (304 fast path)")

        // ------------------------------------------------------------------
        // Phase 3: Dirty Coalesce (+25m from t0, dirty local usage inside 30m)
        // ------------------------------------------------------------------
        clock.advance(by: 600)
        let t3 = clock.now()
        transcript += "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":2,\"created_at\":\"2026-12-20T08:20:00Z\",\"input_tokens\":700,\"cache_read_tokens\":200,\"output_tokens\":100}\n"
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let listsBefore3 = mockGCS.listObjectsCallCount
        let uploadsBefore3 = mockGCS.uploadCallCount
        let notModBefore3 = mockGCS.notModifiedCount

        let snap3 = await tracker.refreshIfStale()
        let local3 = try localShardFromSnapshot(snap3)
        model.cachedShards[local3.deviceId] = local3

        let dec3 = AgySyncMachine.planCloudSync(
            state: model,
            cleanupQueued: false,
            enabled: true,
            cloudSyncEnabled: true,
            activeShardsForUpload: [local3],
            localCanonKey: "studio-mac",
            emptySSHKeys: ["slow-box"],
            force: false,
            now: t3,
            minUploadInterval: 1800,
            discoveryInterval: 21600
        )
        guard case .sync(let plan3) = dec3 else {
            Issue.record("Phase 3: expected .sync plan")
            return
        }
        #expect(AgySyncMachine.shardDigest(local3) != model.syncState.lastUploadedHashes["studio-mac"])
        #expect(plan3.shardsToUpload.isEmpty)
        #expect(plan3.hints.allowSkipListObjects == true)
        #expect(mockGCS.listObjectsCallCount == listsBefore3)
        #expect(mockGCS.uploadCallCount == uploadsBefore3)
        #expect(mockGCS.notModifiedCount == notModBefore3 + 1)

        let exec3 = AgySyncMachine.mergeBackfillOutcome(
            plan: plan3,
            initialOutcome: outcome2,
            followUp: AgySyncMachine.planPostSyncFollowUp(plan: plan3, initialOutcome: outcome2, activeShardsForUpload: [local3]),
            backfillOutcome: nil
        )
        let trans3 = AgySyncMachine.applyCloudSyncResult(
            plan: plan3,
            execution: exec3,
            activeShardsForUpload: [local3],
            targetHostByKey: ["slow-box": "slow-box"],
            completedAt: t3
        )
        model = trans3.state
        try assertStateParity(snap3, expectedStatus: trans3.status, phase: "Phase 3 (dirty coalesce)")

        // ------------------------------------------------------------------
        // Phase 4: Manual Flush (+27m from t0, force: true flushes dirty shard)
        // ------------------------------------------------------------------
        clock.advance(by: 120)
        let t4 = clock.now()
        let listsBefore4 = mockGCS.listObjectsCallCount
        let uploadsBefore4 = mockGCS.uploadCallCount

        let snap4 = await tracker.refresh(includeRemote: true, force: true)
        let local4 = try localShardFromSnapshot(snap4)
        model.cachedShards[local4.deviceId] = local4

        let dec4 = AgySyncMachine.planCloudSync(
            state: model,
            cleanupQueued: false,
            enabled: true,
            cloudSyncEnabled: true,
            activeShardsForUpload: [local4],
            localCanonKey: "studio-mac",
            emptySSHKeys: ["slow-box"],
            force: true,
            now: t4,
            minUploadInterval: 1800,
            discoveryInterval: 21600
        )
        guard case .sync(let plan4) = dec4 else {
            Issue.record("Phase 4: expected .sync plan")
            return
        }
        #expect(plan4.hints.forceDiscovery == true)
        #expect(plan4.shardsToUpload.count == 1)
        #expect(mockGCS.listObjectsCallCount == listsBefore4 + 1)
        #expect(mockGCS.uploadCallCount == uploadsBefore4 + 1)

        let outcome4 = AgyCloudSyncOutcome.synced(AgyCloudSyncResult(
            shards: [],
            bucket: "demo-cloud-gauge-usage",
            project: "demo-cloud",
            relay: "Google sign-in",
            uploaded: 1,
            didDiscover: true,
            knownRemoteKeys: ["tokyo-vps"],
            remoteETags: ["tokyo-vps": peerETag],
            unchangedKeys: ["tokyo-vps"],
            missingKeys: [],
            presentSkippedKeys: ["studio-mac"]
        ))
        let follow4 = AgySyncMachine.planPostSyncFollowUp(plan: plan4, initialOutcome: outcome4, activeShardsForUpload: [local4])
        #expect(follow4.backfill == .none)
        let exec4 = AgySyncMachine.mergeBackfillOutcome(plan: plan4, initialOutcome: outcome4, followUp: follow4, backfillOutcome: nil)
        let trans4 = AgySyncMachine.applyCloudSyncResult(
            plan: plan4,
            execution: exec4,
            activeShardsForUpload: [local4],
            targetHostByKey: ["slow-box": "slow-box"],
            completedAt: t4
        )
        model = trans4.state
        try assertStateParity(snap4, expectedStatus: trans4.status, phase: "Phase 4 (manual flush)")

        // ------------------------------------------------------------------
        // Phase 5: Rename ("Studio Mac" -> "Work Mac", force: true)
        // ------------------------------------------------------------------
        clock.advance(by: 180)
        let t5 = clock.now()
        try await AgySyncConfig(
            enabled: true,
            deviceName: "Work Mac",
            autoDiscoverSSH: true,
            cloudSyncEnabled: true
        ).save(to: store)

        let uploadsBefore5 = mockGCS.uploadCallCount
        let deletesBefore5 = mockGCS.deleteObjectCallCount
        let snap5 = await tracker.refresh(includeRemote: true, force: true)
        let local5 = try localShardFromSnapshot(snap5)
        model.cachedShards = model.cachedShards.filter { $0.value.sourceKind != .local }
        model.cachedShards[local5.deviceId] = local5

        let dec5 = AgySyncMachine.planCloudSync(
            state: model,
            cleanupQueued: false,
            enabled: true,
            cloudSyncEnabled: true,
            activeShardsForUpload: [local5],
            localCanonKey: "work-mac",
            emptySSHKeys: ["slow-box"],
            force: true,
            now: t5,
            minUploadInterval: 1800,
            discoveryInterval: 21600
        )
        guard case .sync(let plan5) = dec5 else {
            Issue.record("Phase 5: expected .sync plan")
            return
        }
        #expect(plan5.retiredLocalKey == "studio-mac")
        #expect(plan5.skipCanonicalKeys.contains("studio-mac"))
        #expect(plan5.skipCanonicalKeys.contains("work-mac"))
        #expect(plan5.shardsToUpload.count == 1)

        let outcome5 = AgyCloudSyncOutcome.synced(AgyCloudSyncResult(
            shards: [],
            bucket: "demo-cloud-gauge-usage",
            project: "demo-cloud",
            relay: "Google sign-in",
            uploaded: 1,
            didDiscover: true,
            knownRemoteKeys: ["tokyo-vps"],
            remoteETags: ["tokyo-vps": peerETag],
            unchangedKeys: ["tokyo-vps"],
            missingKeys: [],
            presentSkippedKeys: ["studio-mac", "work-mac"]
        ))
        let follow5 = AgySyncMachine.planPostSyncFollowUp(plan: plan5, initialOutcome: outcome5, activeShardsForUpload: [local5])
        #expect(follow5.retiredKeyCleanup == .delete(key: "studio-mac", preferredTarget: AgyOAuthTarget(project: "demo-cloud", bucket: "demo-cloud-gauge-usage")))

        let exec5 = AgySyncMachine.mergeBackfillOutcome(plan: plan5, initialOutcome: outcome5, followUp: follow5, backfillOutcome: nil)
        let trans5 = AgySyncMachine.applyCloudSyncResult(
            plan: plan5,
            execution: exec5,
            activeShardsForUpload: [local5],
            targetHostByKey: ["slow-box": "slow-box"],
            retiredCleanupReached: true,
            completedAt: t5
        )
        model = trans5.state

        #expect(mockGCS.uploadCallCount == uploadsBefore5 + 1)
        #expect(mockGCS.deleteObjectCallCount == deletesBefore5 + 1)
        #expect(mockGCS.object(named: "shards/work-mac.json") != nil)
        #expect(mockGCS.object(named: "shards/studio-mac.json") == nil)
        #expect(mockGCS.object(named: "shards/tokyo-vps.json") != nil)
        #expect(!snap5.shards.contains(where: { $0.deviceId == "studio-mac" }))
        try assertStateParity(snap5, expectedStatus: trans5.status, phase: "Phase 5 (rename)")

        // ------------------------------------------------------------------
        // Phase 6: Queued Cleanup During Slow SSH (preserves resolvedTarget, 0 post-disable uploads, 0 extra /v1/projects)
        // ------------------------------------------------------------------
        clock.advance(by: 120)
        transcript += "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"step_index\":3,\"created_at\":\"2026-12-20T08:31:00Z\",\"input_tokens\":900,\"cache_read_tokens\":0,\"output_tokens\":120}\n"
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let uploadsBefore6 = mockGCS.uploadCallCount
        let projectsBefore6 = mockGCS.projectsListCallCount

        let exitDec = AgySyncMachine.decidePostSSHExit(
            cleanupQueued: true,
            latestEnabled: true,
            latestCloudSyncEnabled: false
        )
        #expect(exitDec == .skipPreserveState)
        let dec6 = AgySyncMachine.planCloudSync(
            state: model,
            cleanupQueued: true,
            enabled: true,
            cloudSyncEnabled: false,
            activeShardsForUpload: [local5],
            localCanonKey: "work-mac",
            emptySSHKeys: ["slow-box"],
            force: true,
            now: clock.now(),
            minUploadInterval: 1800,
            discoveryInterval: 21600
        )
        #expect(dec6 == .skip(clearState: false))
        #expect(model.resolvedTarget == AgyOAuthTarget(project: "demo-cloud", bucket: "demo-cloud-gauge-usage"))
        #expect(model.syncState.lastLocalCanonKey == "work-mac")
        let managedKeys = AgySyncMachine.cleanupManagedKeys(
            state: model,
            config: AgySyncConfig(enabled: true, deviceName: "Work Mac", autoDiscoverSSH: true, cloudSyncEnabled: false),
            discovered: ["slow-box"]
        )
        #expect(managedKeys.contains("work-mac"))
        #expect(managedKeys.contains("slow-box"))

        slowSSH.set(true)
        let raceRefresh = Task { await tracker.refresh(includeRemote: true, force: true) }
        for _ in 0..<80 where !sshEntered.get() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sshEntered.get())
        try await AgySyncConfig(
            enabled: true,
            deviceName: "Work Mac",
            autoDiscoverSSH: true,
            cloudSyncEnabled: false
        ).save(to: store)
        let cleanupCall = Task { await tracker.disableCloudSyncAndCleanup() }
        _ = await raceRefresh.value
        let cleanupRes = await cleanupCall.value

        let disabledTrans = AgySyncMachine.applyCloudSyncDisabled(state: model)
        model = disabledTrans.state
        let finalSnap = await tracker.currentSnapshot()

        #expect(mockGCS.uploadCallCount == uploadsBefore6, "Phase 6: must emit 0 post-disable uploads")
        #expect(mockGCS.projectsListCallCount == projectsBefore6, "Phase 6: preserved resolvedTarget must require 0 extra /v1/projects scans")
        #expect(cleanupRes.remoteReached)
        #expect(cleanupRes.deletedObjects == 1)
        #expect(!cleanupRes.deletedBucket)
        #expect(mockGCS.object(named: "shards/work-mac.json") == nil)
        #expect(mockGCS.object(named: "shards/tokyo-vps.json") != nil)
        #expect(!FileManager.default.fileExists(atPath: stateURL.path))
        #expect(disabledTrans.shouldRemoveSyncStateFile)
        #expect(finalSnap.status.cloudSyncStatus == disabledTrans.status.cloudSyncStatus)
        #expect(finalSnap.status.cloudSyncStatus == "Off")
        #expect(!finalSnap.shards.contains(where: { $0.sourceKind == .cloud }))
        #expect(finalSnap.shards.map(\.deviceId) == AgySyncMachine.orderedShards(from: model.cachedShards).map(\.deviceId))
    }

    // MARK: - 3. Focused Pure Helper & Round 2 Regression Coverage (Findings #1, #2, #3)

    @Test("Pure AgySyncMachine helpers & Round 2 regressions: queue, relays, rename+SSH collision (F1), backfill .unavailable/nil (F2), dirty restoreLoadedSyncState (F3)")
    func pureMachineHelpersAndRound2Regressions() {
        let now = Date(timeIntervalSince1970: 1_797_753_600)

        // Pending refresh queue transitions
        var pending = AgyPendingRefreshState()
        #expect(pending.isEmpty)
        pending = AgySyncMachine.enqueueRefresh(pending: pending, includeRemote: true, force: false)
        #expect(!pending.isEmpty)
        let c1 = AgySyncMachine.consumePendingRefresh(pending)
        #expect(c1.next == AgyRefreshRequest(includeRemote: true, force: false))
        #expect(c1.remaining.isEmpty)

        var merged = AgyPendingRefreshState()
        merged = AgySyncMachine.enqueueRefresh(pending: merged, includeRemote: false, force: true)
        merged = AgySyncMachine.enqueueRefresh(pending: merged, includeRemote: true, force: false)
        let c2 = AgySyncMachine.consumePendingRefresh(merged)
        #expect(c2.next == AgyRefreshRequest(includeRemote: true, force: true))
        #expect(c2.remaining.isEmpty)
        #expect(AgySyncMachine.consumePendingRefresh(c2.remaining).next == nil)

        // Candidate relay host ordering (healthy preferred first, degraded last)
        let orderedRelays = AgySyncMachine.candidateRelayHosts(
            activeHosts: ["host-a", "host-b", "host-c"],
            preferredRelayHost: "host-c",
            deprioritized: ["host-a"]
        )
        #expect(orderedRelays == ["host-c", "host-b", "host-a"])

        // Error & unavailable transitions
        let baseState = AgySyncCoreState(
            syncState: AgySyncState(
                lastUploadedBucket: "proj-a-gauge-usage",
                lastUploadedProject: "proj-a",
                lastLocalCanonKey: "studio-mac"
            ),
            cachedShards: [:],
            preferredRelayHost: "host-c",
            resolvedTarget: AgyOAuthTarget(project: "proj-a", bucket: "proj-a-gauge-usage")
        )
        let errTrans = AgySyncMachine.applyCloudSyncError(state: baseState, errorMessage: "timeout")
        #expect(errTrans.state.preferredRelayHost == nil)
        #expect(errTrans.state.resolvedTarget == baseState.resolvedTarget)
        #expect(errTrans.status.cloudSyncStatus == "Sync failed")
        #expect(errTrans.status.cloudSyncError == "timeout")
        #expect(!errTrans.shouldPersistSyncState)

        let unavailTrans = AgySyncMachine.applyCloudSyncResult(
            state: baseState,
            outcome: .unavailable(reason: "Sign in or use a LAN gcloud host"),
            localCanonKey: "studio-mac",
            activeShardsForUpload: [],
            targetHostByKey: [:],
            freshKeys: ["studio-mac"],
            disabledKeys: [],
            emptySSHKeys: [],
            retiredLocalKey: nil,
            retiredCleanupReached: nil,
            bucketSwitched: false,
            uploadedKeys: [],
            pendingHashes: [:],
            completedAt: now
        )
        #expect(unavailTrans.state.preferredRelayHost == nil)
        #expect(unavailTrans.state.resolvedTarget == nil)
        #expect(unavailTrans.status.needsCloudSignIn)

        // Retired local key cleanup failure retains old lastLocalCanonKey so next tick retries deletion
        let renamedShard = AgyUsageShard(
            deviceId: "work-mac",
            deviceName: "Work Mac",
            sourceKind: .local,
            updatedAt: now,
            days: ["2026-12-20": ["gemini-4-neon": AgyTokenCounts(input: 100, output: 20, calls: 1)]]
        )
        let retryDec = AgySyncMachine.planCloudSync(
            state: baseState,
            cleanupQueued: false,
            enabled: true,
            cloudSyncEnabled: true,
            activeShardsForUpload: [renamedShard],
            localCanonKey: "work-mac",
            force: true,
            now: now
        )
        guard case .sync(let retryPlan) = retryDec else {
            Issue.record("expected .sync plan for rename retry")
            return
        }
        let outcome = AgyCloudSyncOutcome.synced(AgyCloudSyncResult(
            shards: [],
            bucket: "proj-a-gauge-usage",
            project: "proj-a",
            relay: "local gcloud",
            uploaded: 1,
            didDiscover: true,
            knownRemoteKeys: [],
            remoteETags: [:],
            unchangedKeys: [],
            missingKeys: [],
            presentSkippedKeys: ["studio-mac", "work-mac"]
        ))
        let follow = AgySyncMachine.planPostSyncFollowUp(plan: retryPlan, initialOutcome: outcome, activeShardsForUpload: [renamedShard])
        #expect(follow.retiredKeyCleanup == .delete(key: "studio-mac", preferredTarget: AgyOAuthTarget(project: "proj-a", bucket: "proj-a-gauge-usage")))
        let exec = AgySyncMachine.mergeBackfillOutcome(plan: retryPlan, initialOutcome: outcome, followUp: follow, backfillOutcome: nil)
        let failedCleanupTrans = AgySyncMachine.applyCloudSyncResult(
            plan: retryPlan,
            execution: exec,
            activeShardsForUpload: [renamedShard],
            targetHostByKey: [:],
            retiredCleanupReached: false,
            completedAt: now
        )
        #expect(failedCleanupTrans.state.syncState.lastLocalCanonKey == "studio-mac")

        // ------------------------------------------------------------------
        // Finding #1: Rename collision with active SSH shard vs empty SSH shard
        // ------------------------------------------------------------------
        let sshNasShard = AgyUsageShard(
            deviceId: "ssh-nas-dev",
            deviceName: "nas-dev",
            sourceKind: .ssh,
            updatedAt: now,
            days: ["2026-12-20": ["claude-sonnet-4-6": AgyTokenCounts(input: 500, output: 100, calls: 2)]]
        )
        let localStudioShard = AgyUsageShard(
            deviceId: "studio-mac",
            deviceName: "Studio Mac",
            sourceKind: .local,
            updatedAt: now,
            days: ["2026-12-20": ["gemini-4-neon": AgyTokenCounts(input: 300, output: 50, calls: 1)]]
        )
        let collisionState = AgySyncCoreState(
            syncState: AgySyncState(
                lastUploadedHashes: ["nas-dev": "old-digest"],
                lastUploadedAt: ["nas-dev": now.addingTimeInterval(-3600)],
                lastUploadedBucket: "proj-a-gauge-usage",
                lastUploadedProject: "proj-a",
                lastLocalCanonKey: "nas-dev",
                lastListedAt: now.addingTimeInterval(-600)
            ),
            cachedShards: ["studio-mac": localStudioShard, "ssh-nas-dev": sshNasShard],
            resolvedTarget: AgyOAuthTarget(project: "proj-a", bucket: "proj-a-gauge-usage")
        )

        // F1a: Active SSH shard occupies "nas-dev" -> MUST NOT mark "nas-dev" as retiredLocalKey or delete it!
        let f1aDec = AgySyncMachine.planCloudSync(
            state: collisionState,
            cleanupQueued: false,
            enabled: true,
            cloudSyncEnabled: true,
            activeShardsForUpload: [localStudioShard, sshNasShard],
            localCanonKey: "studio-mac",
            force: true,
            now: now
        )
        guard case .sync(let f1aPlan) = f1aDec else {
            Issue.record("F1a: expected .sync plan")
            return
        }
        #expect(f1aPlan.retiredLocalKey == nil)
        #expect(f1aPlan.uploadedKeys.contains("nas-dev"))
        #expect(f1aPlan.uploadedKeys.contains("studio-mac"))
        let f1aOutcome = AgyCloudSyncOutcome.synced(AgyCloudSyncResult(
            shards: [],
            bucket: "proj-a-gauge-usage",
            project: "proj-a",
            relay: "local gcloud",
            uploaded: 2,
            didDiscover: true,
            knownRemoteKeys: [],
            remoteETags: [:],
            unchangedKeys: [],
            missingKeys: [],
            presentSkippedKeys: ["nas-dev", "studio-mac"]
        ))
        let f1aFollow = AgySyncMachine.planPostSyncFollowUp(
            plan: f1aPlan,
            initialOutcome: f1aOutcome,
            activeShardsForUpload: [localStudioShard, sshNasShard]
        )
        #expect(f1aFollow.retiredKeyCleanup == .none)
        let f1aExec = AgySyncMachine.mergeBackfillOutcome(plan: f1aPlan, initialOutcome: f1aOutcome, followUp: f1aFollow, backfillOutcome: nil)
        let f1aTrans = AgySyncMachine.applyCloudSyncResult(
            plan: f1aPlan,
            execution: f1aExec,
            activeShardsForUpload: [localStudioShard, sshNasShard],
            targetHostByKey: ["nas-dev": "nas-dev"],
            completedAt: now
        )
        #expect(f1aTrans.state.syncState.knownRemoteKeys.contains("nas-dev"))
        #expect(f1aTrans.state.syncState.lastLocalCanonKey == "studio-mac")

        // F1b: SSH host "nas-dev" has 0 usage (emptySSHKeys) -> stale pre-rename Mac shard MUST still be retired & deleted!
        let f1bDec = AgySyncMachine.planCloudSync(
            state: collisionState,
            cleanupQueued: false,
            enabled: true,
            cloudSyncEnabled: true,
            activeShardsForUpload: [localStudioShard],
            localCanonKey: "studio-mac",
            emptySSHKeys: ["nas-dev"],
            force: true,
            now: now
        )
        guard case .sync(let f1bPlan) = f1bDec else {
            Issue.record("F1b: expected .sync plan")
            return
        }
        #expect(f1bPlan.retiredLocalKey == "nas-dev")
        let f1bFollow = AgySyncMachine.planPostSyncFollowUp(
            plan: f1bPlan,
            initialOutcome: f1aOutcome,
            activeShardsForUpload: [localStudioShard]
        )
        #expect(f1bFollow.retiredKeyCleanup == .delete(key: "nas-dev", preferredTarget: AgyOAuthTarget(project: "proj-a", bucket: "proj-a-gauge-usage")))

        // ------------------------------------------------------------------
        // Finding #2: mergeBackfillOutcome propagates .unavailable and never falsely promotes on .unavailable/nil
        // ------------------------------------------------------------------
        let cleanDigest = AgySyncMachine.shardDigest(localStudioShard)
        let f2BaseState = AgySyncCoreState(
            syncState: AgySyncState(
                lastUploadedHashes: ["studio-mac": cleanDigest],
                lastUploadedAt: ["studio-mac": now.addingTimeInterval(-300)],
                lastUploadedBucket: "proj-a-gauge-usage",
                lastUploadedProject: "proj-a",
                lastLocalCanonKey: "studio-mac",
                lastListedAt: now.addingTimeInterval(-300)
            ),
            cachedShards: ["studio-mac": localStudioShard],
            resolvedTarget: AgyOAuthTarget(project: "proj-a", bucket: "proj-a-gauge-usage")
        )
        guard case .sync(let f2Plan) = AgySyncMachine.planCloudSync(
            state: f2BaseState,
            cleanupQueued: false,
            enabled: true,
            cloudSyncEnabled: true,
            activeShardsForUpload: [localStudioShard],
            localCanonKey: "studio-mac",
            force: true,
            now: now
        ) else {
            Issue.record("F2: expected .sync plan")
            return
        }
        #expect(f2Plan.uploadedKeys.isEmpty)
        #expect(f2Plan.pendingHashes.isEmpty)

        // F2a: selfHealUploadOnly + .unavailable -> propagates .unavailable, does NOT stamp lastListedAt or promote hashes
        let selfHealInit = AgyCloudSyncOutcome.synced(AgyCloudSyncResult(
            shards: [],
            bucket: "proj-a-gauge-usage",
            project: "proj-a",
            relay: "Google sign-in",
            uploaded: 0,
            didDiscover: true,
            knownRemoteKeys: [],
            remoteETags: [:],
            unchangedKeys: [],
            missingKeys: [],
            presentSkippedKeys: [] // externally deleted!
        ))
        let selfHealFollow = AgySyncMachine.planPostSyncFollowUp(plan: f2Plan, initialOutcome: selfHealInit, activeShardsForUpload: [localStudioShard])
        guard case .selfHealUploadOnly = selfHealFollow.backfill else {
            Issue.record("F2a: expected .selfHealUploadOnly")
            return
        }
        let unavail = AgyCloudSyncOutcome.unavailable(reason: "Token expired")
        let selfHealMerged = AgySyncMachine.mergeBackfillOutcome(
            plan: f2Plan,
            initialOutcome: selfHealInit,
            followUp: selfHealFollow,
            backfillOutcome: unavail
        )
        #expect(selfHealMerged.outcome == unavail)
        #expect(selfHealMerged.uploadedKeys.isEmpty)
        #expect(selfHealMerged.pendingHashes.isEmpty)
        let selfHealTrans = AgySyncMachine.applyCloudSyncResult(
            plan: f2Plan,
            execution: selfHealMerged,
            activeShardsForUpload: [localStudioShard],
            targetHostByKey: [:],
            completedAt: now
        )
        #expect(selfHealTrans.status.needsCloudSignIn)
        #expect(!selfHealTrans.shouldPersistSyncState)
        #expect(selfHealTrans.state.syncState.lastListedAt == f2BaseState.syncState.lastListedAt)

        // F2b: bucketSwitchUploadOnly + .unavailable & nil -> no false promotion
        let switchDiscInit = AgyCloudSyncOutcome.synced(AgyCloudSyncResult(
            shards: [],
            bucket: "proj-b-gauge-usage",
            project: "proj-b",
            relay: "local gcloud",
            uploaded: 0,
            didDiscover: true,
            knownRemoteKeys: [],
            remoteETags: [:],
            unchangedKeys: [],
            missingKeys: [],
            presentSkippedKeys: []
        ))
        let switchUpFollow = AgySyncMachine.planPostSyncFollowUp(plan: f2Plan, initialOutcome: switchDiscInit, activeShardsForUpload: [localStudioShard])
        guard case .bucketSwitchUploadOnly = switchUpFollow.backfill else {
            Issue.record("F2b: expected .bucketSwitchUploadOnly")
            return
        }
        let f2bUnavail = AgySyncMachine.mergeBackfillOutcome(plan: f2Plan, initialOutcome: switchDiscInit, followUp: switchUpFollow, backfillOutcome: unavail)
        #expect(f2bUnavail.outcome == unavail)
        #expect(f2bUnavail.uploadedKeys.isEmpty)
        #expect(f2bUnavail.pendingHashes.isEmpty)
        let f2bNil = AgySyncMachine.mergeBackfillOutcome(plan: f2Plan, initialOutcome: switchDiscInit, followUp: switchUpFollow, backfillOutcome: nil)
        #expect(f2bNil.uploadedKeys.isEmpty)
        #expect(f2bNil.pendingHashes.isEmpty)

        // F2c: bucketSwitchDiscoverAndUpload + .unavailable & nil -> no false promotion
        let switchFastInit = AgyCloudSyncOutcome.synced(AgyCloudSyncResult(
            shards: [],
            bucket: "proj-b-gauge-usage",
            project: "proj-b",
            relay: "nas-relay",
            uploaded: 0,
            didDiscover: false,
            knownRemoteKeys: [],
            remoteETags: [:],
            unchangedKeys: [],
            missingKeys: [],
            presentSkippedKeys: nil
        ))
        let switchDiscFollow = AgySyncMachine.planPostSyncFollowUp(plan: f2Plan, initialOutcome: switchFastInit, activeShardsForUpload: [localStudioShard])
        guard case .bucketSwitchDiscoverAndUpload = switchDiscFollow.backfill else {
            Issue.record("F2c: expected .bucketSwitchDiscoverAndUpload")
            return
        }
        let f2cUnavail = AgySyncMachine.mergeBackfillOutcome(plan: f2Plan, initialOutcome: switchFastInit, followUp: switchDiscFollow, backfillOutcome: unavail)
        #expect(f2cUnavail.outcome == unavail)
        #expect(f2cUnavail.uploadedKeys.isEmpty)
        #expect(f2cUnavail.pendingHashes.isEmpty)
        let f2cNil = AgySyncMachine.mergeBackfillOutcome(plan: f2Plan, initialOutcome: switchFastInit, followUp: switchDiscFollow, backfillOutcome: nil)
        #expect(f2cNil.uploadedKeys.isEmpty)
        #expect(f2cNil.pendingHashes.isEmpty)

        // ------------------------------------------------------------------
        // Finding #3: restoreLoadedSyncState sanitizes dirty in-memory/decoded AgySyncState (preserving I5 & I6)
        // ------------------------------------------------------------------
        let dirtyValid = AgySyncState(
            lastUploadedHashes: ["studio-mac": "abc"],
            lastUploadedAt: ["studio-mac": now],
            lastUploadedBucket: " proj-a-gauge-usage ",
            lastUploadedProject: " proj-a ",
            lastLocalCanonKey: " SSH-Studio-Mac ",
            lastListedAt: now,
            knownRemoteKeys: ["ssh-tokyo", "tokyo", "studio-mac", "", "beta", "SSH-Studio-Mac"],
            remoteETags: [
                "ssh-tokyo": " \"e1\" ",
                "orphan-peer": "\"e2\"",
                "beta": "   ",
                "studio-mac": "\"e3\"",
            ]
        )
        let restoredValid = AgySyncMachine.restoreLoadedSyncState(dirtyValid)
        #expect(restoredValid.syncState.lastUploadedBucket == "proj-a-gauge-usage")
        #expect(restoredValid.syncState.lastUploadedProject == "proj-a")
        #expect(restoredValid.syncState.lastLocalCanonKey == "studio-mac")
        #expect(restoredValid.syncState.knownRemoteKeys == ["beta", "tokyo"])
        #expect(restoredValid.syncState.remoteETags == ["tokyo": "\"e1\""])
        #expect(Set(restoredValid.syncState.remoteETags.keys).isSubset(of: Set(restoredValid.syncState.knownRemoteKeys)))
        #expect(!restoredValid.syncState.knownRemoteKeys.contains(restoredValid.syncState.lastLocalCanonKey))
        #expect(restoredValid.resolvedTarget == AgyOAuthTarget(project: "proj-a", bucket: "proj-a-gauge-usage"))

        for badBucket in ["", "   ", "INVALID..BUCKET", "x"] {
            let dirtyBadBucket = AgySyncState(
                lastUploadedHashes: ["studio-mac": "abc"],
                lastUploadedBucket: badBucket,
                lastUploadedProject: "proj-a",
                lastLocalCanonKey: "studio-mac",
                lastListedAt: now,
                knownRemoteKeys: ["tokyo"],
                remoteETags: ["tokyo": "\"e1\""]
            )
            let restoredBad = AgySyncMachine.restoreLoadedSyncState(dirtyBadBucket)
            #expect(restoredBad.syncState == AgySyncState(), "bad bucket '\(badBucket)' must reset syncState")
            #expect(restoredBad.resolvedTarget == nil)
        }
    }
}

// MARK: - Deterministic SplitMix64 PRNG

private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(nextUInt64() % UInt64(upperBound))
    }

    mutating func nextBool(percent: Int) -> Bool {
        nextInt(upperBound: 100) < percent
    }
}

// MARK: - Simulation Events & Coverage Counters

private enum SimEventKind: String, CaseIterable {
    case bgTick
    case manualRefresh
    case localTokensChanged
    case hoursRollOff
    case renameLocalDevice
    case peerUpsert
    case peerClockRollback
    case peerDelete
    case legacyPeerUpsert
    case externalLocalWipe
    case bucketDeleteAndRecreate
    case bucketSwitch
    case disableMidSSH
    case cleanupDone
    case toggleCloudSync
    case restartRoundTrip
    case zeroPeersFastPath
    case advanceTimePast6h
    // Round 2 additions: SSH lifecycle + Findings #1, #2, #3
    case sshModeTransition
    case renameSSHCollision
    case backfillUnavailable
    case dirtyStateRestart
}

private enum SimSSHMode: CaseIterable {
    case onlineWithUsage
    case onlineSSHError
    case onlineEmpty
    case offlineWalkOffLAN
    case disabled
}

private struct SimulationCoverage {
    var totalSteps = 0
    var eventCounts: [SimEventKind: Int] = [:]

    var i1BlockedSyncCount = 0
    var i2PreservedDuringCleanupCount = 0
    var i3CleanDigestSkippedUploadCount = 0
    var i3HoursRollOffZeroUploadCount = 0
    var i3SelfHealBackfillCount = 0
    var i4FastPathZeroListCount = 0
    var i4ZeroOtherDevicesZeroListCount = 0
    var i4CoalescedUploadCount = 0
    var i4ManualDirtyFlushCount = 0
    var i4Bucket404FallbackCount = 0
    var i5ClockRollbackUpdatedCount = 0
    var i5NotFoundPrunedCount = 0
    var i5NotModifiedCount = 0
    var i5LegacyShardPreservedCount = 0
    var i6RenameCleanupScheduledCount = 0
    var i6RenameSkipAlreadyAbsentCount = 0
    var i6RenameRetryRetainedCount = 0
    var i7RestartZeroListZeroUploadCount = 0
    var bucketSwitchUploadOnlyCount = 0
    var bucketSwitchDiscoverBackfillCount = 0

    // Round 2 coverage counters
    var sshOnlineUploadTrackedCount = 0
    var sshPreUploadETagEvictedCount = 0
    var sshCleanETagRetainedCount = 0
    var sshEmptyPrunedCount = 0
    var sshDisabledPrunedCount = 0
    var sshWalkOffLANFastFetchCount = 0
    var f1RenameSSHCollisionProtectedCount = 0
    var f2BackfillUnavailableCount = 0
    var f3DirtyRestartSanitizedCount = 0
}

// MARK: - Simulated Multi-Device GCS World

private struct SimGCSObject {
    var shard: AgyUsageShard
    var etag: String
}

private struct SimGCSBucket {
    var project: String
    var exists: Bool
    var objects: [String: SimGCSObject]
}

private struct SimGCSWorld {
    var buckets: [String: SimGCSBucket]
    var etagCounter: UInt64 = 1

    var listObjectsCount = 0
    var uploadCount = 0
    var get200Count = 0
    var get304Count = 0
    var get404Count = 0
    var bucket404FallbackCount = 0
    var deleteObjectCount = 0
    var deleteBucketCount = 0

    init() {
        buckets = [
            "proj-a-gauge-usage": SimGCSBucket(project: "proj-a", exists: true, objects: [:]),
            "proj-b-gauge-usage": SimGCSBucket(project: "proj-b", exists: true, objects: [:]),
        ]
    }

    mutating func nextETag() -> String {
        defer { etagCounter &+= 1 }
        return "\"etag-\(etagCounter)\""
    }

    mutating func putObject(bucket: String, objectName: String, shard: AgyUsageShard) -> String {
        let etag = nextETag()
        if buckets[bucket] == nil {
            buckets[bucket] = SimGCSBucket(project: "proj-a", exists: true, objects: [:])
        }
        buckets[bucket]!.exists = true
        buckets[bucket]!.objects[objectName] = SimGCSObject(shard: shard, etag: etag)
        return etag
    }

    mutating func deleteObject(bucket: String, objectName: String) -> Bool {
        guard var b = buckets[bucket], b.exists else { return false }
        let removed = b.objects.removeValue(forKey: objectName) != nil
        buckets[bucket] = b
        if removed { deleteObjectCount += 1 }
        return removed
    }

    mutating func deleteBucket(_ bucket: String) {
        if var b = buckets[bucket] {
            b.exists = false
            b.objects.removeAll()
            buckets[bucket] = b
            deleteBucketCount += 1
        }
    }

    func bucketExists(_ bucket: String) -> Bool {
        buckets[bucket]?.exists ?? false
    }

    /// Faithfully models `AgyGCSSync.directSync` (fast-path Class B 304/404/bucket-404 fallback + discovery + legacy ssh-* preservation).
    mutating func executeSync(
        localShards: [AgyUsageShard],
        skipCanonicalKeys: Set<String>,
        preferredTarget: AgyOAuthTarget?,
        hints: AgyCloudSyncHints,
        activeProject: String,
        activeBucket: String,
        relay: String,
        forceFastPathTargetSwitch: Bool = false
    ) -> AgyCloudSyncOutcome {
        let allSkip = skipCanonicalKeys.union(localShards.map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) })

        if hints.allowSkipListObjects && !hints.forceDiscovery {
            let fastTarget: AgyOAuthTarget = forceFastPathTargetSwitch
                ? AgyOAuthTarget(project: activeProject, bucket: activeBucket)
                : (preferredTarget ?? AgyOAuthTarget(project: activeProject, bucket: activeBucket))

            if bucketExists(fastTarget.bucket) {
                var uploaded = 0
                for var shard in localShards {
                    let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                    shard.deviceId = canon
                    _ = putObject(bucket: fastTarget.bucket, objectName: "shards/\(canon).json", shard: shard)
                    uploadCount += 1
                    uploaded += 1
                }

                var downloaded: [AgyUsageShard] = []
                var directKeys: [String] = []
                var updatedETags: [String: String] = [:]
                var unchangedKeys = Set<String>()
                var missingKeys = Set<String>()

                let known = Array(Set(hints.knownRemoteKeys.map { AgyUsageShard.canonicalHostKey(for: $0) })
                    .subtracting(allSkip).filter { !$0.isEmpty }).sorted()

                for key in known {
                    if let obj = buckets[fastTarget.bucket]?.objects["shards/\(key).json"] {
                        if let hintETag = hints.knownETags[key], hintETag == obj.etag {
                            unchangedKeys.insert(key)
                            directKeys.append(key)
                            updatedETags[key] = obj.etag
                            get304Count += 1
                        } else {
                            var remote = obj.shard
                            remote.deviceId = key
                            remote.sourceKind = .cloud
                            downloaded.append(remote)
                            directKeys.append(key)
                            updatedETags[key] = obj.etag
                            get200Count += 1
                        }
                    } else {
                        missingKeys.insert(key)
                        get404Count += 1
                    }
                }

                return .synced(AgyCloudSyncResult(
                    shards: downloaded,
                    bucket: fastTarget.bucket,
                    project: fastTarget.project,
                    relay: relay,
                    uploaded: uploaded,
                    didDiscover: false,
                    knownRemoteKeys: directKeys,
                    remoteETags: updatedETags,
                    unchangedKeys: unchangedKeys,
                    missingKeys: missingKeys,
                    presentSkippedKeys: nil
                ))
            } else {
                bucket404FallbackCount += 1
            }
        }

        // Full discovery path
        let resolvedProject = activeProject
        let resolvedBucket = activeBucket
        if !bucketExists(resolvedBucket) {
            buckets[resolvedBucket] = SimGCSBucket(project: resolvedProject, exists: true, objects: [:])
        }
        listObjectsCount += 1

        var uploaded = 0
        var uploadedKeys = Set<String>()
        for var shard in localShards {
            let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
            shard.deviceId = canon
            _ = putObject(bucket: resolvedBucket, objectName: "shards/\(canon).json", shard: shard)
            uploadCount += 1
            uploaded += 1
            uploadedKeys.insert(canon)
        }

        let items = buckets[resolvedBucket]?.objects ?? [:]
        var presentSkipped = uploadedKeys
        var selected: [String: (objectName: String, isCanonical: Bool, obj: SimGCSObject)] = [:]
        for name in items.keys.sorted() {
            guard name.hasPrefix("shards/"), name.hasSuffix(".json") else { continue }
            let stem = String(name.dropFirst("shards/".count).dropLast(".json".count))
            let canon = AgyUsageShard.canonicalHostKey(for: stem)
            if allSkip.contains(canon) {
                presentSkipped.insert(canon)
                continue
            }
            let isCanonical = (stem == canon)
            if let existing = selected[canon], existing.isCanonical || !isCanonical { continue }
            selected[canon] = (name, isCanonical, items[name]!)
        }

        let activeETags = (preferredTarget == nil || preferredTarget?.bucket == resolvedBucket) ? hints.knownETags : [:]
        var downloaded: [AgyUsageShard] = []
        var directKeys: [String] = []
        var updatedETags: [String: String] = [:]
        var unchangedKeys = Set<String>()
        var seenKeys = Set<String>()

        for canon in selected.keys.sorted() {
            let entry = selected[canon]!
            seenKeys.insert(canon)
            if entry.isCanonical { directKeys.append(canon) }
            updatedETags[canon] = entry.obj.etag
            if let prevETag = activeETags[canon], prevETag == entry.obj.etag {
                unchangedKeys.insert(canon)
                get304Count += 1
            } else {
                var remote = entry.obj.shard
                remote.deviceId = canon
                remote.sourceKind = .cloud
                downloaded.append(remote)
                get200Count += 1
            }
        }

        var missingKeys = Set<String>()
        for prevKey in hints.knownRemoteKeys {
            let canon = AgyUsageShard.canonicalHostKey(for: prevKey)
            if !canon.isEmpty && !allSkip.contains(canon) && !seenKeys.contains(canon) {
                missingKeys.insert(canon)
            }
        }

        return .synced(AgyCloudSyncResult(
            shards: downloaded,
            bucket: resolvedBucket,
            project: resolvedProject,
            relay: relay,
            uploaded: uploaded,
            didDiscover: true,
            knownRemoteKeys: directKeys,
            remoteETags: updatedETags,
            unchangedKeys: unchangedKeys,
            missingKeys: missingKeys,
            presentSkippedKeys: presentSkipped
        ))
    }

    mutating func executeCleanup(
        canonicalKeys: Set<String>,
        preferredTarget: AgyOAuthTarget?,
        activeBucket: String
    ) -> AgyCloudCleanupResult {
        let bucket = preferredTarget?.bucket ?? activeBucket
        guard bucketExists(bucket) else {
            return AgyCloudCleanupResult(remoteReached: true, deletedObjects: 0, deletedBucket: false, bucket: bucket, relay: "local gcloud", message: "Cloud sync off")
        }
        var deleted = 0
        for key in canonicalKeys {
            if deleteObject(bucket: bucket, objectName: "shards/\(key).json") { deleted += 1 }
            if deleteObject(bucket: bucket, objectName: "shards/ssh-\(key).json") { deleted += 1 }
        }
        var removedBucket = false
        if buckets[bucket]?.objects.isEmpty == true {
            deleteBucket(bucket)
            removedBucket = true
        }
        return AgyCloudCleanupResult(
            remoteReached: true,
            deletedObjects: deleted,
            deletedBucket: removedBucket,
            bucket: bucket,
            relay: "local gcloud",
            message: removedBucket ? "Cloud sync off · removed bucket" : "Cloud sync off"
        )
    }
}

// MARK: - 10,000-Step Property Runner

private struct SyncSimulationRunner {
    static let deviceNames = ["Studio Mac", "Work Mac", "Mini M4", "Lab Mac", "Home Mac"]
    static let peerKeys = ["tokyo-vps", "gpu-box", "macbook-air"]
    static let legacyPeerKey = "legacy-box"
    static let sshHost = "dev-linux"
    static let sshShardId = "ssh-dev-linux"
    static let minUploadInterval: TimeInterval = 1800
    static let discoveryInterval: TimeInterval = 21600

    let seed: UInt64
    var rng: SplitMix64
    var world = SimGCSWorld()
    var state = AgySyncCoreState()

    var epochSeconds: Int64 = 1_797_753_600 // 2026-12-20T08:00:00Z
    var enabled = true
    var cloudSyncEnabled = true
    var cleanupQueued = false
    var activeProject = "proj-a"
    var activeBucket = "proj-a-gauge-usage"

    var localDeviceName = "Studio Mac"
    var localTokens: Int64 = 500
    var localHourBucket = "2026-12-20T07"

    // Simulated managed LAN SSH host state
    var sshMode: SimSSHMode = .onlineWithUsage
    var sshTokens: Int64 = 900

    var peerTokenCounter: Int64 = 1000
    var pendingClockRollbackExpectation: [String: (expectedInput: Int64, expectedUpdatedAt: Date, expectedETag: String)] = [:]
    var pendingFastPathBucketSwitch = false

    init(seed: UInt64) {
        self.seed = seed
        self.rng = SplitMix64(seed: seed)
        let shard = currentLocalShard()
        self.state.cachedShards[shard.deviceId] = shard
    }

    var now: Date { Date(timeIntervalSince1970: Double(epochSeconds)) }
    var localDeviceId: String { AgyUsageShard.sanitizeDeviceId(localDeviceName) }
    var localCanonKey: String { AgyUsageShard.canonicalHostKey(for: localDeviceId) }

    func currentLocalShard(hoursOverride: [String: [String: AgyTokenCounts]]? = nil) -> AgyUsageShard {
        let dayCounts = AgyTokenCounts(input: localTokens, cacheRead: 200, output: 100, calls: 2)
        let hours = hoursOverride ?? [localHourBucket: ["gemini-4-neon": dayCounts]]
        return AgyUsageShard(
            deviceId: localDeviceId,
            deviceName: localDeviceName,
            sourceKind: .local,
            deviceIcon: "macmini",
            updatedAt: now,
            days: ["2026-12-20": ["gemini-4-neon": dayCounts]],
            hours: hours
        )
    }

    func currentSSHShard() -> AgyUsageShard {
        let dayCounts = AgyTokenCounts(input: sshTokens, cacheRead: 300, output: 120, calls: 3)
        return AgyUsageShard(
            deviceId: Self.sshShardId,
            deviceName: Self.sshHost,
            sourceKind: .ssh,
            updatedAt: now,
            days: ["2026-12-20": ["claude-sonnet-4-6": dayCounts]]
        )
    }

    /// Mirrors `AgyUsageTracker.performSingleRefresh` local + SSH cache preparation prior to cloud sync.
    mutating func prepareActiveShards(
        hoursOverride: [String: [String: AgyTokenCounts]]? = nil
    ) -> (activeShards: [AgyUsageShard], targetHostByKey: [String: String], disabledKeys: Set<String>, emptySSHKeys: Set<String>) {
        let local = currentLocalShard(hoursOverride: hoursOverride)
        let localCanon = localCanonKey

        state.cachedShards = state.cachedShards.filter { key, existing in
            if existing.sourceKind == .local { return key == local.deviceId }
            if existing.sourceKind == .cloud { return AgyUsageShard.canonicalHostKey(for: key) != localCanon }
            return true
        }
        state.cachedShards[local.deviceId] = local

        var activeShards: [AgyUsageShard] = local.hasAnyUsage ? [local] : []
        var targetHostByKey: [String: String] = [:]
        var disabledKeys = Set<String>()
        var emptySSHKeys = Set<String>()

        switch sshMode {
        case .onlineWithUsage:
            if localCanon != Self.sshHost {
                targetHostByKey[Self.sshHost] = Self.sshHost
                let sshShard = currentSSHShard()
                state.cachedShards = state.cachedShards.filter { k, v in
                    !(v.sourceKind == .cloud && AgyUsageShard.canonicalHostKey(for: k) == Self.sshHost)
                }
                state.cachedShards[sshShard.deviceId] = sshShard
                activeShards.append(sshShard)
            } else {
                state.cachedShards.removeValue(forKey: Self.sshShardId)
            }

        case .onlineSSHError:
            // Host is configured on LAN (stays in targetHostByKey -> preserves lastUploadedHashes),
            // but SSH probe failed transiently so it is NOT in activeShardsForUpload -> cloud sync fetches & adopts it as .ssh!
            if localCanon != Self.sshHost {
                targetHostByKey[Self.sshHost] = Self.sshHost
            }

        case .onlineEmpty:
            if localCanon != Self.sshHost {
                targetHostByKey[Self.sshHost] = Self.sshHost
                emptySSHKeys.insert(Self.sshHost)
                state.cachedShards = state.cachedShards.filter { k, v in
                    !(v.sourceKind == .cloud && AgyUsageShard.canonicalHostKey(for: k) == Self.sshHost)
                }
                state.cachedShards.removeValue(forKey: Self.sshShardId)
            }

        case .offlineWalkOffLAN:
            // Host is no longer reachable over LAN -> prune .ssh shard so cloud sync fetches shards/dev-linux.json as .cloud!
            state.cachedShards.removeValue(forKey: Self.sshShardId)

        case .disabled:
            if localCanon != Self.sshHost {
                disabledKeys.insert(Self.sshHost)
                state.cachedShards = state.cachedShards.filter { k, v in
                    if v.sourceKind == .ssh && k == Self.sshShardId { return false }
                    if v.sourceKind == .cloud && AgyUsageShard.canonicalHostKey(for: k) == Self.sshHost { return false }
                    return true
                }
            }
        }

        return (activeShards, targetHostByKey, disabledKeys, emptySSHKeys)
    }

    mutating func pickEvent(stepIndex: Int) -> SimEventKind {
        if stepIndex == 0 { return .bgTick }
        if cleanupQueued {
            return rng.nextBool(percent: 45) ? .disableMidSSH : .cleanupDone
        }
        if !cloudSyncEnabled {
            return rng.nextBool(percent: 70) ? .toggleCloudSync : .bgTick
        }
        let roll = rng.nextInt(upperBound: 100)
        switch roll {
        case 0..<14: return .bgTick
        case 14..<21: return .manualRefresh
        case 21..<28: return .localTokensChanged
        case 28..<34: return .hoursRollOff
        case 34..<39: return .renameLocalDevice
        case 39..<45: return .peerUpsert
        case 45..<50: return .peerClockRollback
        case 50..<55: return .peerDelete
        case 55..<59: return .legacyPeerUpsert
        case 59..<63: return .externalLocalWipe
        case 63..<67: return .bucketDeleteAndRecreate
        case 67..<71: return .bucketSwitch
        case 71..<75: return .disableMidSSH
        case 75..<78: return .toggleCloudSync
        case 78..<82: return .restartRoundTrip
        case 82..<85: return .zeroPeersFastPath
        case 85..<88: return .advanceTimePast6h
        case 88..<93: return .sshModeTransition
        case 93..<96: return .renameSSHCollision
        case 96..<98: return .backfillUnavailable
        default: return .dirtyStateRestart
        }
    }

    mutating func executeRandomStep(stepIndex: Int, coverage: inout SimulationCoverage) throws {
        let event = pickEvent(stepIndex: stepIndex)
        coverage.totalSteps += 1
        coverage.eventCounts[event, default: 0] += 1

        switch event {
        case .bgTick:
            advanceSmallOrMediumTime()
            let prep = prepareActiveShards()
            runSyncCycle(prep: prep, force: false, event: event, stepIndex: stepIndex, coverage: &coverage)

        case .manualRefresh:
            epochSeconds += Int64(60 + rng.nextInt(upperBound: 300))
            let prep = prepareActiveShards()
            runSyncCycle(prep: prep, force: true, event: event, stepIndex: stepIndex, coverage: &coverage)

        case .localTokensChanged:
            epochSeconds += Int64(120 + rng.nextInt(upperBound: 420))
            localTokens += Int64(100 + rng.nextInt(upperBound: 900))
            let prep = prepareActiveShards()
            let force = rng.nextBool(percent: 30)
            runSyncCycle(prep: prep, force: force, event: event, stepIndex: stepIndex, coverage: &coverage)

        case .hoursRollOff:
            epochSeconds += Int64(120 + rng.nextInt(upperBound: 600))
            let beforeShard = currentLocalShard()
            let prep = prepareActiveShards(hoursOverride: [:])
            let rolledShard = prep.activeShards[0]
            #expect(
                AgySyncMachine.shardDigest(beforeShard) == AgySyncMachine.shardDigest(rolledShard),
                "seed=\(seed) step=\(stepIndex): I3 violated — hours roll-off changed shardDigest"
            )
            let allActiveCleanAndPresent = !cleanupQueued && enabled && cloudSyncEnabled
                && !state.syncState.lastUploadedBucket.isEmpty
                && state.syncState.lastUploadedBucket == activeBucket
                && world.bucketExists(activeBucket)
                && state.syncState.lastLocalCanonKey == localCanonKey
                && prep.activeShards.allSatisfy { s in
                    let c = AgyUsageShard.canonicalHostKey(for: s.deviceId)
                    return state.syncState.lastUploadedHashes[c] == AgySyncMachine.shardDigest(s)
                        && world.buckets[activeBucket]?.objects["shards/\(c).json"] != nil
                }
            let uploadsBefore = world.uploadCount
            let force = rng.nextBool(percent: 40)
            runSyncCycle(prep: prep, force: force, event: event, stepIndex: stepIndex, coverage: &coverage)
            if allActiveCleanAndPresent {
                #expect(
                    world.uploadCount == uploadsBefore,
                    "seed=\(seed) step=\(stepIndex): I3 violated — hours roll-off triggered upload on clean same bucket"
                )
                coverage.i3HoursRollOffZeroUploadCount += 1
            }

        case .renameLocalDevice:
            epochSeconds += Int64(180 + rng.nextInt(upperBound: 600))
            let candidates = Self.deviceNames.filter { $0 != localDeviceName }
            let nextName = candidates[rng.nextInt(upperBound: candidates.count)]
            let oldCanon = localCanonKey
            let forceDiscovery = rng.nextBool(percent: 65)
            if forceDiscovery && rng.nextBool(percent: 40) && world.bucketExists(activeBucket) && oldCanon != Self.sshHost {
                _ = world.deleteObject(bucket: activeBucket, objectName: "shards/\(oldCanon).json")
            }
            localDeviceName = nextName
            let prep = prepareActiveShards()
            let simulateCleanupFailure = rng.nextBool(percent: 25)
            runSyncCycle(
                prep: prep,
                force: forceDiscovery,
                event: event,
                stepIndex: stepIndex,
                simulateRetiredCleanupFailure: simulateCleanupFailure,
                coverage: &coverage
            )

        case .peerUpsert:
            epochSeconds += Int64(120 + rng.nextInt(upperBound: 600))
            let peer = Self.peerKeys[rng.nextInt(upperBound: Self.peerKeys.count)]
            peerTokenCounter += Int64(50 + rng.nextInt(upperBound: 400))
            let peerShard = AgyUsageShard(
                deviceId: peer,
                deviceName: peer,
                sourceKind: .cloud,
                updatedAt: now,
                days: ["2026-12-20": ["claude-sonnet-4-6": AgyTokenCounts(input: peerTokenCounter, output: 50, calls: 2)]]
            )
            _ = world.putObject(bucket: activeBucket, objectName: "shards/\(peer).json", shard: peerShard)
            pendingClockRollbackExpectation.removeValue(forKey: peer)
            let prep = prepareActiveShards()
            runSyncCycle(prep: prep, force: rng.nextBool(percent: 30), event: event, stepIndex: stepIndex, coverage: &coverage)

        case .peerClockRollback:
            epochSeconds += Int64(120 + rng.nextInt(upperBound: 600))
            let peer = state.syncState.knownRemoteKeys.first(where: { Self.peerKeys.contains($0) }) ?? Self.peerKeys[0]
            peerTokenCounter += Int64(77 + rng.nextInt(upperBound: 300))
            let olderDate = Date(timeIntervalSince1970: Double(epochSeconds - 7200))
            let rolledBackShard = AgyUsageShard(
                deviceId: peer,
                deviceName: peer,
                sourceKind: .cloud,
                updatedAt: olderDate,
                days: ["2026-12-20": ["claude-sonnet-4-6": AgyTokenCounts(input: peerTokenCounter, output: 99, calls: 3)]]
            )
            let newETag = world.putObject(bucket: activeBucket, objectName: "shards/\(peer).json", shard: rolledBackShard)
            if state.syncState.lastUploadedBucket == activeBucket {
                pendingClockRollbackExpectation[peer] = (peerTokenCounter, olderDate, newETag)
            }
            let prep = prepareActiveShards()
            runSyncCycle(prep: prep, force: rng.nextBool(percent: 35), event: event, stepIndex: stepIndex, coverage: &coverage)

        case .peerDelete:
            epochSeconds += Int64(120 + rng.nextInt(upperBound: 600))
            let peer = state.syncState.knownRemoteKeys.first(where: { Self.peerKeys.contains($0) }) ?? Self.peerKeys[0]
            _ = world.deleteObject(bucket: activeBucket, objectName: "shards/\(peer).json")
            pendingClockRollbackExpectation.removeValue(forKey: peer)
            let prep = prepareActiveShards()
            runSyncCycle(prep: prep, force: false, event: event, stepIndex: stepIndex, coverage: &coverage)

        case .legacyPeerUpsert:
            epochSeconds += Int64(120 + rng.nextInt(upperBound: 600))
            peerTokenCounter += 123
            let legacyShard = AgyUsageShard(
                deviceId: "ssh-\(Self.legacyPeerKey)",
                deviceName: Self.legacyPeerKey,
                sourceKind: .cloud,
                updatedAt: now,
                days: ["2026-12-20": ["gemini-4-neon": AgyTokenCounts(input: peerTokenCounter, output: 40, calls: 1)]]
            )
            _ = world.deleteObject(bucket: activeBucket, objectName: "shards/\(Self.legacyPeerKey).json")
            _ = world.putObject(bucket: activeBucket, objectName: "shards/ssh-\(Self.legacyPeerKey).json", shard: legacyShard)
            let prep = prepareActiveShards()
            runSyncCycle(prep: prep, force: true, event: event, stepIndex: stepIndex, coverage: &coverage)
            if state.cachedShards[Self.legacyPeerKey]?.sourceKind == .cloud
                && !state.syncState.knownRemoteKeys.contains(Self.legacyPeerKey) {
                epochSeconds += 300
                let prep2 = prepareActiveShards()
                runSyncCycle(prep: prep2, force: false, event: event, stepIndex: stepIndex, coverage: &coverage)
                if state.cachedShards[Self.legacyPeerKey]?.sourceKind == .cloud {
                    coverage.i5LegacyShardPreservedCount += 1
                }
            }

        case .externalLocalWipe:
            epochSeconds += Int64(120 + rng.nextInt(upperBound: 600))
            _ = world.deleteObject(bucket: activeBucket, objectName: "shards/\(localCanonKey).json")
            let prep = prepareActiveShards()
            runSyncCycle(prep: prep, force: true, event: event, stepIndex: stepIndex, coverage: &coverage)

        case .bucketDeleteAndRecreate:
            epochSeconds += Int64(120 + rng.nextInt(upperBound: 600))
            let targetBucket = state.resolvedTarget?.bucket ?? activeBucket
            world.deleteBucket(targetBucket)
            pendingClockRollbackExpectation.removeAll()
            let prep = prepareActiveShards()
            runSyncCycle(prep: prep, force: false, event: event, stepIndex: stepIndex, coverage: &coverage)

        case .bucketSwitch:
            epochSeconds += Int64(120 + rng.nextInt(upperBound: 600))
            if activeBucket == "proj-a-gauge-usage" {
                activeProject = "proj-b"
                activeBucket = "proj-b-gauge-usage"
            } else {
                activeProject = "proj-a"
                activeBucket = "proj-a-gauge-usage"
            }
            if world.buckets[activeBucket] == nil {
                world.buckets[activeBucket] = SimGCSBucket(project: activeProject, exists: true, objects: [:])
            } else {
                world.buckets[activeBucket]!.exists = true
            }
            pendingClockRollbackExpectation.removeAll()
            let prep = prepareActiveShards()
            let useFastPathSwitch = rng.nextBool(percent: 45)
            pendingFastPathBucketSwitch = useFastPathSwitch
            runSyncCycle(prep: prep, force: !useFastPathSwitch, event: event, stepIndex: stepIndex, coverage: &coverage)
            pendingFastPathBucketSwitch = false

        case .disableMidSSH:
            epochSeconds += Int64(60 + rng.nextInt(upperBound: 300))
            cloudSyncEnabled = false
            cleanupQueued = true
            let beforeTarget = state.resolvedTarget
            let beforeLastLocal = state.syncState.lastLocalCanonKey
            let beforeRelay = state.preferredRelayHost
            let uploadsBefore = world.uploadCount
            let listsBefore = world.listObjectsCount

            let exitDecision = AgySyncMachine.decidePostSSHExit(
                cleanupQueued: true,
                latestEnabled: enabled,
                latestCloudSyncEnabled: false
            )
            #expect(
                exitDecision == .skipPreserveState,
                "seed=\(seed) step=\(stepIndex): I2 violated — decidePostSSHExit must return .skipPreserveState when cleanupQueued"
            )

            let prep = prepareActiveShards()
            let syncDecision = AgySyncMachine.planCloudSync(
                state: state,
                cleanupQueued: true,
                enabled: enabled,
                cloudSyncEnabled: false,
                activeShardsForUpload: prep.activeShards,
                localCanonKey: localCanonKey,
                disabledKeys: prep.disabledKeys,
                emptySSHKeys: prep.emptySSHKeys,
                force: true,
                now: now,
                minUploadInterval: Self.minUploadInterval,
                discoveryInterval: Self.discoveryInterval
            )
            #expect(
                syncDecision == .skip(clearState: false),
                "seed=\(seed) step=\(stepIndex): I1/I2 violated — planCloudSync must return .skip(clearState: false) when cleanupQueued"
            )
            #expect(world.uploadCount == uploadsBefore, "seed=\(seed) step=\(stepIndex): I1 violated — uploaded while cleanupQueued")
            #expect(world.listObjectsCount == listsBefore, "seed=\(seed) step=\(stepIndex): I1 violated — listed while cleanupQueued")
            #expect(state.resolvedTarget == beforeTarget, "seed=\(seed) step=\(stepIndex): I2 violated — resolvedTarget mutated")
            #expect(state.syncState.lastLocalCanonKey == beforeLastLocal, "seed=\(seed) step=\(stepIndex): I2 violated — lastLocalCanonKey mutated")
            #expect(state.preferredRelayHost == beforeRelay, "seed=\(seed) step=\(stepIndex): I2 violated — preferredRelayHost mutated")
            coverage.i1BlockedSyncCount += 1
            if beforeTarget != nil || !beforeLastLocal.isEmpty || beforeRelay != nil {
                coverage.i2PreservedDuringCleanupCount += 1
            }

        case .cleanupDone:
            epochSeconds += Int64(30 + rng.nextInt(upperBound: 120))
            let managedKeys = AgySyncMachine.cleanupManagedKeys(
                state: state,
                config: AgySyncConfig(enabled: enabled, deviceName: localDeviceName, autoDiscoverSSH: true, cloudSyncEnabled: false),
                discovered: [Self.sshHost]
            )
            _ = world.executeCleanup(
                canonicalKeys: managedKeys,
                preferredTarget: state.resolvedTarget,
                activeBucket: activeBucket
            )
            let disabledTrans = AgySyncMachine.applyCloudSyncDisabled(state: state)
            state = disabledTrans.state
            cleanupQueued = false
            pendingClockRollbackExpectation.removeAll()
            #expect(disabledTrans.shouldRemoveSyncStateFile)
            #expect(!state.cachedShards.values.contains(where: { $0.sourceKind == .cloud }))
            #expect(state.syncState == AgySyncState())
            #expect(state.resolvedTarget == nil)
            #expect(state.preferredRelayHost == nil)

        case .toggleCloudSync:
            epochSeconds += Int64(60 + rng.nextInt(upperBound: 300))
            cloudSyncEnabled.toggle()
            let prep = prepareActiveShards()
            if !cloudSyncEnabled {
                let exitDec = AgySyncMachine.decidePostSSHExit(
                    cleanupQueued: false,
                    latestEnabled: enabled,
                    latestCloudSyncEnabled: false
                )
                #expect(exitDec == .disableAndClearState)
                let planDec = AgySyncMachine.planCloudSync(
                    state: state,
                    cleanupQueued: false,
                    enabled: enabled,
                    cloudSyncEnabled: false,
                    activeShardsForUpload: prep.activeShards,
                    localCanonKey: localCanonKey,
                    disabledKeys: prep.disabledKeys,
                    emptySSHKeys: prep.emptySSHKeys,
                    force: true,
                    now: now,
                    minUploadInterval: Self.minUploadInterval,
                    discoveryInterval: Self.discoveryInterval
                )
                #expect(planDec == .skip(clearState: true))
                state = AgySyncMachine.applyCloudSyncDisabled(state: state).state
                pendingClockRollbackExpectation.removeAll()
                coverage.i1BlockedSyncCount += 1
            } else {
                runSyncCycle(prep: prep, force: false, event: event, stepIndex: stepIndex, coverage: &coverage)
            }

        case .restartRoundTrip:
            let encodedState = try JSONCoding.encode(state.syncState)
            let decodedState = try JSONCoding.decode(AgySyncState.self, from: encodedState)
            #expect(
                decodedState == state.syncState,
                "seed=\(seed) step=\(stepIndex): I7 violated — AgySyncState JSON round-trip mismatch"
            )

            let encodedShards = try JSONCoding.encode(AgySyncMachine.orderedShards(from: state.cachedShards))
            let decodedShards = try JSONCoding.decode([AgyUsageShard].self, from: encodedShards)
            var restoredShards: [String: AgyUsageShard] = [:]
            for s in decodedShards where s.sourceKind == .local || s.hasAnyUsage {
                restoredShards[s.deviceId] = s
            }

            state = AgySyncMachine.restoreLoadedSyncState(decodedState, existingCachedShards: restoredShards)
            if !decodedState.lastUploadedProject.isEmpty && !decodedState.lastUploadedBucket.isEmpty {
                #expect(state.resolvedTarget == AgyOAuthTarget(project: decodedState.lastUploadedProject, bucket: decodedState.lastUploadedBucket))
            }

            epochSeconds += 60
            let prep = prepareActiveShards()
            let canAssertZeroRedundant = !cleanupQueued && enabled && cloudSyncEnabled
                && !state.syncState.lastUploadedBucket.isEmpty
                && world.bucketExists(state.resolvedTarget?.bucket ?? activeBucket)
                && state.syncState.lastLocalCanonKey == localCanonKey
                && prep.activeShards.allSatisfy { s in
                    let c = AgyUsageShard.canonicalHostKey(for: s.deviceId)
                    return state.syncState.lastUploadedHashes[c] == AgySyncMachine.shardDigest(s)
                }
                && (state.syncState.lastListedAt.map {
                    let e = now.timeIntervalSince($0)
                    return e >= 0 && e < Self.discoveryInterval
                } ?? false)

            let listsBefore = world.listObjectsCount
            let uploadsBefore = world.uploadCount
            runSyncCycle(prep: prep, force: false, event: event, stepIndex: stepIndex, coverage: &coverage)
            if canAssertZeroRedundant {
                #expect(
                    world.listObjectsCount == listsBefore,
                    "seed=\(seed) step=\(stepIndex): I7 violated — restart triggered redundant ListObjects"
                )
                #expect(
                    world.uploadCount == uploadsBefore,
                    "seed=\(seed) step=\(stepIndex): I7 violated — restart triggered redundant upload"
                )
                coverage.i7RestartZeroListZeroUploadCount += 1
            }

        case .zeroPeersFastPath:
            // Temporarily disable SSH host and remove all other shards in activeBucket so knownRemoteKeys becomes empty
            let prevSSHMode = sshMode
            sshMode = .disabled
            if let existingObjects = world.buckets[activeBucket]?.objects.keys {
                let keepName = "shards/\(localCanonKey).json"
                for name in Array(existingObjects) where name != keepName {
                    _ = world.deleteObject(bucket: activeBucket, objectName: name)
                }
            }
            pendingClockRollbackExpectation.removeAll()
            epochSeconds += 120
            let prep1 = prepareActiveShards()
            runSyncCycle(prep: prep1, force: true, event: event, stepIndex: stepIndex, coverage: &coverage)
            epochSeconds += 600
            let prep2 = prepareActiveShards()
            let listsBefore = world.listObjectsCount
            runSyncCycle(prep: prep2, force: false, event: event, stepIndex: stepIndex, coverage: &coverage)
            if !cleanupQueued && enabled && cloudSyncEnabled {
                #expect(state.syncState.knownRemoteKeys.isEmpty)
                #expect(
                    world.listObjectsCount == listsBefore,
                    "seed=\(seed) step=\(stepIndex): I4 violated — 0-other-devices fast path triggered ListObjects"
                )
                coverage.i4ZeroOtherDevicesZeroListCount += 1
            }
            sshMode = prevSSHMode

        case .advanceTimePast6h:
            epochSeconds += Int64(Self.discoveryInterval) + Int64(60 + rng.nextInt(upperBound: 1800))
            let prep = prepareActiveShards()
            runSyncCycle(prep: prep, force: false, event: event, stepIndex: stepIndex, coverage: &coverage)

        case .sshModeTransition:
            epochSeconds += Int64(120 + rng.nextInt(upperBound: 600))
            let wasTrackedInKnown = state.syncState.knownRemoteKeys.contains(Self.sshHost)
            let sshExistsInGCS = world.buckets[state.resolvedTarget?.bucket ?? activeBucket]?.objects["shards/\(Self.sshHost).json"] != nil
            let nextMode: SimSSHMode
            if (sshMode == .offlineWalkOffLAN || sshMode == .onlineSSHError) && state.syncState.remoteETags[Self.sshHost] != nil {
                // Return to healthy SSH with cached ETag to exercise both pre-upload ETag eviction (dirty) and clean ETag retention (clean)
                nextMode = .onlineWithUsage
            } else if sshMode == .onlineWithUsage && wasTrackedInKnown && rng.nextBool(percent: 50) {
                nextMode = rng.nextBool(percent: 50) ? .offlineWalkOffLAN : .onlineSSHError
            } else {
                let modes = SimSSHMode.allCases
                nextMode = modes[rng.nextInt(upperBound: modes.count)]
            }
            sshMode = nextMode

            var forceUploadAfterReturn = false
            if nextMode == .onlineWithUsage && rng.nextBool(percent: 50) {
                // Dirty SSH tokens to exercise pre-upload ETag eviction & upload tracking
                sshTokens += Int64(100 + rng.nextInt(upperBound: 500))
                forceUploadAfterReturn = true
            }

            let prep = prepareActiveShards()
            let listsBefore = world.listObjectsCount
            let discoveryFresh = !state.syncState.lastUploadedBucket.isEmpty
                && world.bucketExists(state.resolvedTarget?.bucket ?? activeBucket)
                && (state.syncState.lastListedAt.map {
                    let e = now.timeIntervalSince($0)
                    return e >= 0 && e < Self.discoveryInterval
                } ?? false)

            // Prefer force=false on walk-off-LAN / transient SSH error so we verify 0-ListObjects fast-path cloud fallback!
            let force = (nextMode == .offlineWalkOffLAN || nextMode == .onlineSSHError) ? false : (forceUploadAfterReturn || rng.nextBool(percent: 35))
            runSyncCycle(prep: prep, force: force, event: event, stepIndex: stepIndex, coverage: &coverage)

            switch nextMode {
            case .onlineWithUsage, .onlineSSHError:
                break

            case .onlineEmpty:
                if localCanonKey != Self.sshHost {
                    #expect(!state.syncState.knownRemoteKeys.contains(Self.sshHost), "seed=\(seed) step=\(stepIndex): emptySSHKeys failed to prune \(Self.sshHost)")
                    #expect(state.syncState.remoteETags[Self.sshHost] == nil)
                    coverage.sshEmptyPrunedCount += 1
                }

            case .disabled:
                if localCanonKey != Self.sshHost {
                    #expect(!state.syncState.knownRemoteKeys.contains(Self.sshHost), "seed=\(seed) step=\(stepIndex): disabledKeys failed to prune \(Self.sshHost)")
                    #expect(state.syncState.remoteETags[Self.sshHost] == nil)
                    #expect(!state.cachedShards.values.contains(where: { $0.sourceKind == .cloud && AgyUsageShard.canonicalHostKey(for: $0.deviceId) == Self.sshHost }))
                    coverage.sshDisabledPrunedCount += 1
                }

            case .offlineWalkOffLAN:
                if localCanonKey != Self.sshHost && wasTrackedInKnown && sshExistsInGCS && discoveryFresh {
                    #expect(world.listObjectsCount == listsBefore, "seed=\(seed) step=\(stepIndex): walk-off-LAN SSH fetch should not require ListObjects")
                    #expect(state.cachedShards[Self.sshHost]?.sourceKind == .cloud, "seed=\(seed) step=\(stepIndex): walk-off-LAN SSH host not fetched as .cloud")
                    coverage.sshWalkOffLANFastFetchCount += 1
                }
            }

        case .renameSSHCollision:
            // Finding #1: establish lastLocalCanonKey == sshHost, then rename local Mac while ssh-dev-linux is active with usage!
            epochSeconds += 120
            localDeviceName = Self.sshHost
            sshMode = .offlineWalkOffLAN
            let setupPrep = prepareActiveShards()
            runSyncCycle(prep: setupPrep, force: true, event: event, stepIndex: stepIndex, coverage: &coverage)
            #expect(state.syncState.lastLocalCanonKey == Self.sshHost)

            // Now bring ssh-dev-linux online with usage AND rename local Mac away from "dev-linux"
            epochSeconds += 120
            localDeviceName = Self.deviceNames[rng.nextInt(upperBound: Self.deviceNames.count)]
            sshMode = .onlineWithUsage
            sshTokens += 250
            let collisionPrep = prepareActiveShards()
            runSyncCycle(
                prep: collisionPrep,
                force: true,
                event: event,
                stepIndex: stepIndex,
                assertNoRetiredForSSHCollision: true,
                coverage: &coverage
            )
            #expect(
                world.buckets[activeBucket]?.objects["shards/\(Self.sshHost).json"] != nil,
                "seed=\(seed) step=\(stepIndex): Finding #1 violated — active SSH shard deleted during rename collision!"
            )
            #expect(
                state.syncState.knownRemoteKeys.contains(Self.sshHost),
                "seed=\(seed) step=\(stepIndex): Finding #1 violated — active SSH key stripped from knownRemoteKeys!"
            )
            coverage.f1RenameSSHCollisionProtectedCount += 1

        case .backfillUnavailable:
            // Finding #2: exercise .unavailable & nil backfill outcomes across selfHealUploadOnly and bucketSwitch arms
            epochSeconds += 120
            let prep = prepareActiveShards()
            // Ensure current bucket has known state first
            if state.syncState.lastUploadedBucket.isEmpty {
                runSyncCycle(prep: prep, force: true, event: event, stepIndex: stepIndex, coverage: &coverage)
            }
            let preState = state
            let decision = AgySyncMachine.planCloudSync(
                state: preState,
                cleanupQueued: false,
                enabled: true,
                cloudSyncEnabled: true,
                activeShardsForUpload: prep.activeShards,
                localCanonKey: localCanonKey,
                disabledKeys: prep.disabledKeys,
                emptySSHKeys: prep.emptySSHKeys,
                force: true,
                now: now,
                minUploadInterval: Self.minUploadInterval,
                discoveryInterval: Self.discoveryInterval
            )
            if case .sync(let plan) = decision, !prep.activeShards.isEmpty {
                // Force a self-heal or bucket-switch backfill follow-up
                let arm = rng.nextInt(upperBound: 3)
                let simulatedInit: AgyCloudSyncOutcome
                if arm == 0 {
                    // selfHealUploadOnly (same bucket, presentSkippedKeys empty)
                    simulatedInit = .synced(AgyCloudSyncResult(
                        shards: [],
                        bucket: preState.syncState.lastUploadedBucket,
                        project: preState.syncState.lastUploadedProject,
                        relay: "Google sign-in",
                        uploaded: 0,
                        didDiscover: true,
                        knownRemoteKeys: [],
                        remoteETags: [:],
                        unchangedKeys: [],
                        missingKeys: [],
                        presentSkippedKeys: []
                    ))
                } else {
                    let altBucket = (preState.syncState.lastUploadedBucket == "proj-a-gauge-usage") ? "proj-b-gauge-usage" : "proj-a-gauge-usage"
                    let altProject = (altBucket == "proj-b-gauge-usage") ? "proj-b" : "proj-a"
                    simulatedInit = .synced(AgyCloudSyncResult(
                        shards: [],
                        bucket: altBucket,
                        project: altProject,
                        relay: "Google sign-in",
                        uploaded: 0,
                        didDiscover: arm == 1,
                        knownRemoteKeys: [],
                        remoteETags: [:],
                        unchangedKeys: [],
                        missingKeys: [],
                        presentSkippedKeys: arm == 1 ? [] : nil
                    ))
                }
                let followUp = AgySyncMachine.planPostSyncFollowUp(
                    plan: plan,
                    initialOutcome: simulatedInit,
                    activeShardsForUpload: prep.activeShards
                )
                if followUp.backfill != .none {
                    let unavailOutcome = AgyCloudSyncOutcome.unavailable(reason: "Auth expired mid-backfill")
                    let mergedUnavail = AgySyncMachine.mergeBackfillOutcome(
                        plan: plan,
                        initialOutcome: simulatedInit,
                        followUp: followUp,
                        backfillOutcome: unavailOutcome
                    )
                    #expect(
                        mergedUnavail.outcome == unavailOutcome,
                        "seed=\(seed) step=\(stepIndex): Finding #2 violated — .unavailable dropped by mergeBackfillOutcome"
                    )
                    #expect(
                        mergedUnavail.uploadedKeys == plan.uploadedKeys,
                        "seed=\(seed) step=\(stepIndex): Finding #2 violated — failed backfill promoted uploadedKeys"
                    )
                    #expect(
                        mergedUnavail.pendingHashes == plan.pendingHashes,
                        "seed=\(seed) step=\(stepIndex): Finding #2 violated — failed backfill promoted pendingHashes"
                    )
                    let trans = AgySyncMachine.applyCloudSyncResult(
                        plan: plan,
                        execution: mergedUnavail,
                        activeShardsForUpload: prep.activeShards,
                        targetHostByKey: prep.targetHostByKey,
                        completedAt: now
                    )
                    #expect(trans.status.needsCloudSignIn)
                    #expect(!trans.shouldPersistSyncState)
                    #expect(trans.state.syncState.lastListedAt == preState.syncState.lastListedAt)

                    // Also verify nil backfill never falsely promotes uploadedKeys/pendingHashes
                    let mergedNil = AgySyncMachine.mergeBackfillOutcome(
                        plan: plan,
                        initialOutcome: simulatedInit,
                        followUp: followUp,
                        backfillOutcome: nil
                    )
                    #expect(mergedNil.uploadedKeys == plan.uploadedKeys)
                    #expect(mergedNil.pendingHashes == plan.pendingHashes)
                    coverage.f2BackfillUnavailableCount += 1
                }
            }

        case .dirtyStateRestart:
            // Finding #3: dirty persisted/in-memory AgySyncState sanitized by restoreLoadedSyncState preserving I5 & I6
            epochSeconds += 60
            let useBadBucket = rng.nextBool(percent: 30)
            let dirtyBucket = useBadBucket ? "INVALID..BUCKET" : activeBucket
            let dirtyState = AgySyncState(
                lastUploadedHashes: state.syncState.lastUploadedHashes,
                lastUploadedAt: state.syncState.lastUploadedAt,
                lastUploadedBucket: dirtyBucket,
                lastUploadedProject: activeProject,
                lastLocalCanonKey: "SSH-\(localCanonKey)",
                lastListedAt: state.syncState.lastListedAt,
                knownRemoteKeys: state.syncState.knownRemoteKeys + [localCanonKey, "ssh-\(localCanonKey)", "", "ssh-tokyo-vps", "tokyo-vps"],
                remoteETags: state.syncState.remoteETags.merging([
                    "orphan-key": "\"e-orphan\"",
                    localCanonKey: "\"e-self\"",
                    "ssh-tokyo-vps": " \"e-tokyo\" ",
                    "gpu-box": "   ",
                ]) { _, new in new }
            )
            let restored = AgySyncMachine.restoreLoadedSyncState(dirtyState, existingCachedShards: state.cachedShards)
            assertETagSubsetInvariant(restored.syncState, context: "seed=\(seed) step=\(stepIndex) dirtyStateRestart")
            if useBadBucket {
                #expect(restored.syncState == AgySyncState())
                #expect(restored.resolvedTarget == nil)
            } else {
                #expect(restored.syncState.lastLocalCanonKey == localCanonKey)
                #expect(!restored.syncState.knownRemoteKeys.contains(localCanonKey))
                #expect(restored.syncState.remoteETags["orphan-key"] == nil)
                #expect(restored.syncState.remoteETags[localCanonKey] == nil)
                #expect(restored.syncState.remoteETags["gpu-box"] == nil)
                #expect(restored.resolvedTarget == AgyOAuthTarget(project: activeProject, bucket: activeBucket))
            }
            // Adopt restored state only if bucket was valid (so simulation keeps progressing smoothly)
            if !useBadBucket {
                state = restored
            }
            coverage.f3DirtyRestartSanitizedCount += 1
        }

        // Assert global structural invariants after EVERY step!
        assertGlobalInvariants(stepIndex: stepIndex, event: event)
    }

    private mutating func advanceSmallOrMediumTime() {
        let mode = rng.nextInt(upperBound: 10)
        if mode < 6 {
            epochSeconds += Int64(120 + rng.nextInt(upperBound: 480))
        } else if mode < 9 {
            epochSeconds += Int64(1860 + rng.nextInt(upperBound: 1800))
        } else {
            epochSeconds += Int64(21660 + rng.nextInt(upperBound: 3600))
        }
    }

    private mutating func runSyncCycle(
        prep: (activeShards: [AgyUsageShard], targetHostByKey: [String: String], disabledKeys: Set<String>, emptySSHKeys: Set<String>),
        force: Bool,
        event: SimEventKind,
        stepIndex: Int,
        simulateRetiredCleanupFailure: Bool = false,
        assertNoRetiredForSSHCollision: Bool = false,
        coverage: inout SimulationCoverage
    ) {
        let activeShards = prep.activeShards
        let preState = state
        let decision = AgySyncMachine.planCloudSync(
            state: preState,
            cleanupQueued: cleanupQueued,
            enabled: enabled,
            cloudSyncEnabled: cloudSyncEnabled,
            activeShardsForUpload: activeShards,
            localCanonKey: localCanonKey,
            disabledKeys: prep.disabledKeys,
            emptySSHKeys: prep.emptySSHKeys,
            force: force,
            now: now,
            minUploadInterval: Self.minUploadInterval,
            discoveryInterval: Self.discoveryInterval
        )

        // I1 check
        if cleanupQueued || !enabled || !cloudSyncEnabled {
            switch decision {
            case .skip(let clearState):
                if cleanupQueued {
                    #expect(!clearState, "seed=\(seed) step=\(stepIndex): I2 violated — clearState must be false while cleanupQueued")
                }
                coverage.i1BlockedSyncCount += 1
                if clearState {
                    state = AgySyncMachine.applyCloudSyncDisabled(state: state).state
                }
            case .sync:
                Issue.record("seed=\(seed) step=\(stepIndex): I1 violated — emitted .sync when cleanupQueued=\(cleanupQueued), enabled=\(enabled), cloudSyncEnabled=\(cloudSyncEnabled)")
            }
            return
        }

        guard case .sync(let plan) = decision else {
            Issue.record("seed=\(seed) step=\(stepIndex): expected .sync when enabled && cloudSyncEnabled && !cleanupQueued")
            return
        }

        if assertNoRetiredForSSHCollision {
            #expect(
                plan.retiredLocalKey == nil,
                "seed=\(seed) step=\(stepIndex): Finding #1 violated — retiredLocalKey should be nil when active SSH shard shares key"
            )
        }

        // Disabled keys must never leak into hints
        for disabled in prep.disabledKeys {
            #expect(!plan.hints.knownRemoteKeys.contains(disabled), "seed=\(seed) step=\(stepIndex): disabled key leaked into hintKnownKeys")
            #expect(plan.hints.knownETags[disabled] == nil, "seed=\(seed) step=\(stepIndex): disabled key leaked into hintETags")
        }

        // Check I5 on preparedState too
        assertETagSubsetInvariant(plan.preparedState.syncState, context: "seed=\(seed) step=\(stepIndex) preparedState")

        // Check I3 & I4 on the plan before executing IO
        let hasKnownBucket = !preState.syncState.lastUploadedBucket.isEmpty
        if hasKnownBucket {
            for shard in activeShards {
                let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
                let digest = AgySyncMachine.shardDigest(shard)
                let isClean = (plan.preparedState.syncState.lastUploadedHashes[canon] == digest)
                if isClean {
                    #expect(
                        !plan.uploadedKeys.contains(canon),
                        "seed=\(seed) step=\(stepIndex): I3 violated — clean digest scheduled for upload on same bucket"
                    )
                    coverage.i3CleanDigestSkippedUploadCount += 1
                } else if !force, let lastUp = plan.preparedState.syncState.lastUploadedAt[canon] {
                    let elapsed = now.timeIntervalSince(lastUp)
                    if elapsed >= 0 && elapsed < Self.minUploadInterval {
                        #expect(
                            !plan.uploadedKeys.contains(canon),
                            "seed=\(seed) step=\(stepIndex): I4 violated — dirty background upload bypassed 30m coalescing"
                        )
                        coverage.i4CoalescedUploadCount += 1
                    }
                } else if force {
                    #expect(
                        plan.uploadedKeys.contains(canon),
                        "seed=\(seed) step=\(stepIndex): I4 violated — manual refresh failed to flush dirty shard"
                    )
                    if let lastUp = plan.preparedState.syncState.lastUploadedAt[canon],
                       now.timeIntervalSince(lastUp) < Self.minUploadInterval {
                        coverage.i4ManualDirtyFlushCount += 1
                    }
                }
            }
        }

        let discoveryExpectedFresh: Bool
        if hasKnownBucket, let lastListed = preState.syncState.lastListedAt {
            let elapsed = now.timeIntervalSince(lastListed)
            discoveryExpectedFresh = elapsed >= 0 && elapsed < Self.discoveryInterval
        } else {
            discoveryExpectedFresh = false
        }
        if !force && discoveryExpectedFresh {
            #expect(
                !plan.hints.forceDiscovery && plan.hints.allowSkipListObjects,
                "seed=\(seed) step=\(stepIndex): I4 violated — fresh discovery cadence must skip ListObjects"
            )
        }

        // Check I6 on plan when renamed
        if let retired = plan.retiredLocalKey {
            #expect(retired != localCanonKey)
            #expect(plan.skipCanonicalKeys.contains(retired), "seed=\(seed) step=\(stepIndex): I6 violated — retired key not excluded from skipCanonicalKeys")
            #expect(plan.skipCanonicalKeys.contains(localCanonKey), "seed=\(seed) step=\(stepIndex): I6 violated — new local key not excluded")
            #expect(
                !plan.preparedState.cachedShards.values.contains(where: {
                    $0.sourceKind == .cloud && AgyUsageShard.canonicalHostKey(for: $0.deviceId) == retired
                }),
                "seed=\(seed) step=\(stepIndex): I6 violated — retired local key remained as .cloud shard"
            )
        }

        // Execute initial sync against simulated GCS world
        let listsBefore = world.listObjectsCount
        let bucket404Before = world.bucket404FallbackCount
        let notModBefore = world.get304Count
        let fastTargetBucket = pendingFastPathBucketSwitch
            ? activeBucket
            : (plan.preferredTarget?.bucket ?? activeBucket)
        let fastTargetExisted = world.bucketExists(fastTargetBucket)

        let relay = (stepIndex % 3 == 0) ? "nas-relay" : "local gcloud"
        let initialOutcome = world.executeSync(
            localShards: plan.shardsToUpload,
            skipCanonicalKeys: plan.skipCanonicalKeys,
            preferredTarget: plan.preferredTarget,
            hints: plan.hints,
            activeProject: activeProject,
            activeBucket: activeBucket,
            relay: relay,
            forceFastPathTargetSwitch: pendingFastPathBucketSwitch
        )

        if world.bucket404FallbackCount > bucket404Before {
            coverage.i4Bucket404FallbackCount += 1
        }
        if world.get304Count > notModBefore {
            coverage.i5NotModifiedCount += 1
        }

        if !force && discoveryExpectedFresh && fastTargetExisted {
            #expect(
                world.listObjectsCount == listsBefore,
                "seed=\(seed) step=\(stepIndex): I4 violated — ListObjects called during fresh discovery window"
            )
            coverage.i4FastPathZeroListCount += 1
            if plan.hints.knownRemoteKeys.isEmpty {
                coverage.i4ZeroOtherDevicesZeroListCount += 1
            }
        }

        let followUp = AgySyncMachine.planPostSyncFollowUp(
            plan: plan,
            initialOutcome: initialOutcome,
            activeShardsForUpload: activeShards
        )

        if assertNoRetiredForSSHCollision {
            #expect(
                followUp.retiredKeyCleanup == .none,
                "seed=\(seed) step=\(stepIndex): Finding #1 violated — scheduled retiredKeyCleanup for active SSH key"
            )
        }

        var backfillOutcome: AgyCloudSyncOutcome? = nil
        switch followUp.backfill {
        case .none:
            break
        case .bucketSwitchDiscoverAndUpload(let shards, let skipKeys, let hints, let target):
            #expect(hints.forceDiscovery && !hints.allowSkipListObjects)
            backfillOutcome = world.executeSync(
                localShards: shards,
                skipCanonicalKeys: skipKeys,
                preferredTarget: target,
                hints: hints,
                activeProject: activeProject,
                activeBucket: activeBucket,
                relay: relay
            )
            coverage.bucketSwitchDiscoverBackfillCount += 1

        case .bucketSwitchUploadOnly(let shards, let skipKeys, let hints, let target):
            #expect(!hints.forceDiscovery && hints.allowSkipListObjects)
            let listsBeforeBackfill = world.listObjectsCount
            backfillOutcome = world.executeSync(
                localShards: shards,
                skipCanonicalKeys: skipKeys,
                preferredTarget: target,
                hints: hints,
                activeProject: activeProject,
                activeBucket: activeBucket,
                relay: relay
            )
            #expect(
                world.listObjectsCount == listsBeforeBackfill,
                "seed=\(seed) step=\(stepIndex): bucketSwitchUploadOnly must incur 0 extra ListObjects"
            )
            coverage.bucketSwitchUploadOnlyCount += 1

        case .selfHealUploadOnly(let shards, let skipKeys, let hints, let target):
            #expect(!hints.forceDiscovery && hints.allowSkipListObjects)
            let listsBeforeHeal = world.listObjectsCount
            backfillOutcome = world.executeSync(
                localShards: shards,
                skipCanonicalKeys: skipKeys,
                preferredTarget: target,
                hints: hints,
                activeProject: activeProject,
                activeBucket: activeBucket,
                relay: relay
            )
            #expect(
                world.listObjectsCount == listsBeforeHeal,
                "seed=\(seed) step=\(stepIndex): selfHealUploadOnly must incur 0 extra ListObjects"
            )
            coverage.i3SelfHealBackfillCount += 1
        }

        let execution = AgySyncMachine.mergeBackfillOutcome(
            plan: plan,
            initialOutcome: initialOutcome,
            followUp: followUp,
            backfillOutcome: backfillOutcome
        )

        var retiredCleanupReached: Bool? = nil
        switch followUp.retiredKeyCleanup {
        case .none:
            break
        case .skipAlreadyAbsent:
            if case .synced(let initRes) = initialOutcome, let retired = plan.retiredLocalKey {
                #expect(initRes.didDiscover && initRes.presentSkippedKeys?.contains(retired) == false)
            }
            coverage.i6RenameSkipAlreadyAbsentCount += 1
        case .delete(let retiredKey, let target):
            if simulateRetiredCleanupFailure {
                retiredCleanupReached = false
            } else {
                let res = world.executeCleanup(
                    canonicalKeys: [retiredKey],
                    preferredTarget: target,
                    activeBucket: activeBucket
                )
                retiredCleanupReached = res.remoteReached
                coverage.i6RenameCleanupScheduledCount += 1
            }
        }

        let transition = AgySyncMachine.applyCloudSyncResult(
            plan: plan,
            execution: execution,
            activeShardsForUpload: activeShards,
            targetHostByKey: prep.targetHostByKey,
            retiredCleanupReached: retiredCleanupReached,
            completedAt: now
        )
        state = transition.state

        if case .synced(let finalResult) = execution.outcome {
            for missingKey in finalResult.missingKeys {
                let canon = AgyUsageShard.canonicalHostKey(for: missingKey)
                #expect(!state.syncState.knownRemoteKeys.contains(canon), "seed=\(seed) step=\(stepIndex): I5 violated — 404 key \(canon) remained in knownRemoteKeys")
                #expect(state.syncState.remoteETags[canon] == nil, "seed=\(seed) step=\(stepIndex): I5 violated — 404 key \(canon) remained in remoteETags")
                #expect(
                    !state.cachedShards.values.contains(where: {
                        $0.sourceKind == .cloud && AgyUsageShard.canonicalHostKey(for: $0.deviceId) == canon
                    }),
                    "seed=\(seed) step=\(stepIndex): I5 violated — 404 key \(canon) remained in cachedShards"
                )
                coverage.i5NotFoundPrunedCount += 1
            }

            // Pre-upload ETag eviction vs clean ETag retention & knownRemoteKeys tracking for online SSH keys
            for uploadedKey in execution.uploadedKeys where uploadedKey != localCanonKey {
                #expect(
                    state.syncState.remoteETags[uploadedKey] == nil,
                    "seed=\(seed) step=\(stepIndex): uploaded SSH key '\(uploadedKey)' retained stale ETag"
                )
                if state.syncState.knownRemoteKeys.contains(uploadedKey) {
                    coverage.sshOnlineUploadTrackedCount += 1
                }
                if !followUp.bucketSwitched && preState.syncState.remoteETags[uploadedKey] != nil {
                    coverage.sshPreUploadETagEvictedCount += 1
                }
            }
            if !followUp.bucketSwitched,
               localCanonKey != Self.sshHost,
               prep.targetHostByKey[Self.sshHost] != nil,
               !prep.emptySSHKeys.contains(Self.sshHost),
               !execution.uploadedKeys.contains(Self.sshHost),
               let prevSSHETag = preState.syncState.remoteETags[Self.sshHost],
               state.syncState.knownRemoteKeys.contains(Self.sshHost) {
                #expect(
                    state.syncState.remoteETags[Self.sshHost] == prevSSHETag,
                    "seed=\(seed) step=\(stepIndex): clean online SSH key lost cached ETag"
                )
                coverage.sshCleanETagRetainedCount += 1
            }

            for downloaded in finalResult.shards {
                let canon = AgyUsageShard.canonicalHostKey(for: downloaded.deviceId)
                if let expected = pendingClockRollbackExpectation[canon],
                   finalResult.bucket == activeBucket {
                    let cached = state.cachedShards[canon]
                    #expect(
                        cached?.days["2026-12-20"]?["claude-sonnet-4-6"]?.input == expected.expectedInput,
                        "seed=\(seed) step=\(stepIndex): I5 violated — .cloud clock rollback failed to update cached shard payload"
                    )
                    #expect(
                        cached?.updatedAt == expected.expectedUpdatedAt,
                        "seed=\(seed) step=\(stepIndex): I5 violated — .cloud clock rollback failed to adopt rolled-back updatedAt"
                    )
                    #expect(
                        state.syncState.remoteETags[canon] == expected.expectedETag,
                        "seed=\(seed) step=\(stepIndex): I5 violated — .cloud clock rollback desynced ETag from cached body"
                    )
                    pendingClockRollbackExpectation.removeValue(forKey: canon)
                    coverage.i5ClockRollbackUpdatedCount += 1
                }
            }

            if let retired = plan.retiredLocalKey {
                if retiredCleanupReached == false && !followUp.bucketSwitched && followUp.retiredKeyCleanup != .skipAlreadyAbsent {
                    #expect(
                        state.syncState.lastLocalCanonKey == retired,
                        "seed=\(seed) step=\(stepIndex): I6 violated — failed retired cleanup must retain old lastLocalCanonKey for retry"
                    )
                    coverage.i6RenameRetryRetainedCount += 1
                } else if retiredCleanupReached == true || followUp.retiredKeyCleanup == .skipAlreadyAbsent || followUp.bucketSwitched {
                    #expect(
                        state.syncState.lastLocalCanonKey == localCanonKey,
                        "seed=\(seed) step=\(stepIndex): I6 violated — lastLocalCanonKey not updated after rename"
                    )
                }
            }
        }
    }

    private func assertETagSubsetInvariant(_ syncState: AgySyncState, context: String) {
        let knownSet = Set(syncState.knownRemoteKeys)
        let etagKeys = Set(syncState.remoteETags.keys)
        #expect(
            etagKeys.isSubset(of: knownSet),
            "\(context): I5 violated — remoteETags.keys \(etagKeys) not subset of knownRemoteKeys \(knownSet)"
        )
        #expect(
            syncState.knownRemoteKeys == syncState.knownRemoteKeys.sorted(),
            "\(context): knownRemoteKeys must stay sorted"
        )
        #expect(
            syncState.knownRemoteKeys.count == knownSet.count,
            "\(context): knownRemoteKeys must stay deduplicated"
        )
        #expect(
            !knownSet.contains(""),
            "\(context): knownRemoteKeys must never contain empty string"
        )
    }

    private func assertGlobalInvariants(stepIndex: Int, event: SimEventKind) {
        let ctx = "seed=\(seed) step=\(stepIndex) event=\(event.rawValue)"

        // I5: remoteETags.keys ⊆ knownRemoteKeys at all times
        assertETagSubsetInvariant(state.syncState, context: ctx)

        // I6: local device never self-duplicates as `.cloud`
        let localCanon = localCanonKey
        for (key, shard) in state.cachedShards where shard.sourceKind == .cloud {
            #expect(
                AgyUsageShard.canonicalHostKey(for: key) != localCanon
                    && AgyUsageShard.canonicalHostKey(for: shard.deviceId) != localCanon,
                "\(ctx): I6 violated — local device '\(localCanon)' self-duplicated as .cloud shard"
            )
        }
        #expect(
            !state.syncState.knownRemoteKeys.contains(localCanon),
            "\(ctx): I6 violated — local device '\(localCanon)' present in knownRemoteKeys"
        )

        if !cloudSyncEnabled && !cleanupQueued {
            #expect(
                !state.cachedShards.values.contains(where: { $0.sourceKind == .cloud }),
                "\(ctx): .cloud shard leaked while cloud sync off and cleanup not queued"
            )
        }
    }
}

// MARK: - Local Helpers for Differential Test

private final class DiffTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ initial: Date) { self.current = initial }
    func now() -> Date { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private final class DifferentialMockGCS: @unchecked Sendable {
    private let lock = NSLock()
    private var activeProjects: [String]
    private var existingBuckets: Set<String>
    private var objects: [String: Data]
    private var objectETags: [String: String]
    private var projectsCalls = 0
    private var listCalls = 0
    private var uploadCalls = 0
    private var downloadCalls = 0
    private var notModifiedCalls = 0
    private var deleteObjectCalls = 0

    init(activeProjects: [String], existingBuckets: Set<String>, initialObjects: [String: Data]) {
        self.activeProjects = activeProjects
        self.existingBuckets = existingBuckets
        self.objects = initialObjects
        var etags: [String: String] = [:]
        for (k, v) in initialObjects { etags[k] = Self.computeETag(for: v) }
        self.objectETags = etags
    }

    private static func computeETag(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return "etag-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizeETag(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("W/") || s.hasPrefix("w/") { s = String(s.dropFirst(2)) }
        if s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2 { s = String(s.dropFirst().dropLast()) }
        return s
    }

    private static func bucketName(from target: String) -> String? {
        guard let marker = target.range(of: "/b/") else { return nil }
        let rest = target[marker.upperBound...]
        let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? rest.endIndex
        let name = String(rest[..<end])
        return name.isEmpty ? nil : name
    }

    var projectsListCallCount: Int { lock.withLock { projectsCalls } }
    var listObjectsCallCount: Int { lock.withLock { listCalls } }
    var uploadCallCount: Int { lock.withLock { uploadCalls } }
    var downloadCallCount: Int { lock.withLock { downloadCalls } }
    var notModifiedCount: Int { lock.withLock { notModifiedCalls } }
    var deleteObjectCallCount: Int { lock.withLock { deleteObjectCalls } }
    func object(named name: String) -> Data? { lock.withLock { objects[name] } }
    func etag(for name: String) -> String? { lock.withLock { objectETags[name] } }

    func handle(_ req: LoopbackRequest) -> LoopbackResponse {
        guard req.headers["authorization"] == "Bearer test-bearer-token" else {
            return LoopbackResponse(statusLine: "401 Unauthorized", body: Data("{\"error\":\"missing auth\"}".utf8))
        }

        if req.method == "GET", req.target.hasPrefix("/v1/projects") {
            let projects = lock.withLock { () -> [String] in
                projectsCalls += 1
                return activeProjects
            }
            let items = projects.map { "{\"projectId\":\"\($0)\",\"lifecycleState\":\"ACTIVE\"}" }.joined(separator: ",")
            return LoopbackResponse(statusLine: "200 OK", body: Data("{\"projects\":[\(items)]}".utf8))
        }

        if req.method == "POST", req.target.hasPrefix("/storage/v1/b?") {
            let parsedName = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any])?["name"] as? String
            lock.withLock {
                if let parsedName { existingBuckets.insert(parsedName) }
            }
            return LoopbackResponse(statusLine: "200 OK", body: Data("{\"name\":\"\(parsedName ?? "demo-cloud-gauge-usage")\"}".utf8))
        }

        let targetBucket = Self.bucketName(from: req.target)
        let bucketPresent: Bool = lock.withLock {
            if let targetBucket { return existingBuckets.contains(targetBucket) }
            return !existingBuckets.isEmpty
        }
        if !bucketPresent {
            return LoopbackResponse(
                statusLine: "404 Not Found",
                body: Data("{\"error\":{\"code\":404,\"message\":\"The specified bucket does not exist.\"}}".utf8)
            )
        }

        if req.method == "DELETE", let range = req.target.range(of: "/o/") {
            let encoded = String(req.target[range.upperBound...])
            let decoded = encoded.removingPercentEncoding ?? encoded
            let removed = lock.withLock { () -> Bool in
                _ = objectETags.removeValue(forKey: decoded)
                let hit = objects.removeValue(forKey: decoded) != nil
                if hit { deleteObjectCalls += 1 }
                return hit
            }
            return removed
                ? LoopbackResponse(statusLine: "204 No Content", body: Data())
                : LoopbackResponse(statusLine: "404 Not Found", body: Data("{\"error\":{\"code\":404,\"message\":\"No such object\"}}".utf8))
        }

        if req.method == "DELETE", req.target.hasPrefix("/storage/v1/b/"), !req.target.contains("/o") {
            let empty = lock.withLock { objects.isEmpty }
            if !empty {
                return LoopbackResponse(statusLine: "409 Conflict", body: Data("{\"error\":\"bucket not empty\"}".utf8))
            }
            lock.withLock {
                if let targetBucket { existingBuckets.remove(targetBucket) }
            }
            return LoopbackResponse(statusLine: "204 No Content", body: Data())
        }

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
                    if let inm = req.headers["if-none-match"], Self.normalizeETag(inm) == etag {
                        lock.withLock { notModifiedCalls += 1 }
                        return LoopbackResponse(statusLine: "304 Not Modified", headers: ["ETag": "\"\(etag)\""], body: Data())
                    }
                    return LoopbackResponse(statusLine: "200 OK", headers: ["Content-Type": "application/json", "ETag": "\"\(etag)\""], body: data)
                }
                return LoopbackResponse(statusLine: "404 Not Found", body: Data("{\"error\":{\"code\":404,\"message\":\"No such object\"}}".utf8))
            }
        }

        return LoopbackResponse(statusLine: "404 Not Found", body: Data("{\"error\":\"unhandled\"}".utf8))
    }
}

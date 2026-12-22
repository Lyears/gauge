import Foundation

public enum EngineError: Error, LocalizedError, Sendable {
    case cooldown, unknownProvider(String), timeout

    public var errorDescription: String? {
        switch self {
        case .cooldown: "refresh cooldown active"
        case .unknownProvider(let name): "unknown provider: \(name)"
        case .timeout: "collection timed out"
        }
    }

    var isCooldown: Bool { if case .cooldown = self { true } else { false } }
}

/// Manages per-provider async scheduling loops, exponential backoff, idle suspension
/// for unconfigured providers, webhook alerts, and push-based OverviewSnapshot updates.
public actor QuotaEngine {
    public static let manualCooldown: TimeInterval = 60
    public static let collectTimeout: TimeInterval = 20, retryBackoff: TimeInterval = 1.5

    public let store: any QuotaStore
    public let deps: ProviderDeps
    private let providers: [any QuotaProvider]
    private var onChange: (@Sendable (OverviewSnapshot) -> Void)?

    private var started = false
    private var loopTasks: [String: Task<Void, Never>] = [:]
    private var wakeContinuations: [String: CheckedContinuation<Void, Never>] = [:]
    private var lastRun: [String: Date] = [:]
    private var inFlightTokens: [String: UInt64] = [:]
    private var nextInFlightToken: UInt64 = 0
    private var prevStatus: [String: QuotaStatus] = [:]
    private var failures: [String: Int] = [:]
    private var providerEpochs: [String: UInt64] = [:]

    public init(
        store: any QuotaStore, deps: ProviderDeps, providers: [any QuotaProvider],
        onChange: (@Sendable (OverviewSnapshot) -> Void)? = nil
    ) {
        self.store = store
        self.deps = deps
        self.providers = providers
        self.onChange = onChange
    }

    public func setOnChange(_ handler: (@Sendable (OverviewSnapshot) -> Void)?) { self.onChange = handler }

    public func start() async {
        guard !started else { return }
        started = true
        for r in (try? await store.runs()) ?? [] {
            if let last = r.lastRun { lastRun[r.provider] = last }
            prevStatus[r.provider] = r.status
        }
        await emitOverview()
        for provider in providers {
            loopTasks[provider.name] = Task { [weak self] in await self?.providerLoop(provider) }
        }
    }

    public func stop() {
        started = false
        loopTasks.values.forEach { $0.cancel() }
        loopTasks.removeAll()
        let pending = wakeContinuations
        wakeContinuations.removeAll()
        pending.values.forEach { $0.resume() }
    }

    // MARK: - Scheduling Loop with Unconfigured Idle Suspension

    private func providerLoop(_ provider: any QuotaProvider) async {
        let name = provider.name
        while !Task.isCancelled && started {
            let (_, err) = await runOnce(name: name, manual: false)
            if Task.isCancelled || !started { break }
            if (err as? ProviderError)?.isNotConfigured == true {
                await suspendUntilWoken(provider: name)
                continue
            }
            let base = await deps.intervalOverride(for: name, default: provider.defaultInterval)
            let delay = Self.backoffDelay(base: base, failures: failures[name, default: 1], error: err)
            let total = delay + Self.jitter(for: name, interval: delay)
            if total > 0 {
                let timer = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(total))
                    await self?.wakeProvider(name)
                }
                await suspendUntilWoken(provider: name)
                timer.cancel()
            }
        }
    }

    private func suspendUntilWoken(provider name: String) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                guard started && !Task.isCancelled else { return cont.resume() }
                wakeContinuations.removeValue(forKey: name)?.resume()
                wakeContinuations[name] = cont
            }
        } onCancel: { Task { [weak self] in await self?.wakeProvider(name) } }
    }

    private func wakeProvider(_ name: String) { wakeContinuations.removeValue(forKey: name)?.resume() }
    private func spawnRun(_ name: String, manual: Bool) { Task { [weak self] in _ = await self?.runOnce(name: name, manual: manual) } }

    // MARK: - Trigger & Refresh APIs

    public func trigger(_ names: [String] = []) {
        guard started else { return }
        for name in Set(names.isEmpty ? providers.map(\.name) : names) {
            wakeProvider(name)
            spawnRun(name, manual: false)
        }
    }

    public func refreshNow(_ name: String) {
        resetCooldown([name])
        wakeProvider(name)
        spawnRun(name, manual: true)
    }

    /// Runs stale active providers (wall clock so macOS sleep counts) and wakes RecoverableProviders on rotated credentials.
    public func refreshStale() async {
        guard started else { return }
        let now = Date()
        for p in providers where inFlightTokens[p.name] == nil {
            if prevStatus[p.name] == .unconfigured || prevStatus[p.name] == .expiredAuth {
                if let rec = p as? any RecoverableProvider, await rec.hasFreshCredentials(deps: deps) {
                    wakeProvider(p.name)
                    spawnRun(p.name, manual: false)
                }
            } else if let last = lastRun[p.name], now.timeIntervalSince(last) >= (await deps.intervalOverride(for: p.name, default: p.defaultInterval)) {
                spawnRun(p.name, manual: false)
            }
        }
    }

    public func resetCooldown(_ names: [String] = []) {
        if names.isEmpty {
            lastRun.removeAll()
            failures.removeAll()
        } else {
            for n in names {
                lastRun.removeValue(forKey: n)
                failures.removeValue(forKey: n)
            }
        }
    }

    /// Invalidates any in-flight collection for `name` so stale results are discarded instead of written back.
    public func invalidateProvider(_ name: String) async {
        providerEpochs[name, default: 0] &+= 1
        lastRun.removeValue(forKey: name)
        failures.removeValue(forKey: name)
        prevStatus[name] = .unconfigured
        if ((try? await store.runs()) ?? []).contains(where: { $0.provider == name }) {
            try? await store.putRun(ProviderRunState(provider: name, status: .unconfigured))
        }
        await emitOverview()
    }

    public func refreshAll(manual: Bool = true) async -> [ProviderRunState] {
        await withTaskGroup(of: ProviderRunState.self) { group in
            for p in providers { group.addTask { await self.runOnce(name: p.name, manual: manual).0 } }
            var out: [ProviderRunState] = []
            for await r in group { out.append(r) }
            return out.sorted { $0.provider < $1.provider }
        }
    }

    // MARK: - Single Collection Run

    private func releaseInFlight(_ name: String, token: UInt64) {
        if inFlightTokens[name] == token { inFlightTokens.removeValue(forKey: name) }
    }

    public func runOnce(name: String, manual: Bool) async -> (ProviderRunState, Error?) {
        guard let provider = providers.first(where: { $0.name == name }) else {
            let err = EngineError.unknownProvider(name)
            return (ProviderRunState(provider: name, status: .error, error: err.localizedDescription), err)
        }
        if inFlightTokens[name] != nil { return (ProviderRunState(provider: name, status: .running), EngineError.cooldown) }
        if manual, let last = lastRun[name], Date().timeIntervalSince(last) < Self.manualCooldown {
            return (ProviderRunState(provider: name, status: prevStatus[name] ?? .idle, error: "cooldown"), EngineError.cooldown)
        }

        let runEpoch = providerEpochs[name, default: 0]
        nextInFlightToken &+= 1
        let runToken = nextInFlightToken
        inFlightTokens[name] = runToken
        let startedTime = Date()
        lastRun[name] = startedTime
        defer { releaseInFlight(name, token: runToken) }

        let baseInterval = await deps.intervalOverride(for: name, default: provider.defaultInterval)
        guard providerEpochs[name, default: 0] == runEpoch else {
            releaseInFlight(name, token: runToken)
            await emitOverview()
            return (ProviderRunState(provider: name, status: prevStatus[name] ?? .unconfigured), ProviderError.notConfigured("provider invalidated"))
        }
        var run = ProviderRunState(provider: name, status: .running, lastRun: startedTime, nextRun: startedTime.addingTimeInterval(baseInterval))
        try? await store.putRun(run)
        await emitOverview()

        let clockStart = ContinuousClock.now
        var snaps: [QuotaSnapshot] = []
        var collectError: Error?
        do { snaps = try await collectWithRetry(provider: provider, manual: manual) }
        catch { collectError = error }
        let elapsed = ContinuousClock.now - clockStart

        guard providerEpochs[name, default: 0] == runEpoch else {
            releaseInFlight(name, token: runToken)
            await emitOverview()
            return (ProviderRunState(provider: name, status: prevStatus[name] ?? .unconfigured), ProviderError.notConfigured("provider invalidated"))
        }

        let finished = Date()
        run.lastRun = finished
        run.durationMS = max(0, Int64(elapsed.components.seconds) * 1000 + Int64(elapsed.components.attoseconds / 1_000_000_000_000_000))

        let isUnconfigured = (collectError as? ProviderError)?.isNotConfigured == true
        failures[name] = (collectError == nil || isUnconfigured) ? 0 : failures[name, default: 0] + 1
        let postInterval = await deps.intervalOverride(for: name, default: provider.defaultInterval)
        guard providerEpochs[name, default: 0] == runEpoch else {
            releaseInFlight(name, token: runToken)
            await emitOverview()
            return (ProviderRunState(provider: name, status: prevStatus[name] ?? .unconfigured), ProviderError.notConfigured("provider invalidated"))
        }
        let delay = Self.backoffDelay(base: postInterval, failures: failures[name, default: 0], error: collectError)
        run.nextRun = isUnconfigured ? nil : finished.addingTimeInterval(delay)

        if let err = collectError {
            run.status = Self.classify(err)
            run.error = err.localizedDescription
            if run.status != .unconfigured { try? await store.markProviderStatus(provider: name, status: run.status) }
        } else {
            run.status = .ok
            run.error = ""
            for i in snaps.indices where snaps[i].updatedAt.timeIntervalSince1970 <= 0 { snaps[i].updatedAt = finished }
            do { try await store.putSnapshots(provider: name, snapshots: snaps) }
            catch {
                run.status = .error
                run.error = error.localizedDescription
            }
        }

        try? await store.putRun(run)
        await observeStatus(name: name, run: run, snaps: snaps)
        await emitOverview()
        return (run, collectError)
    }

    // MARK: - Retry, Timeout & Backoff

    private func collectWithRetry(provider: any QuotaProvider, manual: Bool) async throws -> [QuotaSnapshot] {
        do { return try await collectOnce(provider, manual) }
        catch {
            guard !Task.isCancelled && Self.isTransientError(error) else { throw error }
            try await Task.sleep(for: .seconds(Self.retryBackoff))
            return try await collectOnce(provider, manual)
        }
    }

    private func collectOnce(_ provider: any QuotaProvider, _ manual: Bool) async throws -> [QuotaSnapshot] {
        try await withThrowingTaskGroup(of: [QuotaSnapshot].self) { group in
            group.addTask { [deps] in try await provider.collect(deps: deps, manual: manual) }
            group.addTask {
                try await Task.sleep(for: .seconds(Self.collectTimeout))
                throw EngineError.timeout
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    public static func backoffDelay(base: TimeInterval, failures: Int, error: Error?) -> TimeInterval {
        guard let error,
              (error as? ProviderError)?.isNotConfigured != true,
              (error as? EngineError)?.isCooldown != true else { return base }
        let f = max(1, failures)
        if let provErr = error as? ProviderError {
            if provErr.isExpiredAuth { return min(max(base * 6, 3600), max(base, 6 * 3600)) }
            if provErr.isRateLimited { return min(base * Double(1 << min(f, 3)), max(base, 6 * 3600)) }
        }
        return min(base * Double(1 << min(f - 1, 3)), max(base, 2 * 3600))
    }

    public static func jitter(for name: String, interval: TimeInterval) -> TimeInterval {
        interval > 0 ? Double.random(in: 0..<(interval / 20)) : 0
    }

    public static func isTransientError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let eng = error as? EngineError { if case .timeout = eng { return true } else { return false } }
        if let prov = error as? ProviderError {
            switch prov {
            case .notConfigured, .expiredAuth, .rateLimited: return false
            case .network: return true
            case .httpStatus(let code, _): return [500, 502, 503, 504].contains(code)
            case .invalidResponse: break
            }
        }
        let msg = error.localizedDescription
        return ["EOF", "timeout", "timed out", "connection reset", "connection refused", "broken pipe", "HTTP 500", "HTTP 502", "HTTP 503", "HTTP 504"]
            .contains { msg.localizedCaseInsensitiveContains($0) }
    }

    private static func classify(_ error: Error) -> QuotaStatus {
        guard let prov = error as? ProviderError else { return .error }
        return prov.isNotConfigured ? .unconfigured : (prov.isExpiredAuth ? .expiredAuth : .error)
    }

    // MARK: - Status Transition Events, Webhooks & Overview

    private func observeStatus(name: String, run: ProviderRunState, snaps: [QuotaSnapshot]) async {
        let prev = prevStatus[name]
        prevStatus[name] = run.status
        guard let prev, prev != run.status else { return }

        let (level, message): (String, String)
        switch run.status {
        case .ok: (level, message) = ("info", "recovered")
        case .unconfigured: (level, message) = ("info", "waiting for credentials")
        case .expiredAuth:
            (level, message) = ("error", "credentials rejected, update them in settings")
        default: (level, message) = ("error", run.error.isEmpty ? run.status.rawValue : run.error)
        }
        try? await store.addEvent(provider: name, level: level, message: message)
        if level == "error" { await notifyWebhook(provider: name, message: message) }
        if let warn = snaps.first(where: { $0.status == .warning }) {
            let warnMsg = "\(warn.label) is running low"
            try? await store.addEvent(provider: name, level: "warning", message: warnMsg)
            await notifyWebhook(provider: name, message: warnMsg)
        }
    }

    private func notifyWebhook(provider: String, message: String) async {
        guard let rawURL = try? await store.get("webhook_url"), !rawURL.isEmpty, let url = URL(string: rawURL),
              let body = try? JSONSerialization.data(withJSONObject: [
                "text": "Gauge · \(provider): \(message)", "provider": provider, "message": message, "source": "gauge",
              ]) else { return }
        let depsRef = deps
        Task.detached {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 10
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            _ = try? await depsRef.session().data(for: req)
        }
    }

    public func emitOverview() async {
        guard let onChange else { return }
        onChange(await overview())
    }

    public func overview() async -> OverviewSnapshot {
        let registered = Set(providers.map(\.name))
        let settingsMap = await store.allSettingsSnapshot()
        let allQuotas = (try? await store.snapshots()) ?? []
        let allRuns = (try? await store.runs()) ?? []
        let hasColabOAuth = !(settingsMap[ColabConstants.refreshKey] ?? "").isEmpty
        let quotas: [QuotaSnapshot]
        let runs: [ProviderRunState]
        if registered.isEmpty {
            quotas = allQuotas
            runs = allRuns
        } else {
            quotas = allQuotas.filter { q in
                guard registered.contains(q.provider) else { return false }
                if q.provider == "colab" && !hasColabOAuth { return false }
                return true
            }
            runs = allRuns.filter { registered.contains($0.provider) }
        }
        let accounts = await deps.accounts()
        let meta = providers.map { ProviderMeta(name: $0.name, title: $0.title, intervalSeconds: Int($0.defaultInterval)) }.sorted { $0.name < $1.name }
        let cooldown = Dictionary(uniqueKeysWithValues: providers.compactMap { p in lastRun[p.name].map { (p.name, $0.addingTimeInterval(Self.manualCooldown)) } })
        let sources = settingsMap["antigravity_source"].flatMap { $0.isEmpty ? nil : ["antigravity": $0] } ?? [:]
        return OverviewSnapshot(
            providers: meta, quotas: quotas, runs: runs, accounts: accounts,
            settings: Dictionary(uniqueKeysWithValues: settingsMap.map { ($0.key, !$0.value.isEmpty) }),
            sources: sources, cooldown: cooldown, refreshing: providers.map(\.name).filter { inFlightTokens[$0] != nil }.sorted(),
            layout: LayoutBuilder.build(snapshots: quotas, accounts: accounts, providers: meta, storeSnapshot: settingsMap)
        )
    }
}

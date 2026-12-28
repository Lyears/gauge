import Combine
import Foundation

/// Single MainActor source of truth bridging GaugeCore actors to SwiftUI views (macOS 13+ ObservableObject).
@MainActor
public final class AppState: ObservableObject {
    private static let themeDefaultsKey = "gauge.app.theme"

    @Published public private(set) var overview = OverviewSnapshot()
    @Published public private(set) var agyUsage = AgyUsageSnapshot()
    @Published public private(set) var agySyncConfig = AgySyncConfig()
    @Published public private(set) var settingsSections: [SettingSectionState] = []
    @Published public private(set) var updateStatus = UpdateStatus()
    @Published public private(set) var proxyConfig = ProxyConfig()
    @Published public private(set) var proxyTestReport: ProxyTestReport?
    @Published public private(set) var oauthState: OAuthFlowState = .idle
    @Published public private(set) var isTestingProxy = false
    @Published public private(set) var isRefreshingAll = false
    @Published public private(set) var isTogglingAgyCloudSync = false
    @Published public private(set) var theme: AppTheme
    @Published public private(set) var iconChoice: AppIconChoice = .gauge
    @Published public private(set) var menuBarStyle: MenuBarStyle = .iconPercent
    @Published public private(set) var usageNotificationsEnabled = true
    @Published public private(set) var launchAtLogin = false
    @Published public private(set) var errorMessage: String?
    @Published public var isPopoverVisible = false

    public var onIconChange: ((AppIconChoice) -> Void)?
    public var onOpenURL: ((URL) -> Void)?

    public let store: any QuotaStore
    public let deps: ProviderDeps
    public let engine: QuotaEngine
    public let oauth: OAuthBroker
    public let updater: UpdateManager?
    public let agyUsageTracker: AgyUsageTracker?
    public let launchAgent: LaunchAgentManager

    private var avatarMemoryCache: [String: Data] = [:]
    private var avatarLoadingKeys: Set<String> = []
    private var avatarFailedAt: [String: Date] = [:]
    private let alertTracker = QuotaAlertTracker()
    private var agyConfigSaveTask: Task<Void, Never>?
    private var layoutSaveTask: Task<Void, Never>?
    private var pendingDisplayLayout: StoredLayout?
    private var layoutRevision: UInt64 = 0
    private var started = false

    public init(
        store: any QuotaStore,
        deps: ProviderDeps,
        engine: QuotaEngine,
        oauth: OAuthBroker,
        updater: UpdateManager? = nil,
        agyUsage: AgyUsageTracker? = nil,
        launchAgent: LaunchAgentManager = LaunchAgentManager(executablePath: LaunchAgentManager.preferredExecutablePath())
    ) {
        self.store = store
        self.deps = deps
        self.engine = engine
        self.oauth = oauth
        self.updater = updater
        self.agyUsageTracker = agyUsage
        self.launchAgent = launchAgent
        self.launchAtLogin = launchAgent.isEnabled()
        self.theme = UserDefaults.standard.string(forKey: Self.themeDefaultsKey).flatMap(AppTheme.init) ?? .system
    }

    // MARK: - Lifecycle

    public func start() async {
        guard !started else { return }
        started = true
        await deps.loadCachedAccounts()
        await reloadDerivedState()
        await engine.setOnChange { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prevPictures = Dictionary(self.overview.accounts.map { (String($0.slot), $0.picture) }, uniquingKeysWith: { _, latest in latest })
                var next = snapshot
                if let pending = self.pendingDisplayLayout {
                    next.layout = LayoutBuilder.applying(pending, to: next.layout)
                }
                self.overview = next
                self.alertTracker.evaluate(snapshot: next, enabled: self.usageNotificationsEnabled)
                for acc in snapshot.accounts {
                    let key = String(acc.slot)
                    if prevPictures[key] != acc.picture {
                        self.avatarFailedAt.removeValue(forKey: key)
                        self.avatarMemoryCache.removeValue(forKey: key)
                    }
                    if let data = acc.avatarData {
                        self.avatarMemoryCache[key] = data
                        self.avatarFailedAt.removeValue(forKey: key)
                    }
                }
            }
        }
        await oauth.setOnStateChange { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.oauthState = state
                if case .succeeded(let target, _, _) = state {
                    switch target {
                    case .antigravity:
                        if self.agySyncConfig.enabled && self.agySyncConfig.cloudSyncEnabled {
                            Task { await self.refreshAgyUsage(includeRemote: true) }
                        }
                    case .colab:
                        self.avatarMemoryCache.removeValue(forKey: ColabConstants.avatarSlotKey)
                        self.avatarFailedAt.removeValue(forKey: ColabConstants.avatarSlotKey)
                    }
                }
            }
        }
        if let updater {
            updateStatus = await updater.currentStatus()
            await updater.setOnStatusChange { [weak self] st in
                Task { @MainActor [weak self] in self?.updateStatus = st }
            }
            await updater.start()
        }
        if let agyUsageTracker {
            agyUsage = await agyUsageTracker.currentSnapshot()
            await agyUsageTracker.setOnChange { [weak self] snap in
                Task { @MainActor [weak self] in self?.agyUsage = snap }
            }
            await agyUsageTracker.start()
        }
        await engine.start()
    }

    nonisolated public func shutdown() async {
        await engine.stop()
        await agyUsageTracker?.stop()
        await oauth.cancel()
        await updater?.stop()
        await store.close()
    }

    // MARK: - Refresh, Settings & Layout Intents

    public func refreshAll() async {
        guard !isRefreshingAll else { return }
        isRefreshingAll = true
        defer { isRefreshingAll = false }
        _ = await engine.refreshAll(manual: true)
    }

    public func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
        if visible {
            Task { await engine.refreshStale() }
            if let agyUsageTracker {
                Task { await agyUsageTracker.refreshIfStale() }
            }
        }
    }

    // MARK: - Antigravity Multi-Terminal Token Usage

    public func refreshAgyUsage(includeRemote: Bool = true) async {
        guard let agyUsageTracker else { return }
        agyUsage = await agyUsageTracker.refresh(includeRemote: includeRemote, force: true)
    }

    private func persistAgySyncConfigOptimistically(_ next: AgySyncConfig) async throws {
        let prev = agySyncConfig
        let clean = next.normalized()
        agySyncConfig = clean
        let prior = agyConfigSaveTask
        let writeTask = Task<Error?, Never> { [store] in
            _ = await prior?.value
            do {
                try await clean.save(to: store)
                return nil
            } catch {
                return error
            }
        }
        agyConfigSaveTask = Task { _ = await writeTask.value }
        if let err = await writeTask.value {
            if agySyncConfig == clean { agySyncConfig = prev }
            throw err
        }
    }

    public func saveAgySyncConfig(_ config: AgySyncConfig, refreshNow: Bool = true) async throws {
        let wasCloudEnabled = agySyncConfig.cloudSyncEnabled
        let clean = config.normalized()
        try await persistAgySyncConfigOptimistically(clean)
        if let agyUsageTracker {
            if wasCloudEnabled && !clean.cloudSyncEnabled {
                Task { _ = await agyUsageTracker.disableCloudSyncAndCleanup() }
            } else if refreshNow {
                Task { _ = await agyUsageTracker.refresh(includeRemote: true, force: true) }
            }
        }
    }

    /// Toggles zero-config GCS cloud sync; turning off immediately deletes this Mac's & managed SSH remote shards
    /// (and removes the bucket if empty) and returns a concise toast message.
    /// Pass `baseConfig` to merge unsaved UI drafts in a single SQLite write.
    public func setAgyCloudSyncEnabled(_ enabled: Bool, baseConfig: AgySyncConfig? = nil) async -> String {
        guard !isTogglingAgyCloudSync else { return "" }
        isTogglingAgyCloudSync = true
        defer { isTogglingAgyCloudSync = false }

        var next = (baseConfig ?? agySyncConfig).normalized()
        next.cloudSyncEnabled = enabled
        do {
            try await persistAgySyncConfigOptimistically(next)
        } catch {
            errorMessage = error.localizedDescription
            return error.localizedDescription
        }
        guard let agyUsageTracker else { return enabled ? "Cloud sync on" : "Cloud sync off" }
        if !enabled {
            let res = await agyUsageTracker.disableCloudSyncAndCleanup()
            agyUsage = await agyUsageTracker.currentSnapshot()
            return res.message
        }
        agyUsage = await agyUsageTracker.refresh(includeRemote: true, force: true)
        if let err = agyUsage.status.cloudSyncError, !err.isEmpty {
            return err
        }
        return agyUsage.status.cloudSyncStatus.isEmpty ? "Cloud sync on" : agyUsage.status.cloudSyncStatus
    }

    public func setPreviewAgyUsage(_ snapshot: AgyUsageSnapshot) {
        agyUsage = snapshot
    }

    public func saveSetting(key: String, value: String) async throws {
        guard let spec = SettingsCatalog.fieldSpec(for: key) else { return }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try SettingsCatalog.validate(field: spec, value: trimmed)
        try await store.set(key, value: trimmed)
        await afterSettingsChange(changedKeys: [key])
    }

    public func deleteSetting(key: String) async throws {
        guard SettingsCatalog.fieldSpec(for: key) != nil else { throw SettingValidationError(key: key, message: "unknown setting") }
        try await store.delete(key)
        await afterSettingsChange(changedKeys: [key])
    }

    private func afterSettingsChange(changedKeys: [String]) async {
        await engine.resetCooldown()
        if changedKeys.contains(ProxyResolver.proxySettingKey) { await deps.proxy.invalidate() }
        if changedKeys.contains(AppIconChoice.settingKey) {
            iconChoice = AppIconChoice.normalized((try? await store.get(AppIconChoice.settingKey)) ?? nil)
            onIconChange?(iconChoice)
        }
        await reloadDerivedState()
        await engine.emitOverview()
        let (targets, all) = SettingsCatalog.providersToRefresh(changedKeys: changedKeys)
        if all { await engine.trigger() }
        else if !targets.isEmpty { await engine.trigger(targets) }
    }

    @discardableResult
    public func scheduleDisplayLayoutUpdate(_ layout: StoredLayout, onError: (@MainActor (Error) -> Void)? = nil) -> Task<Void, Never> {
        let clean = layout.validated()
        let encoded: String
        do {
            encoded = try JSONCoding.encodeString(clean)
        } catch {
            onError?(error)
            return Task {}
        }
        layoutRevision &+= 1
        let myRev = layoutRevision
        pendingDisplayLayout = clean
        overview.layout = LayoutBuilder.applying(clean, to: overview.layout)

        let prior = layoutSaveTask
        let writeTask = Task<Error?, Never> { [store] in
            _ = await prior?.value
            do {
                try await store.set(LayoutBuilder.layoutKey, value: encoded)
                return nil
            } catch {
                return error
            }
        }
        layoutSaveTask = Task { _ = await writeTask.value }

        return Task { @MainActor [weak self] in
            let err = await writeTask.value
            guard let self else { return }
            if let err {
                if self.layoutRevision == myRev {
                    self.pendingDisplayLayout = nil
                    await self.engine.emitOverview()
                }
                onError?(err)
                return
            }
            if self.layoutRevision == myRev {
                await self.engine.emitOverview()
                if self.layoutRevision == myRev { self.pendingDisplayLayout = nil }
            }
        }
    }

    public func updateDisplayLayout(_ layout: StoredLayout) async throws {
        var caught: Error?
        await scheduleDisplayLayoutUpdate(layout) { caught = $0 }.value
        if let caught { throw caught }
    }

    // MARK: - Account & OAuth Management

    public func deleteGoogleAccount(slot: Int) async throws {
        guard (1...AntigravityConstants.maxAccounts).contains(slot) else { throw ProviderError.invalidResponse("invalid slot") }
        try await store.delete(AntigravityConstants.refreshKey(slot: slot))
        try? await store.delete(AntigravityConstants.accountKey(slot: slot))
        await deps.flushTokens()
        avatarMemoryCache.removeValue(forKey: String(slot))
        avatarFailedAt.removeValue(forKey: String(slot))
        await engine.resetCooldown()
        await engine.refreshNow("antigravity")
    }

    public func startGoogleOAuth(slot: Int = 1) async {
        do { onOpenURL?(try await oauth.start(target: .antigravity(slot: slot)).url) }
        catch is CancellationError { return }
        catch {
            oauthState = .failed(message: error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    public func startColabOAuth() async {
        do { onOpenURL?(try await oauth.start(target: .colab).url) }
        catch is CancellationError { return }
        catch {
            oauthState = .failed(message: error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    public func cancelOAuth() async {
        await oauth.cancel()
    }

    public func signOutColab() async throws {
        try await store.delete(ColabConstants.refreshKey)
        try? await store.delete(ColabConstants.accountKey)
        try await store.deleteSnapshots(provider: "colab")
        await engine.invalidateProvider("colab")
        await deps.flushTokens(for: .colab)
        avatarMemoryCache.removeValue(forKey: ColabConstants.avatarSlotKey)
        avatarFailedAt.removeValue(forKey: ColabConstants.avatarSlotKey)
        await engine.resetCooldown(["colab"])
        await engine.refreshNow("colab")
    }

    // MARK: - Proxy Probe, Appearance, Updater & Avatars

    public func testProxy(override rawOverride: String? = nil) async {
        guard !isTestingProxy else { return }
        isTestingProxy = true
        defer { isTestingProxy = false }

        let targetConfig: ProxyConfig
        if let rawOverride {
            let trimmed = rawOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            do { try ProxyResolver.validate(trimmed) }
            catch {
                errorMessage = error.localizedDescription
                return
            }
            targetConfig = ProxyResolver.resolve(setting: trimmed)
        } else {
            targetConfig = await deps.proxy.config()
        }

        async let candidatesTask = ProxyResolver.detectLocalProxies(probeTimeout: 3)
        var report = ProxyTestReport(config: targetConfig)
        do {
            let rtt = try await ProxyResolver.probe(config: targetConfig, timeout: 5)
            report.ok = true
            report.latencyMS = Int64((rtt * 1000).rounded())
        } catch { report.error = error.localizedDescription }
        report.candidates = await candidatesTask
        proxyConfig = await deps.proxy.config()
        proxyTestReport = report
    }

    public func setTheme(_ newTheme: AppTheme) {
        theme = newTheme
        UserDefaults.standard.set(newTheme.rawValue, forKey: Self.themeDefaultsKey)
    }

    public func setIconChoice(_ choice: AppIconChoice) async {
        do { try await saveSetting(key: AppIconChoice.settingKey, value: choice.rawValue) }
        catch { errorMessage = error.localizedDescription }
    }

    public func setMenuBarStyle(_ style: MenuBarStyle) async {
        do { try await saveSetting(key: MenuBarStyle.settingKey, value: style.rawValue) }
        catch { errorMessage = error.localizedDescription }
    }

    public func setUsageNotifications(_ enabled: Bool) async {
        if enabled { QuotaAlertTracker.requestPermissionIfNeeded() }
        do { try await saveSetting(key: QuotaAlertTracker.settingKey, value: enabled ? "on" : "off") }
        catch { errorMessage = error.localizedDescription }
    }

    public func refreshLaunchAtLoginState() {
        launchAtLogin = launchAgent.isEnabled()
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try launchAgent.setEnabled(enabled)
            launchAtLogin = launchAgent.isEnabled()
        } catch {
            launchAtLogin = launchAgent.isEnabled()
            errorMessage = error.localizedDescription
        }
    }

    public func checkForUpdates() async { if let updater { updateStatus = await updater.check(manual: true) } }
    public func applyUpdate() async { await runUpdater { try await $0.apply() } }
    public func commitUpdateRestart(appState: [String: JSONValue] = [:]) async { await runUpdater { try await $0.commitRestart(appState: appState) } }

    private func runUpdater(_ action: (UpdateManager) async throws -> Void) async {
        guard let updater else { return }
        do {
            try await action(updater)
            updateStatus = await updater.currentStatus()
        } catch { errorMessage = error.localizedDescription }
    }

    public func consumeStartupHandoff() async -> HandoffPayload? { await updater?.takeStartupHandoff() }

    public func avatarImageData(slotKey: String) -> Data? {
        guard !slotKey.isEmpty else { return nil }
        if let cached = avatarMemoryCache[slotKey] { return cached }
        if let failedAt = avatarFailedAt[slotKey], Date().timeIntervalSince(failedAt) < 60 { return nil }
        if avatarLoadingKeys.insert(slotKey).inserted {
            Task { [weak self] in
                guard let self else { return }
                let data = await self.deps.avatarData(forSlotKey: slotKey)
                self.avatarLoadingKeys.remove(slotKey)
                if let data {
                    self.avatarFailedAt.removeValue(forKey: slotKey)
                    self.avatarMemoryCache[slotKey] = data
                    self.objectWillChange.send()
                } else {
                    self.avatarFailedAt[slotKey] = Date()
                }
            }
        }
        return nil
    }

    public func clearError() { errorMessage = nil }

    private func reloadDerivedState() async {
        let snapshot = await store.allSettingsSnapshot()
        settingsSections = SettingsCatalog.buildSections(storeSnapshot: snapshot)
        proxyConfig = await deps.proxy.config()
        let icon = AppIconChoice.normalized(snapshot[AppIconChoice.settingKey])
        if icon != iconChoice {
            iconChoice = icon
            onIconChange?(icon)
        }
        menuBarStyle = MenuBarStyle.normalized(snapshot[MenuBarStyle.settingKey])
        usageNotificationsEnabled = (snapshot[QuotaAlertTracker.settingKey]?.lowercased() ?? "on") != "off"
        agySyncConfig = AgySyncConfig.from(snapshot: snapshot)
    }
}

import AppKit
import Foundation
import GaugeCore
import GaugeProviders
import GaugeUI

@MainActor
final class GaugeAppDelegate: NSObject, NSApplicationDelegate {
    private var appState: AppState?
    private var router: PopoverRouter?
    private var panelController: PopoverPanelController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let fm = FileManager.default
        let dataDir = (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")).appendingPathComponent("Gauge", isDirectory: true)
        let cacheDir = (fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")).appendingPathComponent("Gauge/updates", isDirectory: true)
        let screenshotDir = ProcessInfo.processInfo.environment["GAUGE_SCREENSHOT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isScreenshot = screenshotDir?.isEmpty == false

        do {
            try fm.createDirectory(at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let key = try KeyStore.loadKey(at: dataDir.appendingPathComponent("gauge.key"))
            let store = try SQLiteStore(path: isScreenshot ? ":memory:" : dataDir.appendingPathComponent("quota.db").path, key: key)
            let proxy = ProxyResolver(store: store)
            let deps = ProviderDeps(store: store, proxy: proxy, browserCookies: ChromeCookieReader())
            let engine = QuotaEngine(store: store, deps: deps, providers: isScreenshot ? [] : ProviderRegistry.allProviders())
            let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
            let updater = UpdateManager(config: .init(currentVersion: version, dataDir: dataDir, cacheDir: cacheDir, enableApply: !isScreenshot) { Task { @MainActor in NSApp.terminate(nil) } }, proxy: proxy)
            let state = AppState(store: store, deps: deps, engine: engine, oauth: OAuthBroker(store: store, deps: deps, engine: engine), updater: updater)
            let nav = PopoverRouter()
            let controller = PopoverPanelController(appState: state, router: nav) { NSApp.terminate(nil) }
            state.onIconChange = { [weak controller] in controller?.updateIcon($0) }
            state.onOpenURL = { NSWorkspace.shared.open($0) }
            self.appState = state
            self.router = nav
            self.panelController = controller

            Task { @MainActor in
                if let outPath = screenshotDir, !outPath.isEmpty {
                    await seedScreenshotFixtures(store: store, deps: deps)
                    await state.start()
                    await engine.emitOverview()
                    try? await PopoverPanelController.exportScreenshots(to: URL(fileURLWithPath: outPath, isDirectory: true), appState: state, router: nav)
                    await state.shutdown()
                    NSApp.terminate(nil)
                    return
                }
                let (snaps, keys) = await (store.snapshots(), store.keys())
                let freshInstall = snaps.isEmpty && keys.isEmpty
                var reopenAfterUpdate = false
                if let handoff = await state.consumeStartupHandoff() {
                    if case .bool(true) = handoff.appState["popover_open"] { reopenAfterUpdate = true }
                    nav.restoreHandoff(handoff)
                }
                await state.start()
                controller.updateIcon(state.iconChoice)
                if freshInstall || reopenAfterUpdate {
                    try? await Task.sleep(for: .milliseconds(350))
                    controller.showPopover()
                }
            }
        } catch {
            fputs("Gauge startup failed: \(error.localizedDescription)\n", stderr)
            NSApp.terminate(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        panelController?.handleReopen()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard let state = appState else { return }
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            await state.shutdown()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2)
    }

    private func seedScreenshotFixtures(store: SQLiteStore, deps: ProviderDeps) async {
        let now = Date(), t = now.addingTimeInterval(-60)
        let s: (String, Double, TimeInterval) -> QuotaSeries = { QuotaSeries(label: $0, remaining: $1, total: 100, unit: "%", resetAt: now.addingTimeInterval($2)) }
        await deps.setAccounts([QuotaAccount(slot: 1, email: "demo@example.com", name: "Gauge Demo", tier: "Ultra 5x", primary: true, oauth: true, ideEmail: "demo@example.com", signInEmail: "demo@example.com", ideUp: true)])
        let fixtures: [(String, [QuotaSnapshot])] = [
            ("antigravity", [
                QuotaSnapshot(provider: "antigravity", metric: "gemini_models", label: "Antigravity · Gemini", remaining: 100, total: 100, unit: "%", series: [s("5-hour", 100, 17340), s("weekly", 100, 601200)], status: .ok, updatedAt: t),
                QuotaSnapshot(provider: "antigravity", metric: "claude_models", label: "Antigravity · Claude & GPT", remaining: 100, total: 100, unit: "%", series: [s("5-hour", 100, 17700), s("weekly", 100, 601200)], status: .ok, updatedAt: t),
            ]),
            ("google-flow", [QuotaSnapshot(provider: "google-flow", metric: "flow_credits", label: "Flow credits", remaining: 10050, total: 12000, unit: "credits", account: "demo@example.com", resetAt: now.addingTimeInterval(2458800), status: .ok, updatedAt: t)]),
            ("colab", [QuotaSnapshot(provider: "colab", metric: "compute_units", label: "Colab", remaining: 1042, total: 1200, unit: "units", account: "demo@example.com", status: .ok, updatedAt: t)]),
            ("commandcode", [
                QuotaSnapshot(provider: "commandcode", metric: "plan", label: "Plan", remaining: 60, total: 100, unit: "%", series: [s("5-hour", 95, 480), s("Weekly", 60, 72120)], status: .ok, updatedAt: t),
                QuotaSnapshot(provider: "commandcode", metric: "credits", label: "Credits", remaining: 41.3, total: 100, unit: "credits", status: .ok, updatedAt: t),
            ]),
            ("opendesign", [QuotaSnapshot(provider: "opendesign", metric: "plan", label: "Plan", remaining: 84, total: 100, unit: "%", account: "lisongjianshuai", series: [s("5-hour", 100, 600), s("Weekly", 84, 83400)], status: .ok, updatedAt: t)]),
        ]
        for (prov, list) in fixtures {
            try? await store.putSnapshots(provider: prov, snapshots: list)
            try? await store.putRun(ProviderRunState(provider: prov, status: .ok, lastRun: t))
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = GaugeAppDelegate()
app.delegate = delegate
app.run()

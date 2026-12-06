import Foundation
import GaugeCore
import SwiftUI

@MainActor
enum SettingsHelper {
    private static let titles = ["antigravity": "Antigravity", "google-flow": "Google Flow", "colab": "Google Colab", "commandcode": "Command Code", "opendesign": "Open Design", "gcp-billing": "GCP Billing", "gcp-monitoring": "GCP Monitoring"]
    static func section(for id: String, in app: AppState) -> SettingSectionState? { app.settingsSections.first(where: { $0.id == id }) ?? app.settingsSections.first(where: { $0.id == GaugeFormat.baseGroupID(id) }) }
    static func group(for id: String, in app: AppState) -> LayoutGroup? { app.overview.layout.first(where: { $0.id == id }) }
    static func runs(for provs: [String], in app: AppState) -> [ProviderRunState] { provs.compactMap { n in app.overview.runs.first(where: { $0.provider == n }) } }
    static func worstRun(for provs: [String], in app: AppState) -> ProviderRunState? { runs(for: provs, in: app).min { GaugeFormat.severityRank($0.status) < GaugeFormat.severityRank($1.status) } }
    static func isSetUp(_ g: LayoutGroup, in app: AppState) -> Bool { GaugeFormat.instanceSlot(of: g.id) != nil || !g.items.isEmpty || runs(for: g.providers, in: app).contains { [.ok, .warning, .error, .expiredAuth].contains($0.status) } }
    static func configuredGroups(in app: AppState) -> [LayoutGroup] { app.overview.layout.filter { section(for: $0.id, in: app) != nil && isSetUp($0, in: app) } }
    static func displayTitle(for g: LayoutGroup, section: SettingSectionState?) -> String { (GaugeFormat.instanceSlot(of: g.id) != nil && !GaugeFormat.isGoogleGroup(g.id)) ? (section?.title ?? g.title) : g.title }
    static func titleOfProvider(_ name: String, in app: AppState) -> String { app.overview.providers.first(where: { $0.name == name && !$0.title.isEmpty })?.title ?? titles[name] ?? name }
    static func statusWord(_ s: QuotaStatus) -> String { [.ok: "Live", .warning: "Low", .running: "Syncing", .unconfigured: "Not set up", .expiredAuth: "Expired", .error: "Error", .idle: "Ready"][s] ?? "Ready" }
    static func providers(for id: String, section: SettingSectionState?, in app: AppState) -> [String] {
        if let g = group(for: id, in: app), !g.providers.isEmpty { return g.providers }
        return GaugeFormat.isGoogleExtraSlot(id) ? ["antigravity"] : (id == LayoutBuilder.sessionGroupID ? ["google-flow", "colab"] : (section?.providers ?? []))
    }
    static func googleAccount(for id: String, in app: AppState) -> QuotaAccount? {
        let g = group(for: id, in: app), slot = (g?.slot ?? 0) > 0 ? g!.slot : (GaugeFormat.isGoogleExtraSlot(id) ? Int(id.dropFirst(7)) ?? 1 : (id == "google" ? 1 : 0))
        guard slot > 0 else { return nil }
        if let acc = app.overview.accounts.first(where: { $0.slot == slot }) { return acc }
        if let g, !g.email.isEmpty || !g.accountName.isEmpty || !g.detail.isEmpty { return QuotaAccount(slot: slot, email: g.email, name: g.accountName, tier: g.detail) }
        return QuotaAccount(slot: slot)
    }
    static func issueInfo(for provs: [String], in app: AppState) -> (status: QuotaStatus, text: String)? {
        let cookiesOn = browserCookiesEnabled(in: app)
        let rank: (ProviderRunState) -> Int = { GaugeFormat.isAutoCookiePause(provider: $0.provider, status: $0.status, error: $0.error, browserCookiesEnabled: cookiesOn) ? GaugeFormat.severityRank(.warning) : GaugeFormat.severityRank($0.status) }
        guard let r = runs(for: provs, in: app).filter({ [.expiredAuth, .error, .unconfigured].contains($0.status) }).min(by: { rank($0) < rank($1) }) else { return nil }
        if r.provider == "antigravity" && r.status == .unconfigured && app.overview.sources["antigravity"] == "ide_offline" && provs.contains("antigravity") { return (.unconfigured, "IDE not running") }
        let who = provs.count > 1 ? titleOfProvider(r.provider, in: app).replacingOccurrences(of: #"^(Google|GCP)\s+"#, with: "", options: .regularExpression) + " " : ""
        let cap: (String) -> String = { s in s.first.map { String($0).uppercased() + s.dropFirst() } ?? s }
        if GaugeFormat.isAutoCookiePause(provider: r.provider, status: r.status, error: r.error, browserCookiesEnabled: cookiesOn) { return (.warning, cap("\(who)cookie paused")) }
        return (r.status, cap(r.status == .expiredAuth ? "\(who)sign-in expired" : (r.status == .unconfigured ? (provs.count > 1 ? "\(who)not set up" : "Not set up") : "\(who)error")))
    }
    static func sourceCode(for g: LayoutGroup, in app: AppState) -> (text: String, isPlan: Bool) {
        if g.id == LayoutBuilder.sessionGroupID { return ("CHROME", false) }
        if GaugeFormat.isOAuthSlot(g.id) {
            let tier = !g.detail.isEmpty ? g.detail : (googleAccount(for: g.id, in: app)?.tier ?? "")
            return tier.isEmpty ? (g.id == "google" ? "IDE" : "OAUTH", false) : (tier, true)
        }
        let base = GaugeFormat.baseGroupID(g.id)
        return base == "gcp" ? ("GCP", false) : ((base == "commandcode" || base == "opendesign") ? ("", false) : (base.uppercased(), false))
    }
    static func metricSummary(for g: LayoutGroup, providers: [String], in app: AppState) -> String {
        let active = g.items.filter { !$0.hidden }, pool = active.isEmpty ? g.items : active
        let snaps = pool.compactMap { it in app.overview.quotas.first(where: { $0.provider == it.provider && $0.metric == it.metric }) }
        let allSeries: [QuotaSeries] = snaps.flatMap { $0.series.isEmpty ? [QuotaSeries(label: $0.label, remaining: $0.remaining, total: $0.total, unit: $0.unit)] : $0.series }
        let minPct = allSeries.filter { ($0.unit.isEmpty || $0.unit == "%") && $0.total > 0 }.map { max(0, min(100, ($0.remaining / $0.total) * 100)) }.min()
        let cards = pool.count > 1 ? "\(pool.count) cards" : ""
        if let minPct { return ["\(Int(minPct.rounded()))% left", cards].filter { !$0.isEmpty }.joined(separator: " · ") }
        if let first = snaps.first { return ["\(GaugeFormat.number(first.remaining, unit: first.unit)) \(first.unit)".trimmingCharacters(in: .whitespaces), cards].filter { !$0.isEmpty }.joined(separator: " · ") }
        return statusWord(worstRun(for: providers, in: app)?.status ?? .idle)
    }
    static func saveLayout(groups: [LayoutGroup], in app: AppState, router: PopoverRouter) {
        let stored = StoredLayout(groups: groups.map { StoredGroup(id: $0.id, hidden: $0.hidden, items: $0.items.map { StoredItem(id: $0.id, hidden: $0.hidden) }) })
        Task { do { try await app.updateDisplayLayout(stored) } catch { router.showToast(error.localizedDescription) } }
    }
    static func toggleGroupVisibility(id: String, visible: Bool, in app: AppState, router: PopoverRouter) {
        saveLayout(groups: app.overview.layout.map { g in
            var copy = g
            if copy.id == id { copy.hidden = !visible }
            return copy
        }, in: app, router: router)
    }
}

struct GroupBadge: View {
    let group: LayoutGroup
    var large = false
    @ObservedObject var appState: AppState
    @Environment(\.gaugePalette) private var p
    var body: some View {
        let slotKey = group.id == LayoutBuilder.sessionGroupID ? AntigravityConstants.sessionAvatarSlot : (group.avatarSlotKey.isEmpty ? (group.slot > 0 ? String(group.slot) : "") : group.avatarSlotKey)
        if GaugeFormat.isGoogleGroup(group.id), group.hasPicture, !slotKey.isEmpty {
            let tier = GaugeFormat.isOAuthSlot(group.id) ? (!group.detail.isEmpty ? group.detail : (SettingsHelper.googleAccount(for: group.id, in: appState)?.tier ?? "")) : ""
            GoogleAvatarView(slotKey: slotKey, name: group.accountName, email: group.email, tier: tier, size: large ? 34 : 26, appState: appState)
        } else { p.sourceBadge(group.id, large: large) }
    }
}

struct SettingsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var router: PopoverRouter
    let now: Date
    let onCycleTheme: () -> Void
    @ViewState private var refreshingCurrent = false
    @ViewState private var reorderAccounts = false
    @Environment(\.gaugePalette) private var p

    private var navMeta: (depth: Int, title: String, parent: String?, providers: [String]) {
        switch router.route {
        case .root: return (0, "Settings", nil, [])
        case .add: return (1, "Add Subscription", "Settings", [])
        case .addInstance(let prov): return (2, "New \(SettingsHelper.section(for: prov, in: appState)?.title ?? prov)", "Add Subscription", [])
        case .section(let id, _):
            let sec = SettingsHelper.section(for: id, in: appState), g = SettingsHelper.group(for: id, in: appState)
            return (1, (g?.title.isEmpty == false ? g!.title : sec?.title) ?? id, "Settings", SettingsHelper.providers(for: id, section: sec, in: appState))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            settingsHeader
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 10) {
                        switch router.route {
                        case .root: rootIndexView
                        case .section(let id, let tab): SourceDetailView(groupID: id, activeTab: tab, appState: appState, router: router, now: now)
                        case .add: AddSubscriptionView(appState: appState, router: router)
                        case .addInstance(let prov): AddInstanceView(provider: prov, appState: appState, router: router)
                        }
                    }
                    .padding(.init(top: 2, leading: 12, bottom: 10, trailing: 12))
                    .background(GeometryReader { Color.clear.preference(key: PopoverHeightKey.self, value: $0.size.height + 84) })
                }
                .onAppear { consumePendingScroll(proxy) }
                .onChange(of: router.pendingPrefScroll) { _ in consumePendingScroll(proxy) }
            }
            .frame(maxHeight: .infinity)
        }
    }
    private func consumePendingScroll(_ proxy: ScrollViewProxy) {
        guard let target = router.pendingPrefScroll, router.route == .root, router.rootTab == .preferences else { return }
        router.pendingPrefScroll = nil
        Task { @MainActor in await Task.yield(); withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(target, anchor: .top) } }
    }

    private var settingsHeader: some View {
        let meta = navMeta
        return HStack(spacing: 8) {
            HeaderIconButton(systemName: "chevron.left", helpText: meta.depth == 0 ? "Back to Usage" : "Back to \(meta.parent ?? "Settings")") {
                reorderAccounts = false
                router.back()
            }
            VStack(alignment: .leading, spacing: 1) {
                if let parent = meta.parent, meta.depth > 0 {
                    Button { router.back() } label: { Text(parent.uppercased()).font(GaugeFont.sans(9.5, weight: .semibold)).tracking(0.8).foregroundColor(p.faint) }.buttonStyle(.plain)
                }
                Text(meta.title).font(GaugeFont.sans(meta.depth > 0 ? 14 : 14.5, weight: .semibold)).tracking(-0.2).foregroundColor(p.text).lineLimit(1)
            }
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                if meta.depth == 0 { HeaderIconButton(systemName: GaugeFormat.themeIcon(appState.theme), helpText: "Switch theme", action: onCycleTheme) }
                if !meta.providers.isEmpty {
                    HeaderIconButton(systemName: "arrow.clockwise", helpText: "Refresh source", spinning: appState.isPopoverVisible && refreshingCurrent, accentColor: p.text) { refreshProviders(meta.providers) }.disabled(refreshingCurrent)
                }
                if meta.depth > 0 { HeaderIconButton(systemName: "house", helpText: "Back to Usage") { router.closeSettings() } }
            }
        }
        .padding(.init(top: 10, leading: 12, bottom: 8, trailing: 12))
    }

    private func refreshProviders(_ providers: [String]) {
        guard !refreshingCurrent else { return }
        refreshingCurrent = true
        let start = ContinuousClock.now
        Task {
            var anyErr: String?
            for prov in providers {
                let (run, err) = await appState.engine.runOnce(name: prov, manual: true)
                if let err { if case EngineError.cooldown = err { anyErr = anyErr ?? "cooldown" } else { anyErr = run.error.isEmpty ? err.localizedDescription : run.error } }
            }
            if ContinuousClock.now - start < .milliseconds(800) { try? await Task.sleep(for: .milliseconds(800) - (ContinuousClock.now - start)) }
            refreshingCurrent = false
            router.showToast(anyErr == nil ? "Refreshed" : (anyErr == "cooldown" ? "Recently refreshed; try in a moment" : "Still failing; check status"))
        }
    }
    @ViewBuilder
    private var rootIndexView: some View {
        let groups = SettingsHelper.configuredGroups(in: appState)
        BentoSegmentedBar(items: [(.accounts, "Accounts", groups.count), (.preferences, "Preferences", nil)], selection: $router.rootTab)
        if router.rootTab == .accounts { accountsTab(groups: groups) } else { PreferencesSectionView(appState: appState, router: router) }
    }
    @ViewBuilder
    private func accountsTab(groups: [LayoutGroup]) -> some View {
        if let alert = groups.compactMap({ g -> (String, String, String, String)? in
            let sec = SettingsHelper.section(for: g.id, in: appState)
            guard let issue = SettingsHelper.issueInfo(for: SettingsHelper.providers(for: g.id, section: sec, in: appState), in: appState), issue.status == .expiredAuth || issue.status == .error else { return nil }
            return (g.id, SettingsHelper.displayTitle(for: g, section: sec), issue.text, issue.status == .expiredAuth ? "Re-auth" : "Fix")
        }).first {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(alert.1) · \(alert.2)").font(GaugeFont.sans(12, weight: .semibold)).foregroundColor(p.danger).lineLimit(1)
                    Text("Open configuration to restore quota updates.").font(GaugeFont.sans(11)).foregroundColor(p.muted).lineLimit(1)
                }
                Spacer(minLength: 4)
                p.btn(alert.3, .danger) { router.navigate(to: .section(id: alert.0, tab: .config)) }
            }
            .padding(.horizontal, 12).padding(.vertical, 10).bentoSurface(p.danger.opacity(0.11), border: p.danger.opacity(0.18), radius: 12)
        }
        HStack {
            p.sectionHeader("SUBSCRIPTIONS")
            Spacer()
            HStack(spacing: 6) {
                if groups.count > 1 { p.reorderToggle($reorderAccounts) }
                Button("+ Add") {
                    reorderAccounts = false
                    router.navigate(to: .add)
                }
                .buttonStyle(.plain).font(GaugeFont.sans(11, weight: .semibold)).foregroundColor(p.text)
                .padding(.horizontal, 9).frame(height: 22).background(p.surface).overlay(Capsule().strokeBorder(p.lineStrong, lineWidth: 1)).clipShape(Capsule())
            }
        }
        if groups.isEmpty {
            BentoCard(padded: true) {
                Text("No subscriptions connected").font(GaugeFont.sans(13, weight: .semibold)).foregroundColor(p.text)
                Text("Connect Google AI, Command Code, Open Design, or GCP to track usage right from the menu bar.").font(GaugeFont.sans(11.5)).foregroundColor(p.muted)
                p.btn("+ Add subscription", .primary, small: false) { router.navigate(to: .add) }
            }
        } else if reorderAccounts {
            p.listCard(groups) { idx, g in
                let title = SettingsHelper.displayTitle(for: g, section: SettingsHelper.section(for: g.id, in: appState))
                let sub = !g.email.isEmpty ? g.email : (!g.accountName.isEmpty ? g.accountName : SettingsHelper.sourceCode(for: g, in: appState).text)
                HStack(spacing: 10) {
                    GroupBadge(group: g, appState: appState)
                    p.rowLabel(title, sub, singleLine: true)
                    Spacer(minLength: 4)
                    p.orderArrows(canUp: idx > 0, canDown: idx < groups.count - 1) { moveGroup(id: g.id, delta: $0) }
                    Toggle("", isOn: Binding(get: { !g.hidden }, set: { SettingsHelper.toggleGroupVisibility(id: g.id, visible: $0, in: appState, router: router) }))
                        .toggleStyle(CarbonSwitchStyle()).labelsHidden()
                }
                .bentoRowPad().opacity(g.hidden ? 0.56 : 1)
            }
            Text("Order here controls how subscriptions stack in the Overview popover.").font(GaugeFont.sans(11)).foregroundColor(p.faint).padding(.horizontal, 2)
        } else {
            VStack(spacing: 8) {
                ForEach(Array(buildBentoRows(groups: groups).enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 8) { ForEach(row, id: \.id) { accountBentoCard($0) } }
                }
            }
        }
    }
    private func moveGroup(id: String, delta: Int) {
        var reordered = SettingsHelper.configuredGroups(in: appState)
        guard let idx = reordered.firstIndex(where: { $0.id == id }), reordered.indices.contains(idx + delta) else { return }
        reordered.insert(reordered.remove(at: idx), at: idx + delta)
        let ids = Set(reordered.map(\.id))
        var it = reordered.makeIterator()
        SettingsHelper.saveLayout(groups: appState.overview.layout.map { ids.contains($0.id) ? (it.next() ?? $0) : $0 }, in: appState, router: router)
    }
    private func buildBentoRows(groups: [LayoutGroup]) -> [[LayoutGroup]] {
        var wide = groups.map { GaugeFormat.isGoogleGroup($0.id) || !$0.email.isEmpty || (GaugeFormat.isOAuthSlot($0.id) && !(SettingsHelper.googleAccount(for: $0.id, in: appState)?.email.isEmpty ?? true)) }
        var run = 0
        for i in wide.indices {
            if wide[i] {
                if run % 2 == 1 { wide[i - 1] = true }
                run = 0
            } else { run += 1 }
        }
        if run % 2 == 1 { wide[wide.count - 1] = true }
        var rows: [[LayoutGroup]] = [], pending: LayoutGroup?
        for (i, g) in groups.enumerated() {
            if wide[i] {
                if let prev = pending { rows.append([prev]) }
                pending = nil
                rows.append([g])
            } else if let prev = pending {
                rows.append([prev, g])
                pending = nil
            } else { pending = g }
        }
        return pending.map { rows + [[$0]] } ?? rows
    }

    private func accountBentoCard(_ g: LayoutGroup) -> some View {
        let sec = SettingsHelper.section(for: g.id, in: appState), provs = SettingsHelper.providers(for: g.id, section: sec, in: appState)
        let acc = GaugeFormat.isOAuthSlot(g.id) ? SettingsHelper.googleAccount(for: g.id, in: appState) : nil
        let email = !g.email.isEmpty ? g.email : (acc?.email ?? ""), issue = SettingsHelper.issueInfo(for: provs, in: appState)
        let code = SettingsHelper.sourceCode(for: g, in: appState), metric = SettingsHelper.metricSummary(for: g, providers: provs, in: appState)
        let (subText, subColor): (String, Color) = {
            if let dup = acc?.duplicateOf, dup > 0 { return ("Same as \(dup == 1 ? "the IDE account" : "account \(dup)")", p.muted) }
            if let issue { return (issue.text, issue.status == .warning ? p.warn : (issue.status == .unconfigured ? p.muted : p.danger)) }
            if g.id == LayoutBuilder.sessionGroupID && !email.isEmpty { return (email, p.muted) }
            return (!email.isEmpty ? (metric.isEmpty ? email : "\(email) · \(metric)") : metric, p.muted)
        }()
        return Button { router.navigate(to: .section(id: g.id, tab: .cards)) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    HStack(spacing: 7) {
                        GroupBadge(group: g, appState: appState)
                        if !code.text.isEmpty { if code.isPlan { PlanPillView(text: code.text, compact: true) } else { p.tag(code.text) } }
                    }
                    Spacer(minLength: 4)
                    statusBadge(group: g, providers: provs, issue: issue)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(SettingsHelper.displayTitle(for: g, section: sec)).font(GaugeFont.sans(13, weight: .semibold)).tracking(-0.15).foregroundColor(p.text).lineLimit(1)
                    Text(subText).font(GaugeFont.sans(11)).foregroundColor(subColor).lineLimit(1)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading).bentoSurface(p.surface, border: p.line, radius: 13).opacity(g.hidden ? 0.62 : 1)
        }.buttonStyle(.plain)
    }
    @ViewBuilder
    private func statusBadge(group g: LayoutGroup, providers: [String], issue: (status: QuotaStatus, text: String)?) -> some View {
        if g.hidden { p.pill("Hidden") }
        else if let issue {
            p.pill(issue.status == .expiredAuth ? "Expired" : (issue.status == .error ? "Error" : (issue.status == .warning ? "Paused" : "Offline")),
                   (issue.status == .expiredAuth || issue.status == .error) ? .err : (issue.status == .warning ? .warn : .neutral))
        } else {
            let st = SettingsHelper.worstRun(for: providers, in: appState)?.status ?? .idle
            if st == .ok { Circle().fill(p.ok).frame(width: 6, height: 6).padding(2.5).background(p.ok.opacity(0.14)).clipShape(Circle()).help("Live") }
            else { p.pill(st == .warning ? "Low" : (st == .running ? "Syncing" : SettingsHelper.statusWord(st)), st == .warning ? .warn : (st == .running ? .ink : .neutral)) }
        }
    }
}
private struct AddSubscriptionView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var router: PopoverRouter
    @Environment(\.gaugePalette) private var p
    private func slotStats(_ prov: String, secret: String) -> (primary: Bool, total: Int, full: Bool) {
        let primary = (SettingsHelper.section(for: prov, in: appState)?.fields.first(where: { $0.spec.key == secret })?.configured == true)
            || (SettingsHelper.group(for: prov, in: appState).map { SettingsHelper.isSetUp($0, in: appState) } ?? false)
            || SettingsHelper.worstRun(for: [prov], in: appState)?.status == .ok
        let extras = appState.overview.layout.filter { $0.id.hasPrefix("\(prov)-") }.count
        return (primary, (primary ? 1 : 0) + extras, appState.overview.layout.filter { $0.id == prov || $0.id.hasPrefix("\(prov)-") }.count >= InstanceRegistry.maxInstances && primary)
    }
    var body: some View {
        let accounts = appState.overview.accounts
        let gCount = max(accounts.count, SettingsHelper.group(for: "google", in: appState).map { SettingsHelper.isSetUp($0, in: appState) ? 1 : 0 } ?? 0)
        let cc = slotStats("commandcode", secret: "commandcode_api_key"), od = slotStats("opendesign", secret: "opendesign_control_key")
        let gcpSec = SettingsHelper.section(for: "gcp", in: appState)
        let gcpReady = (gcpSec?.fields.first(where: { $0.spec.key == "gcp_project_id" })?.configured == true) && (gcpSec?.fields.first(where: { $0.spec.key == "gcp_billing_table" })?.configured == true)
        let gcpSetUp = SettingsHelper.group(for: "gcp", in: appState).map { SettingsHelper.isSetUp($0, in: appState) } ?? false
        Text("Connect a new provider or add another account slot.").font(GaugeFont.sans(11)).foregroundColor(p.faint).padding(.horizontal, 2)
        BentoCard {
            addRow("google", "Google AI Account", "Antigravity quota via Google sign-in", gCount > 0 ? "\(gCount)/3" : "NEW", disabled: accounts.count >= AntigravityConstants.maxAccounts) {
                guard let nextSlot = [1, 2, 3].first(where: { !Set(accounts.map(\.slot)).contains($0) }) else {
                    router.showToast("Three accounts is the limit")
                    return
                }
                router.oauthFromAddFlow = true
                router.showToast("Finish sign-in in your browser")
                Task { await appState.startGoogleOAuth(slot: nextSlot) }
            }
            p.divider()
            addRow("commandcode", "Command Code", "5-hour & weekly plan windows", cc.total > 0 ? "\(cc.total)/3" : "NEW", disabled: cc.full) { router.navigate(to: cc.primary ? .addInstance(provider: "commandcode") : .section(id: "commandcode", tab: .config)) }
            p.divider()
            addRow("opendesign", "Open Design", "Design Plan & USD balance", od.total > 0 ? "\(od.total)/3" : "NEW", disabled: od.full) { router.navigate(to: od.primary ? .addInstance(provider: "opendesign") : .section(id: "opendesign", tab: .config)) }
            p.divider()
            addRow("gcp", "Google Cloud", "BigQuery billing & Gemini API", gcpSetUp ? "LIVE" : "NEW", disabled: false) { router.navigate(to: .section(id: "gcp", tab: gcpReady ? .cards : .config)) }
        }
    }
    private func addRow(_ id: String, _ title: String, _ sub: String, _ tag: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                p.sourceBadge(id)
                p.rowLabel(title, sub, singleLine: true)
                Spacer(minLength: 4)
                p.tag(tag)
                if !disabled { Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundColor(p.faint.opacity(0.65)) }
            }
            .bentoRowPad().contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.48 : 1)
    }
}
private struct AddInstanceView: View {
    let provider: String
    @ObservedObject var appState: AppState
    @ObservedObject var router: PopoverRouter
    @ViewState private var nameText = ""
    @ViewState private var secretText = ""
    @ViewState private var submitting = false
    @Environment(\.gaugePalette) private var p
    var body: some View {
        let sec = SettingsHelper.section(for: provider, in: appState), secretField = sec?.fields.first(where: { $0.spec.kind == .secret })
        BentoCard(padded: true) {
            HStack(spacing: 10) {
                p.sourceBadge(provider, large: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("New \(sec?.title ?? provider)").font(GaugeFont.sans(13.5, weight: .semibold)).foregroundColor(p.text)
                    Text("Tracked as its own card group in Overview.").font(GaugeFont.sans(11)).foregroundColor(p.muted)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Account name").font(GaugeFont.sans(11.5, weight: .semibold)).foregroundColor(p.text)
                TextField("e.g. Work or Studio", text: $nameText).font(GaugeFont.sans(12)).bentoInput(p).onSubmit { createAccount() }
            }
            VStack(alignment: .leading, spacing: 4) {
                (Text(secretField?.spec.label ?? "API key").fontWeight(.semibold).foregroundColor(p.text) + Text(" (optional)").foregroundColor(p.faint)).font(GaugeFont.sans(11.5))
                SecureField(secretField?.spec.placeholder ?? "", text: $secretText).font(GaugeFont.sans(12)).bentoInput(p).onSubmit { createAccount() }
                Text("Stored encrypted on this device. You can add or replace it later.").font(GaugeFont.sans(11)).foregroundColor(p.faint)
            }
            HStack(spacing: 6) {
                Spacer()
                p.btn("Cancel", small: false) { router.back() }
                p.btn("Add account", .primary, small: false, disabled: submitting) { createAccount() }
            }.padding(.top, 2)
        }.onAppear { router.isEditingInput = true }.onDisappear { router.isEditingInput = false }
    }
    private func createAccount() {
        let trimmed = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            router.showToast("Give the account a name first")
            return
        }
        submitting = true
        let secret = secretText.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let slot = try await appState.createInstance(provider: provider, name: trimmed)
                if !secret.isEmpty, let spec = InstanceRegistry.spec(for: provider) {
                    try await appState.saveSetting(key: InstanceRegistry.instanceKey(base: spec.baseKey, slot: slot), value: secret)
                }
                router.showToast("Added \(trimmed)")
                router.navigate(to: .section(id: "\(provider)-\(slot)", tab: .cards), resetToRoot: true)
            } catch {
                router.showToast(error.localizedDescription)
                submitting = false
            }
        }
    }
}

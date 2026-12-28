import Foundation
import GaugeCore
import SwiftUI

struct PopoverHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

public struct PopoverRootView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var router: PopoverRouter
    var standaloneCard: Bool
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var contentHeight: CGFloat = 560
    @ViewState private var manualRefreshing = false
    @ViewState private var updateClickedAt: Date?
    @ViewState private var updateCommitting = false
    @ViewState private var lastUpdateError = ""

    public init(appState: AppState, router: PopoverRouter, standaloneCard: Bool = false) {
        self.appState = appState
        self.router = router
        self.standaloneCard = standaloneCard
    }

    private var effectiveScheme: ColorScheme { appState.theme == .light ? .light : (appState.theme == .dark ? .dark : systemScheme) }
    private var isRefreshing: Bool { manualRefreshing || !appState.overview.refreshing.isEmpty }
    private var isOAuthWaiting: Bool {
        if case .waiting = appState.oauthState { return true }
        return false
    }

    public var body: some View {
        Group {
            if appState.isPopoverVisible { TimelineView(.periodic(from: .now, by: 1.0)) { shellContent(now: $0.date) } }
            else { shellContent(now: Date()) }
        }
        .preferredColorScheme(appState.theme == .system ? nil : effectiveScheme)
        .onChange(of: appState.isPopoverVisible) { if !$0 { router.clearTransientOnHide() } }
        .onChange(of: appState.oauthState) { state in
            switch state {
            case .succeeded(let target, _, let msg):
                let clean = msg.replacingOccurrences(of: #" You can close this tab.*$"#, with: "", options: .regularExpression)
                let fallback = target == .colab ? "Google Colab connected" : "Google account connected"
                router.showToast(clean.isEmpty ? fallback : clean)
                if router.oauthFromAddFlow {
                    router.oauthFromAddFlow = false
                    router.closeSettings()
                }
            case .failed(let msg):
                router.oauthFromAddFlow = false
                router.showToast("Sign-in failed: \(msg)")
            case .idle, .waiting: break
            }
        }
        .onChange(of: appState.updateStatus) { u in
            if u.state == .error, !u.error.isEmpty, u.error != lastUpdateError {
                lastUpdateError = u.error
                router.showToast("Update failed: \(u.error)")
            } else if u.state != .error { lastUpdateError = "" }
            if u.state == .readyToRestart, !updateCommitting, let clicked = updateClickedAt, Date().timeIntervalSince(clicked) <= 8, !router.isEditingInput, !isOAuthWaiting {
                updateClickedAt = nil
                commitRestart()
            }
        }
        .onChange(of: appState.errorMessage) { msg in
            if let msg, !msg.isEmpty {
                router.showToast(msg)
                appState.clearError()
            }
        }
    }

    private func shellContent(now: Date) -> some View {
        let p = GaugePalette.forScheme(effectiveScheme)
        return ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                if router.isSettingsOpen {
                    SettingsView(appState: appState, router: router, now: now, updateCommitting: updateCommitting, onCycleTheme: cycleTheme, onUpdateAction: handleUpdatePillTap)
                } else {
                    overviewHeader(p)
                    ScrollView(.vertical, showsIndicators: false) {
                        OverviewContentView(appState: appState, router: router, now: now)
                            .background(GeometryReader { Color.clear.preference(key: PopoverHeightKey.self, value: $0.size.height + 84) })
                    }
                    .frame(maxHeight: .infinity)
                }
                SyncFooterView(appState: appState, router: router, now: now, isRefreshing: isRefreshing, animatePulse: appState.isPopoverVisible && !reduceMotion)
            }
            .padding(router.isSettingsOpen ? 0 : 8)
            .frame(width: 372, height: standaloneCard ? nil : contentHeight)
            .background(p.bg.ignoresSafeArea())
            if let toast = router.toastMessage {
                Text(toast).font(GaugeFont.sans(12, weight: .medium)).foregroundColor(p.bg).lineLimit(2).multilineTextAlignment(.center)
                    .padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: 344).background(p.text).clipShape(RoundedRectangle(cornerRadius: 10))
                    .shadow(color: .black.opacity(p.isDark ? 0.35 : 0.14), radius: 10, y: 4).padding(.bottom, 34).allowsHitTesting(false).transition(.opacity)
            }
        }
        .environment(\.gaugePalette, p)
        .clipShape(RoundedRectangle(cornerRadius: standaloneCard ? 12 : 0))
        .overlay { if standaloneCard { RoundedRectangle(cornerRadius: 12).strokeBorder(p.line, lineWidth: 1) } }
        .onPreferenceChange(PopoverHeightKey.self) { measured in
            guard measured > 40 else { return }
            let clamped = max(PopoverPanelController.minHeight, min(PopoverPanelController.maxHeight, ceil(measured)))
            if abs(clamped - contentHeight) > 1 { contentHeight = clamped }
        }
    }
    private func overviewHeader(_ p: GaugePalette) -> some View {
        HStack(spacing: 8) {
            GaugeBrandMark(choice: appState.iconChoice, size: 22)
            Text("Gauge").font(GaugeFont.sans(14, weight: .semibold)).tracking(-0.15).foregroundColor(p.text)
            updatePill(p)
            Spacer(minLength: 4)
            HStack(spacing: 6) {
                HeaderIconButton(systemName: GaugeFormat.themeIcon(appState.theme), helpText: "Theme: \(GaugeFormat.themeLabel(appState.theme))", action: cycleTheme)
                HeaderIconButton(systemName: "arrow.clockwise", helpText: isRefreshing ? "Refreshing…" : "Refresh", spinning: appState.isPopoverVisible && isRefreshing, action: triggerManualRefresh).disabled(manualRefreshing)
                HeaderIconButton(systemName: "gearshape.fill", helpText: "Settings") { router.openSettings() }
            }
        }.padding(.init(top: 8, leading: 6, bottom: 7, trailing: 6))
    }
    @ViewBuilder
    private func updatePill(_ p: GaugePalette) -> some View {
        let u = appState.updateStatus, state: UpdateState = updateCommitting ? .installing : u.state
        if u.available || [.downloading, .verifying, .readyToRestart, .installing].contains(state) {
            let pct = max(0, min(99, u.progress))
            let info: (String?, String, String) = state == .downloading ? ("arrow.down", "\(pct)%", "Downloading v\(u.latest) (\(pct)%)")
                : (state == .verifying ? ("arrow.down", "99%", "Verifying signature for v\(u.latest)…")
                    : (state == .readyToRestart ? ("arrow.clockwise", u.latest, "v\(u.latest) ready — click to restart cleanly")
                        : (state == .installing ? (nil, "restarting…", "Installing v\(u.latest) and restarting…")
                            : ("arrow.up", u.latest, u.canApply ? "Update to v\(u.latest) — click to download & restart" : "v\(u.latest) available — click to open GitHub release"))))
            Button(action: handleUpdatePillTap) {
                HStack(spacing: 3) {
                    if let sym = info.0 { Image(systemName: sym).font(.system(size: 8.5, weight: .bold)) }
                    Text(info.1).font(GaugeFont.sans(10, weight: .semibold).monospacedDigit())
                }
                .foregroundColor(p.accent).padding(.horizontal, 6.5).frame(height: 18)
                .background(p.accent.opacity(state == .readyToRestart ? 0.20 : 0.13))
                .overlay(Capsule().strokeBorder(state == .readyToRestart ? p.accent.opacity(0.35) : .clear, lineWidth: 1)).clipShape(Capsule())
            }.buttonStyle(.plain).disabled([.downloading, .verifying, .installing].contains(state)).help(info.2)
        }
    }

    private func cycleTheme() {
        let all = AppTheme.allCases, next = all[((all.firstIndex(of: appState.theme) ?? 0) + 1) % all.count]
        appState.setTheme(next)
        router.showToast("Theme: \(GaugeFormat.themeLabel(next))")
    }
    private func triggerManualRefresh() {
        guard !manualRefreshing else { return }
        manualRefreshing = true
        let start = ContinuousClock.now
        let syncAgy = appState.agySyncConfig.enabled
        Task {
            async let runsTask = appState.engine.refreshAll(manual: true)
            async let agyTask: Void = syncAgy ? appState.refreshAgyUsage(includeRemote: true) : ()
            let runs = await runsTask
            await agyTask
            let elapsed = ContinuousClock.now - start
            if elapsed < .milliseconds(800) { try? await Task.sleep(for: .milliseconds(800) - elapsed) }
            manualRefreshing = false
            router.showToast(GaugeFormat.refreshSummaryToast(runs: runs))
        }
    }
    private func handleUpdatePillTap() {
        let u = appState.updateStatus
        if updateCommitting || [.downloading, .verifying, .installing].contains(u.state) { return }
        if u.state == .readyToRestart {
            if router.isEditingInput || isOAuthWaiting { router.showToast("Finish editing or sign-in before restarting") } else { commitRestart() }
            return
        }
        guard u.available else { return }
        if !u.canApply {
            if let url = URL(string: u.releaseURL) { appState.onOpenURL?(url) }
            return
        }
        lastUpdateError = ""
        updateClickedAt = Date()
        Task { await appState.applyUpdate() }
    }
    private func commitRestart() {
        guard !updateCommitting else { return }
        updateCommitting = true
        let state = router.captureHandoffState(isPopoverOpen: appState.isPopoverVisible)
        Task {
            await appState.commitUpdateRestart(appState: state)
            if appState.updateStatus.state != .installing { updateCommitting = false }
        }
    }
}
private struct OverviewContentView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var router: PopoverRouter
    let now: Date
    @Environment(\.gaugePalette) private var p

    var body: some View {
        let colabUnconfigured = appState.overview.runs.first(where: { $0.provider == "colab" })?.status == .unconfigured
        let quotas = appState.overview.quotas
        let hasActiveQuotas = quotas.contains { !($0.provider == "colab" && colabUnconfigured) }
        let groups: [(LayoutGroup, [(LayoutItem, QuotaSnapshot)])] = appState.overview.layout.filter { !$0.hidden }.compactMap { g in
            if g.id == "colab" && colabUnconfigured { return nil }
            let cards = g.items.filter { !$0.hidden }.compactMap { it in quotas.first(where: { $0.provider == it.provider && $0.metric == it.metric }).map { (it, $0) } }
            return cards.isEmpty ? nil : (g, cards)
        }
        let showAgyUsage = appState.agySyncConfig.enabled
            && (!appState.agyUsage.shards.isEmpty || appState.agyUsage.summary(for: .month, now: now).calls > 0)
        VStack(alignment: .leading, spacing: 0) {
            if !groups.isEmpty {
                ForEach(Array(groups.enumerated()), id: \.element.0.id) { idx, entry in
                    if idx > 0 { p.divider(inset: 0) }
                    groupSection(entry.0, cards: entry.1)
                }
            } else if hasActiveQuotas {
                Text("Every card is hidden. Turn some on in Settings.").font(GaugeFont.sans(12)).foregroundColor(p.muted).padding(.horizontal, 14).padding(.vertical, 10)
            } else { StartupSetupView(appState: appState, router: router) }

            if showAgyUsage {
                let hourStart = Calendar.current.dateInterval(of: .hour, for: now)?.start ?? now
                AgyUsageCardView(usage: appState.agyUsage, hourStart: hourStart)
                    .padding(.init(top: 8, leading: 6, bottom: 4, trailing: 6))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func groupSection(_ g: LayoutGroup, cards: [(item: LayoutItem, snap: QuotaSnapshot)]) -> some View {
        let isGoogle = GaugeFormat.isGoogleGroup(g.id)
        let headerSnaps = cards.map(\.snap)
        let poolsCount = cards.filter { !$0.snap.series.isEmpty }.count
        let nonGoogleAcct = (cards.first?.snap.account.isEmpty == false ? cards.first!.snap.account : nil) ?? (g.email.isEmpty ? nil : g.email)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(g.title).font(GaugeFont.sans(12.5, weight: .semibold)).foregroundColor(p.text).lineLimit(1)
                staleBadge(groupID: g.id, snapshots: headerSnaps)
                Spacer(minLength: 4)
                if !isGoogle, let acct = nonGoogleAcct, !acct.isEmpty {
                    Text(acct.split(separator: "@").first.map(String.init) ?? acct).font(GaugeFont.sans(11)).foregroundColor(p.faint).lineLimit(1)
                }
            }
            .padding(.init(top: 9, leading: 14, bottom: 1, trailing: 14)).frame(minHeight: 30)
            if isGoogle {
                let slotKey = g.avatarSlotKey.isEmpty ? (g.slot > 0 ? String(g.slot) : "") : g.avatarSlotKey
                let primary = !g.accountName.isEmpty ? g.accountName : g.email
                HStack(spacing: 8) {
                    GoogleAvatarView(slotKey: slotKey, name: g.accountName, email: g.email, tier: g.detail, size: 22, appState: appState)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if !primary.isEmpty { Text(primary).font(GaugeFont.sans(12.5, weight: .medium)).foregroundColor(p.text).lineLimit(1) }
                        if !g.accountName.isEmpty && !g.email.isEmpty { Text(g.email).font(GaugeFont.sans(12)).foregroundColor(p.faint).lineLimit(1) }
                    }
                    Spacer(minLength: 4)
                    if !g.detail.isEmpty { PlanPillView(text: g.detail) }
                }
                .padding(.init(top: 5, leading: 14, bottom: 3, trailing: 14))
            }
            ForEach(cards, id: \.item.id) { item, snap in
                if !snap.series.isEmpty {
                    poolCard(snap: snap, label: (item.provider == "antigravity" || poolsCount > 1 || cards.count > 1) ? item.label : "")
                } else {
                    miniRow(snap: snap, label: GaugeFormat.shortMetricNames[snap.metric] ?? item.label)
                }
            }
        }
        .padding(.bottom, 4)
    }

    private func poolCard(snap: QuotaSnapshot, label: String) -> some View {
        let tint = p.tint(for: snap.provider, metric: snap.metric), base = LayoutBuilder.metricBase(snap.metric)
        let list = snap.resolvedSeries
        return VStack(alignment: .leading, spacing: 0) {
            if !label.isEmpty {
                HStack(spacing: 6) {
                    if base == "gemini_models" || base == "claude_models" { VendorGlyph(kind: base == "gemini_models" ? .gemini : .claude, size: 12, color: tint) }
                    Text(label.uppercased()).font(GaugeFont.sans(10.5, weight: .semibold)).tracking(0.6).foregroundColor(p.faint)
                }
                .padding(.init(top: 5, leading: 14, bottom: 0, trailing: 14))
            }
            ForEach(Array(list.enumerated()), id: \.offset) { _, s in
                let unit = s.unit.isEmpty ? "%" : s.unit
                let rawPct = s.percentRemaining ?? (s.total > 0 ? max(0, min(100, (s.remaining / s.total) * 100)) : 0)
                let blockedBy = snap.exhaustedParentWindow(for: s)
                let pct = blockedBy != nil ? 0 : rawPct
                let displayRemaining = blockedBy != nil ? 0 : s.remaining
                let tone: QuotaTone = unit == "%" ? (blockedBy != nil ? .ok : GaugeFormat.tone(for: pct)) : .ok
                let cd = GaugeFormat.countdown(s.resetAt, now: now)
                let pace = blockedBy == nil ? s.percentRemaining.flatMap { UsagePace.evaluate(label: s.label, remainingPercent: $0, resetAt: s.resetAt, now: now) } : nil
                let helpText: String = {
                    if let parent = blockedBy {
                        let rawStr = GaugeFormat.number(rawPct, unit: "%")
                        let state = s.resetAt == nil ? "not started" : "resets in \(cd.text)"
                        return "\(s.label.isEmpty ? "Window" : s.label) bucket is at \(rawStr)% (\(state)), blocked by \(parent) limit"
                    }
                    var parts: [String] = []
                    if let resetAt = s.resetAt, resetAt > now {
                        parts.append(GaugeFormat.resetClock(resetAt, now: now))
                    }
                    if let summary = pace?.summaryText, !summary.isEmpty {
                        parts.append(summary)
                    }
                    return parts.joined(separator: " · ")
                }()
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(s.label.isEmpty ? "current" : s.label).font(GaugeFont.sans(12)).foregroundColor(p.muted)
                        if let parent = blockedBy {
                            Text("· \(parent) limit")
                                .font(GaugeFont.sans(10.5, weight: .medium))
                                .foregroundColor(p.faint)
                        } else {
                            HStack(spacing: 3) {
                                Text("◷").font(GaugeFont.sans(10)).opacity(0.75)
                                Text(cd.text).font(GaugeFont.sans(10.5, weight: s.resetAt == nil ? .regular : .medium).monospacedDigit()).foregroundColor(cd.soon ? p.warn : p.faint)
                            }
                            .foregroundColor(p.faint)
                            paceBadge(pace)
                        }
                        Spacer(minLength: 4)
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(GaugeFormat.number(displayRemaining, unit: unit)).font(GaugeFont.sans(17, weight: .semibold).monospacedDigit()).tracking(-0.5)
                                .foregroundColor(blockedBy != nil ? p.faint : (tone == .danger ? p.danger : (tone == .warning ? p.warn : p.text)))
                            Text(unit == "%" ? "% left" : unit).font(GaugeFont.sans(10, weight: .medium)).foregroundColor(p.faint)
                        }
                    }
                    SegmentedMeterBar(percent: pct, tint: blockedBy != nil ? p.faint : tint, tone: tone, expectedRemaining: pace?.expectedRemainingPercent, paceStage: pace?.stage ?? .onTrack)
                }
                .help(helpText)
                .padding(.init(top: 2, leading: 14, bottom: 4, trailing: 14))
            }
        }
    }

    @ViewBuilder
    private func paceBadge(_ pace: UsagePace?) -> some View {
        if let pace, let badge = pace.compactLabel {
            if pace.stage.isAhead {
                let fg = pace.stage == .farAhead ? p.danger : p.warn
                Text(badge)
                    .font(GaugeFont.sans(10, weight: .semibold).monospacedDigit())
                    .foregroundColor(fg)
                    .padding(.horizontal, 5.5).padding(.vertical, 1.5)
                    .background(fg.opacity(0.16))
                    .clipShape(Capsule())
                    .lineLimit(1)
            } else {
                Text("· \(badge)")
                    .font(GaugeFont.sans(10.5, weight: .medium).monospacedDigit())
                    .foregroundColor(p.muted)
                    .lineLimit(1)
            }
        }
    }

    private func miniRow(snap: QuotaSnapshot, label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(GaugeFont.sans(12)).foregroundColor(p.muted).lineLimit(1)
            Spacer(minLength: 4)
            if let resetAt = snap.resetAt {
                let cd = GaugeFormat.countdown(resetAt, now: now)
                (Text("resets in ").foregroundColor(p.faint) + Text(cd.text).fontWeight(.medium).foregroundColor(cd.soon ? p.warn : p.faint))
                    .font(GaugeFont.sans(10.5).monospacedDigit())
                    .help(resetAt > now ? GaugeFormat.resetClock(resetAt, now: now) : "")
            } else if !snap.note.isEmpty {
                Text(snap.note)
                    .font(GaugeFont.sans(10.5, weight: .medium).monospacedDigit())
                    .foregroundColor(p.faint)
                    .lineLimit(1)
                    .help("Updated \(GaugeFormat.ago(snap.updatedAt, now: now))")
            } else {
                Text(GaugeFormat.ago(snap.updatedAt, now: now))
                    .font(GaugeFont.sans(10.5, weight: .medium).monospacedDigit())
                    .foregroundColor(p.faint)
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(GaugeFormat.number(snap.remaining, unit: snap.unit)).font(GaugeFont.sans(15, weight: .semibold).monospacedDigit()).tracking(-0.3).foregroundColor(p.text)
                if !snap.unit.isEmpty { Text(snap.unit).font(GaugeFont.sans(10.5, weight: .medium)).foregroundColor(p.muted) }
            }
            .frame(minWidth: 74, alignment: .trailing)
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
    }

    @ViewBuilder
    private func staleBadge(groupID: String, snapshots: [QuotaSnapshot]) -> some View {
        let stale = snapshots.filter { GaugeFormat.isStale($0) }
        if !stale.isEmpty {
            let runs = appState.overview.runs
            var seen = Set<String>()
            let parts = stale.filter { seen.insert($0.provider).inserted }.compactMap { sn -> String? in
                let err = runs.first(where: { $0.provider == sn.provider })?.error ?? ""
                return sn.status == .expiredAuth ? "Sign-in expired" : (err.isEmpty ? nil : GaugeFormat.friendlyError(err))
            }
            let tip = "\(parts.isEmpty ? "Last refresh failed; numbers may be old" : parts.joined(separator: " · ")) — click to open Settings"
            Button { router.openSettings(routeString: "\(groupID)/connection") } label: {
                Text("stale").font(GaugeFont.sans(10, weight: .semibold)).foregroundColor(p.danger)
                    .padding(.horizontal, 6).padding(.vertical, 1.5).background(p.danger.opacity(0.12)).clipShape(Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain).help(tip)
        }
    }
}
private struct StartupSetupView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var router: PopoverRouter
    @Environment(\.gaugePalette) private var p
    private struct SetupRow: Identifiable {
        let id, route, title, word, note, detail, baseID: String
        let status: QuotaStatus
        let network: Bool
    }
    var body: some View {
        let runs = appState.overview.runs, ideClosed = appState.overview.sources["antigravity"] == "ide_offline"
        let desc = ["google": "Antigravity IDE & Cloud Code quota", "colab": "Compute units & burn rate via Google OAuth", "gcp": "BigQuery billing & Gemini API"]
        let words: [QuotaStatus: String] = [.ok: "Ready", .running: "Checking…", .unconfigured: "Set up", .expiredAuth: "Reconnect", .error: "Failed", .idle: "Waiting", .warning: "Low"]
        let rows: [SetupRow] = appState.overview.layout.filter { !$0.providers.isEmpty }.map { g in
            let run = g.providers.compactMap { n in runs.first(where: { $0.provider == n }) }.min { GaugeFormat.severityRank($0.status) < GaugeFormat.severityRank($1.status) }
            let st = run?.status ?? .idle, err = run?.error ?? "", base = GaugeFormat.baseGroupID(g.id)
            let word = (st == .unconfigured && base == "google") ? (ideClosed ? "IDE closed" : "Sign in")
                : ((st == .unconfigured && base == "colab") ? "Sign in" : (words[st] ?? st.rawValue))
            let note = (st == .error || st == .expiredAuth) ? GaugeFormat.friendlyError(err) : ((st == .unconfigured && base == "google") ? "Open the IDE, or sign in with Google" : (desc[base] ?? ""))
            return SetupRow(id: g.id, route: [.unconfigured, .expiredAuth, .error].contains(st) ? "\(g.id)/connection" : g.id, title: g.title, word: word, note: note, detail: err, baseID: base, status: st, network: GaugeFormat.isNetworkError(err))
        }
        let network = rows.contains { $0.network }, collecting = rows.contains { $0.status == .running || $0.status == .idle } && !rows.contains { [.error, .expiredAuth, .unconfigured].contains($0.status) }
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(network ? "Cannot reach upstream" : (collecting ? "Checking local accounts…" : "Connect a source")).font(GaugeFont.sans(13.5, weight: .semibold)).foregroundColor(p.text)
                Text(network ? "Your network could not reach the provider API." : (collecting ? "Looking for local IDE and signed-in accounts." : "Pick a subscription to start tracking quota.")).font(GaugeFont.sans(11.5)).foregroundColor(p.faint)
            }
            .padding(.init(top: 6, leading: 14, bottom: 10, trailing: 14))
            ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                if idx > 0 { p.divider(inset: 14, opacity: 0.72) }
                SetupRowButton(row: row) { router.openSettings(routeString: row.route) }
            }
            Group {
                if network {
                    HStack(spacing: 10) {
                        Text("Proxy may be required on this network.").foregroundColor(p.danger)
                        Spacer(minLength: 4)
                        p.btn("Check proxy") { router.openSettings(routeString: "general/network") }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8).background(p.danger.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 9))
                } else {
                    HStack(spacing: 4) {
                        Text("Behind a proxy?").foregroundColor(p.faint)
                        Button("Configure network") { router.openSettings(routeString: "general/network") }.buttonStyle(.plain).foregroundColor(p.accent)
                    }
                }
            }
            .font(GaugeFont.sans(11)).padding(.init(top: 10, leading: 14, bottom: 4, trailing: 14))
        }
        .padding(.vertical, 2)
    }
    private struct SetupRowButton: View {
        let row: SetupRow
        let action: () -> Void
        @ViewState private var hovered = false
        @Environment(\.gaugePalette) private var p
        var body: some View {
            let tint = p.tint(for: row.baseID), isErr = row.status == .error || row.status == .expiredAuth
            Button(action: action) {
                HStack(spacing: 10) {
                    VendorGlyph(kind: vendorGlyphKind(for: row.baseID), size: 15, color: tint).frame(width: 26, height: 26).background(tint.opacity(0.13)).clipShape(RoundedRectangle(cornerRadius: 7))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.title).font(GaugeFont.sans(12.5, weight: .semibold)).foregroundColor(p.text).lineLimit(1)
                        if !row.note.isEmpty { Text(row.note).font(GaugeFont.sans(11)).foregroundColor(isErr ? p.danger : p.faint).lineLimit(1) }
                    }
                    Spacer(minLength: 4)
                    p.pill(row.word, isErr ? .err : ((row.status == .unconfigured || row.status == .running) ? .accent : .neutral))
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundColor(p.faint.opacity(hovered ? 1 : 0.6))
                }
                .padding(.horizontal, 9).padding(.vertical, 8).background(hovered ? p.surface2 : Color.black.opacity(0.001)).clipShape(RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).padding(.horizontal, 5).help(row.detail).onHover { hovered = $0 }
        }
    }
}
private struct SyncFooterView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var router: PopoverRouter
    let now: Date
    let isRefreshing, animatePulse: Bool
    @ViewState private var pulse = false
    @Environment(\.gaugePalette) private var p
    var body: some View {
        let latest = appState.overview.quotas.map(\.updatedAt).filter { $0.timeIntervalSince1970 > 0 }.max(), runs = appState.overview.runs
        let startupWord = runs.contains(where: { GaugeFormat.isNetworkError($0.error) }) ? "network unreachable"
            : (runs.contains(where: { $0.status == .error || $0.status == .expiredAuth }) ? "refresh failed"
                : (runs.contains(where: { $0.status == .unconfigured }) ? "setup needed"
                    : (runs.contains(where: { $0.status == .running || $0.status == .idle }) ? "checking…" : (appState.overview.layout.isEmpty ? "starting…" : "no data yet"))))
        HStack {
            if isRefreshing {
                HStack(spacing: 5) {
                    Circle().fill(router.isSettingsOpen ? p.text : p.accent).frame(width: 5, height: 5).opacity(animatePulse && pulse ? 1.0 : 0.45)
                        .onAppear { if animatePulse { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true } } }.onDisappear { pulse = false }
                    Text("refreshing…").foregroundColor(p.muted)
                    if let latest { Text("· \(GaugeFormat.ago(latest, now: now))").font(GaugeFont.sans(11, weight: .medium).monospacedDigit()).foregroundColor(p.faint) }
                }
            } else if let latest {
                (Text("updated ").foregroundColor(p.faint) + Text(GaugeFormat.ago(latest, now: now)).fontWeight(.semibold).foregroundColor(p.muted)).font(GaugeFont.sans(11).monospacedDigit())
            } else { Text(startupWord).foregroundColor(p.faint) }
            Spacer(minLength: 4)
            if router.isSettingsOpen { Text("auto-saved").font(GaugeFont.sans(10.5)).foregroundColor(p.faint.opacity(0.85)) }
        }
        .font(GaugeFont.sans(11)).padding(.init(top: router.isSettingsOpen ? 6 : 4, leading: router.isSettingsOpen ? 14 : 8, bottom: router.isSettingsOpen ? 8 : 3, trailing: router.isSettingsOpen ? 14 : 8))
    }
}

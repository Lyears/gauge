import Foundation
import GaugeCore
import SwiftUI

struct SourceDetailView: View {
    let groupID: String
    let activeTab: DetailSubTab
    @ObservedObject var appState: AppState
    @ObservedObject var router: PopoverRouter
    let now: Date

    @ViewState private var reorderCards = false
    @ViewState private var editingSecretKey: String?
    @ViewState private var secretDraft = ""
    @ViewState private var confirmActionKey: String?
    @ViewState private var fieldDrafts: [String: String] = [:]
    @ViewState private var fieldFlags: [String: (text: String, ok: Bool)] = [:]
    @ViewState private var refreshingColab = false
    @Environment(\.gaugePalette) private var p

    private var section: SettingSectionState? { SettingsHelper.section(for: groupID, in: appState) }
    private var group: LayoutGroup? { SettingsHelper.group(for: groupID, in: appState) }
    private var providers: [String] { SettingsHelper.providers(for: groupID, section: section, in: appState) }
    private var isColabConnected: Bool { appState.overview.settings[ColabConstants.refreshKey] == true }
    private var isColabSigningIn: Bool {
        if case .waiting(_, _, .colab) = appState.oauthState { return true }
        return false
    }

    var body: some View {
        let itemCount = group?.items.count ?? 0
        VStack(alignment: .leading, spacing: 10) {
            BentoCard(padded: true) {
                heroTop
                if !providers.isEmpty {
                    p.divider(inset: 0)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(providers, id: \.self) { prov in
                            healthLine(run: appState.overview.runs.first(where: { $0.provider == prov }) ?? ProviderRunState(provider: prov, status: .idle), multi: providers.count > 1)
                        }
                    }
                }
            }
            BentoSegmentedBar(items: [(.cards, "Cards", itemCount > 0 ? itemCount : nil), (.config, "Config", nil)], selection: Binding(get: { activeTab }, set: { newTab in
                if newTab != activeTab { flushPendingFields() }
                reorderCards = false
                editingSecretKey = nil
                confirmActionKey = nil
                router.isEditingInput = false
                router.route = .section(id: groupID, tab: newTab)
            }))
            if activeTab == .cards { cardsTab } else { configTab }
        }
        .onAppear { router.onCancelEditing = { editingSecretKey = nil; router.isEditingInput = false } }
        .onDisappear { flushPendingFields(); editingSecretKey = nil; router.isEditingInput = false }
    }

    private func heroHeader<L: View>(_ title: String, tag: String = "", plan: String = "", sub: String = "", @ViewBuilder leading: () -> L) -> some View {
        HStack(spacing: 10) {
            leading()
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(GaugeFont.sans(13.5, weight: .semibold)).foregroundColor(p.text).lineLimit(1)
                    if !plan.isEmpty { PlanPillView(text: plan, compact: true) } else if !tag.isEmpty { p.tag(tag) }
                }
                if !sub.isEmpty { Text(sub).font(GaugeFont.sans(11)).foregroundColor(p.muted).lineLimit(1) }
            }
        }
    }
    private func actionCard<T: View>(_ title: String, _ sub: String, @ViewBuilder trailing: @escaping () -> T) -> some View {
        BentoCard {
            HStack(spacing: 10) {
                p.rowLabel(title, sub)
                Spacer(minLength: 4)
                trailing()
            }.bentoRowPad()
        }
    }
    @ViewBuilder
    private var heroTop: some View {
        if groupID == "colab" {
            let g = group
            let email = (g?.email.isEmpty == false ? g!.email : nil) ?? appState.overview.quotas.first(where: { $0.provider == "colab" && !$0.account.isEmpty })?.account ?? ""
            if isColabConnected {
                let primary = (g?.accountName.isEmpty == false ? g!.accountName : nil) ?? (!email.isEmpty ? email : "Google Colab")
                let subtitle = g?.accountName.isEmpty == false ? email : (!email.isEmpty ? "Google Colab" : "")
                heroHeader(primary, tag: "OAUTH", sub: subtitle) {
                    if let g {
                        GroupBadge(group: g, large: true, appState: appState)
                    } else {
                        p.sourceBadge("colab", large: true)
                    }
                }
            } else {
                let signingIn = isColabSigningIn
                VStack(alignment: .leading, spacing: 10) {
                    heroHeader("Google Colab", sub: "Compute units & burn rate via Google OAuth") {
                        if let g {
                            GroupBadge(group: g, large: true, appState: appState)
                        } else {
                            p.sourceBadge("colab", large: true)
                        }
                    }
                    HStack(spacing: 6) {
                        p.btn(signingIn ? "Signing in…" : "Sign in with Google", .primary, small: false, disabled: signingIn) {
                            startColabOAuth()
                        }
                        if signingIn {
                            p.btn("Cancel", .standard, small: false) {
                                cancelColabOAuth()
                            }
                        }
                    }
                }
            }
        } else if GaugeFormat.isOAuthSlot(groupID) {
            let acc = SettingsHelper.googleAccount(for: groupID, in: appState)
            if let acc, !acc.email.isEmpty || !acc.name.isEmpty || !acc.tier.isEmpty {
                let tier = group?.detail.isEmpty == false ? group!.detail : acc.tier
                heroHeader(!acc.name.isEmpty ? acc.name : (!acc.email.isEmpty ? acc.email : "Google Account"), tag: tier.isEmpty ? (acc.slot == 1 ? "IDE" : "OAUTH") : "", plan: tier, sub: acc.email) {
                    GoogleAvatarView(slotKey: String(acc.slot), name: acc.name, email: acc.email, tier: tier, size: 34, appState: appState)
                }
            } else {
                let slot = acc?.slot ?? 1
                HStack(spacing: 10) {
                    heroHeader("Google AI", sub: slot == 1 ? "Open Antigravity IDE or sign in" : "Sign in with Google") { p.sourceBadge("google", large: true) }
                    Spacer(minLength: 4)
                    p.btn("Sign in", .primary) { startOAuth(slot: slot) }
                }
            }
        } else {
            let tag = (group?.accountName.isEmpty == false ? group!.accountName : nil) ?? (GaugeFormat.baseGroupID(groupID) == "gcp" ? "GCP" : "")
            heroHeader(section?.title ?? groupID, tag: tag, sub: section?.summary ?? "") { p.sourceBadge(groupID, large: true) }
        }
    }

    private func healthLine(run: ProviderRunState, multi: Bool) -> some View {
        let ideOffline = appState.overview.sources["antigravity"] == "ide_offline"
        let broken = [.expiredAuth, .error, .unconfigured].contains(run.status)
        let dot: Color = run.status == .warning ? p.warn : (run.status == .ok ? p.ok : ((run.status == .error || run.status == .expiredAuth) ? p.danger : (run.status == .running ? p.text : p.faint)))
        let fix = (((run.provider == "antigravity" && ideOffline) || run.provider == "colab") && run.status == .unconfigured) ? "Sign in" : (run.status == .expiredAuth ? "Re-auth" : (run.status == .error ? "Fix" : "Set up"))
        let msg: String? = !broken ? nil : (run.status == .unconfigured
            ? ((run.provider == "antigravity" && ideOffline) ? "IDE closed. Open it, or sign in under Config to read quota while closed."
                : (run.provider == "colab" ? "Sign in with Google to track Colab compute units." : nil))
            : (run.error.isEmpty ? nil : run.error))
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle().fill(dot).frame(width: 6, height: 6)
                Text(multi ? SettingsHelper.titleOfProvider(run.provider, in: appState) : "Collector").font(GaugeFont.sans(11.5, weight: .medium)).foregroundColor(p.text)
                Spacer(minLength: 4)
                if broken && activeTab != .config {
                    Button { router.route = .section(id: groupID, tab: .config) } label: {
                        Text(fix).font(GaugeFont.sans(10.5, weight: .semibold)).foregroundColor(run.status == .unconfigured ? p.text : p.danger)
                            .padding(.horizontal, 8).padding(.vertical, 2).background(run.status == .unconfigured ? p.surface2 : p.danger.opacity(0.11)).clipShape(Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(run.status == .running ? "Syncing" : (run.lastRun.map { GaugeFormat.settingsAgo($0, now: now) } ?? SettingsHelper.statusWord(run.status))).font(GaugeFont.sans(10.5).monospacedDigit()).foregroundColor(p.faint)
                }
            }
            if let msg { Text(msg).font(GaugeFont.sans(11)).foregroundColor(p.muted).padding(.leading, 12) }
        }
    }

    @ViewBuilder
    private var cardsTab: some View {
        let emptyNote = BentoCard(padded: true) { Text("Cards appear after the first successful refresh.").font(GaugeFont.sans(11)).foregroundColor(p.faint) }
        if let g = group {
            let items = g.items
            BentoCard { p.switchRow("Show on Home", g.hidden ? "Hidden from Overview; still refreshes in background." : "Visible in the Overview popover.", isOn: Binding(get: { !g.hidden }, set: { SettingsHelper.toggleGroupVisibility(id: g.id, visible: $0, in: appState, router: router) })) }
            HStack {
                p.sectionHeader("QUOTA CARDS")
                Spacer()
                HStack(spacing: 6) {
                    Text(items.isEmpty ? "0" : "\(items.filter { !$0.hidden }.count)/\(items.count)").font(GaugeFont.mono(10.5)).foregroundColor(p.faint)
                    if items.count > 1 { p.reorderToggle($reorderCards) }
                }
            }
            if items.isEmpty { emptyNote.opacity(g.hidden ? 0.48 : 1) }
            else { p.listCard(items) { idx, item in cardRow(group: g, item: item, idx: idx, total: items.count) }.opacity(g.hidden ? 0.48 : 1) }
        } else { emptyNote }
    }

    private func cardRow(group g: LayoutGroup, item: LayoutItem, idx: Int, total: Int) -> some View {
        let snap = appState.overview.quotas.first(where: { $0.provider == item.provider && $0.metric == item.metric }), base = LayoutBuilder.metricBase(item.metric)
        let (sub, valText, valUnit): (String, String, String) = {
            guard let q = snap else { return ("", "", "") }
            if !q.series.isEmpty, let low = q.series.filter({ ($0.unit.isEmpty || $0.unit == "%") && $0.total > 0 }).map({ max(0, min(100, ($0.remaining / $0.total) * 100)) }).min() {
                return (q.series.map(\.label).joined(separator: " · "), "\(Int(low.rounded()))", "%")
            }
            let ago = GaugeFormat.settingsAgo(q.updatedAt, now: now)
            return (q.resetAt != nil ? "Resets periodically" : (!q.note.isEmpty ? q.note : (ago.isEmpty ? "" : "Updated \(ago)")), GaugeFormat.number(q.remaining, unit: q.unit), q.unit)
        }()
        return HStack(spacing: 10) {
            if item.provider == "antigravity" && (base == "gemini_models" || base == "claude_models") {
                VendorGlyph(kind: base == "gemini_models" ? .gemini : .claude, size: 11, color: p.muted).frame(width: 20, height: 20).bentoSurface(p.surfaceSub, border: p.line, radius: 6)
            } else if item.provider == "colab" {
                VendorGlyph(kind: .colab, size: 11, color: p.colab).frame(width: 20, height: 20).bentoSurface(p.surfaceSub, border: p.line, radius: 6)
            } else { Circle().fill(p.faint).frame(width: 7, height: 7).padding(.horizontal, 6) }
            p.rowLabel(item.label, sub, singleLine: true)
            Spacer(minLength: 4)
            if reorderCards {
                p.orderArrows(canUp: idx > 0, canDown: idx < total - 1) { delta in
                    mutateItems(groupID: g.id) { items in
                        guard let i = items.firstIndex(where: { $0.id == item.id }), items.indices.contains(i + delta) else { return }
                        items.insert(items.remove(at: i), at: i + delta)
                    }
                }
            } else if !valText.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                    Text(valText).font(GaugeFont.mono(12.5, weight: .semibold)).foregroundColor(p.text)
                    if !valUnit.isEmpty { Text(valUnit).font(GaugeFont.sans(10, weight: .medium)).foregroundColor(p.faint) }
                }
            }
            Toggle("", isOn: Binding(get: { !item.hidden }, set: { vis in
                mutateItems(groupID: g.id) { items in if let i = items.firstIndex(where: { $0.id == item.id }) { items[i].hidden = !vis } }
            })).toggleStyle(CarbonSwitchStyle()).labelsHidden()
        }.bentoRowPad().opacity(item.hidden ? 0.56 : 1)
    }

    private func mutateItems(groupID: String, _ transform: (inout [LayoutItem]) -> Void) {
        SettingsHelper.saveLayout(groups: appState.overview.layout.map { g in
            var copy = g
            if copy.id == groupID { transform(&copy.items) }
            return copy
        }, in: appState, router: router)
    }
    @ViewBuilder
    private var configTab: some View {
        let src = GaugeFormat.isGoogleGroup(groupID) ? (appState.settingsSections.first(where: { $0.id == "google" })?.fields ?? []) : fieldsForCurrentPage()
        let rawSched = src.filter { $0.spec.kind == .number && $0.spec.key.hasPrefix("refresh_") && !$0.spec.unit.isEmpty }
        let sched = GaugeFormat.isGoogleGroup(groupID) ? rawSched.filter { providers.contains(providerKey($0.spec.key)) } : rawSched
        if groupID == "colab" {
            p.sectionHeader("COLAB SIGN-IN")
            colabSignInCard
            if !sched.isEmpty {
                p.sectionHeader("REFRESH INTERVAL")
                p.listCard(sched) { _, field in scheduleRow(field) }
            }
        } else {
            if !sched.isEmpty {
                p.sectionHeader("REFRESH INTERVAL")
                p.listCard(sched) { _, field in scheduleRow(field) }
            }
            connectionSection
            dangerSection
        }
    }
    private func providerKey(_ key: String) -> String { key.replacingOccurrences(of: "refresh_", with: "").replacingOccurrences(of: "_minutes", with: "") }
    private func scheduleRow(_ f: SettingFieldState) -> some View {
        let run = appState.overview.runs.first(where: { $0.provider == providerKey(f.spec.key) })
        let minVal = max(1, f.spec.minValue), defNum = Int(f.spec.defaultValue) ?? minVal, curNum = Int(f.configured ? f.value : f.spec.defaultValue) ?? defNum
        let base = defNum >= 180 ? [60, 180, 360, 720] : (defNum >= 30 ? [15, 30, 45, 60, 120] : (minVal <= 2 ? [2, 5, 15, 30] : (minVal <= 5 ? [5, 10, 15, 30] : [10, 20, 30, 60])))
        let presets = Array(Set(base.filter { $0 >= minVal } + [defNum]).sorted().prefix(4))
        let help = "Default \(GaugeFormat.minutes(defNum)) · min \(GaugeFormat.minutes(minVal))" + (run?.lastRun.map { " · ran \(GaugeFormat.settingsAgo($0, now: now))" } ?? "")
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                p.rowLabel(f.spec.label, help, singleLine: true)
                Spacer(minLength: 4)
                if let fl = fieldFlags[f.spec.key] { Text(fl.text).font(GaugeFont.sans(10.5, weight: .medium)).foregroundColor(fl.ok ? p.ok : p.danger) }
                HStack(spacing: 4) {
                    TextField(f.spec.defaultValue, text: draftBinding(for: f), onEditingChanged: { editing in
                        router.isEditingInput = editing
                        if !editing { persistField(f, raw: fieldDrafts[f.spec.key] ?? (f.configured ? f.value : "")) }
                    })
                    .font(GaugeFont.mono(11.5)).multilineTextAlignment(.trailing).bentoInput(p, height: 27, radius: 8, padX: 7).frame(width: 56)
                    .onSubmit { persistField(f, raw: fieldDrafts[f.spec.key] ?? (f.configured ? f.value : "")) }
                    Text("min").font(GaugeFont.sans(11)).foregroundColor(p.faint)
                }
            }
            HStack(spacing: 5) {
                ForEach(presets, id: \.self) { v in
                    let active = curNum == v
                    Button(GaugeFormat.minutes(v)) {
                        let val = v == defNum ? "" : String(v)
                        if !val.isEmpty || f.configured { persistField(f, raw: val, presetDefault: defNum) }
                    }
                    .buttonStyle(.plain).font(GaugeFont.mono(11, weight: active ? .semibold : .medium)).foregroundColor(active ? p.text : p.muted)
                    .padding(.horizontal, 10).frame(height: 25).bentoSurface(active ? p.surface : p.surfaceSub, border: active ? p.text : p.lineStrong, radius: 7, lineWidth: active ? 1.5 : 1)
                }
            }
        }.bentoRowPad()
    }
    @ViewBuilder
    private var connectionSection: some View {
        if GaugeFormat.isGoogleExtraSlot(groupID) {
            p.sectionHeader("GOOGLE SIGN-IN")
            googleSignInCard
        } else if groupID == "google" {
            p.sectionHeader("ANTIGRAVITY IDE")
            ideCard
            p.sectionHeader("CLOUD FALLBACK")
            googleSignInCard
        } else if section?.id == "gcp" {
            let conn = fieldsForCurrentPage().filter { !($0.spec.kind == .number && $0.spec.key.hasPrefix("refresh_") && !$0.spec.unit.isEmpty) }
            let exportKeys: Set<String> = ["gcp_project_id", "gcp_billing_table", "gcp_initial_credits", "gcp_currency"]
            p.sectionHeader("BIGQUERY EXPORT")
            fieldListCard(conn.filter { exportKeys.contains($0.spec.key) }, autoOpen: false)
            p.sectionHeader("AUTHENTICATION")
            fieldListCard(conn.filter { !exportKeys.contains($0.spec.key) }, autoOpen: false)
            Text("Falls back to Application Default Credentials (gcloud auth) when empty.").font(GaugeFont.sans(11)).foregroundColor(p.faint).padding(.horizontal, 2)
        } else {
            let conn = fieldsForCurrentPage().filter { !($0.spec.kind == .number && $0.spec.key.hasPrefix("refresh_") && !$0.spec.unit.isEmpty) }
            if !conn.isEmpty {
                p.sectionHeader("CREDENTIALS")
                fieldListCard(conn, autoOpen: false)
            }
        }
    }

    @ViewBuilder
    private var colabSignInCard: some View {
        let email = (group?.email.isEmpty == false ? group!.email : nil) ?? appState.overview.quotas.first(where: { $0.provider == "colab" && !$0.account.isEmpty })?.account ?? ""
        let expired = appState.overview.runs.first(where: { $0.provider == "colab" })?.status == .expiredAuth
        let signingIn = isColabSigningIn
        if !isColabConnected {
            BentoCard {
                VStack(alignment: .leading, spacing: 10) {
                    p.rowLabel("Google Colab sign-in", "Uses Google OAuth to read compute units, burn rate, and active runtimes.")
                    HStack(spacing: 6) {
                        p.btn(signingIn ? "Signing in…" : "Sign in with Google", .primary, small: false, disabled: signingIn) {
                            startColabOAuth()
                        }
                        if signingIn {
                            p.btn("Cancel", .standard, small: false) {
                                cancelColabOAuth()
                            }
                        }
                        Spacer(minLength: 4)
                    }
                }.bentoRowPad()
            }
        } else if confirmActionKey == "sign-out:colab" {
            BentoCard {
                p.confirmBar("Sign out \(email.isEmpty ? "Google Colab" : email) from Gauge?", "Sign out", onCancel: { confirmActionKey = nil }) {
                    runAction(toast: "Signed out") { try await appState.signOutColab() }
                }
            }
        } else {
            let help = expired
                ? "Google rejected this sign-in. Sign in again to restore Colab updates."
                : "Reads compute units, burn rate, and active runtimes via Google OAuth."
            BentoCard {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(email.isEmpty ? "Google Colab account" : email)
                                .font(GaugeFont.sans(12.5, weight: .medium))
                                .foregroundColor(p.text)
                                .lineLimit(1)
                            if expired {
                                p.pill("EXPIRED", .err)
                            } else {
                                p.tag("SIGNED IN")
                            }
                        }
                        Text(help).font(GaugeFont.sans(11)).foregroundColor(p.faint)
                    }
                    HStack(spacing: 6) {
                        if expired {
                            p.btn(signingIn ? "Signing in…" : "Re-auth", .primary, disabled: signingIn) {
                                startColabOAuth()
                            }
                        }
                        if signingIn {
                            p.btn("Cancel") {
                                cancelColabOAuth()
                            }
                        } else {
                            p.btn(refreshingColab ? "Refreshing…" : "Refresh", .standard, disabled: refreshingColab) {
                                refreshColab()
                            }
                        }
                        Spacer(minLength: 4)
                        p.btn("Sign out", .danger) {
                            confirmActionKey = "sign-out:colab"
                        }
                    }
                }.bentoRowPad()
            }
        }
    }

    private var ideCard: some View {
        let acc = SettingsHelper.googleAccount(for: "google", in: appState), src = appState.overview.sources["antigravity"] ?? ""
        let running = (acc?.ideUp == true) || src == "local_ide", email = acc?.ideEmail ?? ""
        let help = !email.isEmpty ? (running ? "Read locally over loopback; zero external requests." : "Cached from the last time the IDE ran.") : "Open Antigravity IDE and sign in; Gauge detects it automatically."
        return actionCard(email.isEmpty ? "No IDE account detected" : email, help) {
            if running { p.pill("Running", .ok) } else if src == "cloud_api" || src == "ide_offline" { p.pill("Offline") }
        }
    }
    @ViewBuilder
    private var googleSignInCard: some View {
        if let acc = SettingsHelper.googleAccount(for: groupID, in: appState) {
            let slot1 = acc.slot == 1, email = slot1 ? acc.signInEmail : acc.email
            if !acc.oauth {
                actionCard("Google sign-in", slot1 ? "Optional fallback when Antigravity IDE is closed." : "Required to read this account.") {
                    p.btn(slot1 ? "Set up" : "Sign in", slot1 ? .standard : .primary) { startOAuth(slot: acc.slot) }
                }
            } else if confirmActionKey == "sign-out:\(acc.slot)" {
                BentoCard { p.confirmBar("Sign out \(email.isEmpty ? "Google account" : email) from Gauge?", "Sign out", onCancel: { confirmActionKey = nil }) { runAction(toast: "Signed out") { try await appState.deleteGoogleAccount(slot: acc.slot) } } }
            } else {
                let help = acc.authExpired ? "Google rejected this sign-in. Sign in again to restore."
                    : (acc.duplicateOf > 0 ? "Same account as \(acc.duplicateOf == 1 ? "the IDE account" : "account \(acc.duplicateOf)")."
                        : ((slot1 && !acc.ideEmail.isEmpty && !email.isEmpty && acc.ideEmail.caseInsensitiveCompare(email) != .orderedSame) ? "Differs from IDE (\(acc.ideEmail)); used when IDE is closed."
                            : (slot1 ? "Fallback when IDE is closed or quota is stale." : "Read via Cloud Code API independently of the IDE.")))
                BentoCard {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(email.isEmpty ? "Google account" : email).font(GaugeFont.sans(12.5, weight: .medium)).foregroundColor(p.text).lineLimit(1)
                                if !acc.authExpired { p.tag("SIGNED IN") }
                            }
                            Text(help).font(GaugeFont.sans(11)).foregroundColor(p.faint)
                        }
                        Spacer(minLength: 4)
                        if acc.authExpired { p.btn("Re-auth", .primary) { startOAuth(slot: acc.slot) } }
                        else if slot1 { p.btn("Sign out", .danger) { confirmActionKey = "sign-out:\(acc.slot)" } }
                    }.bentoRowPad()
                }
            }
        }
    }
    @ViewBuilder
    private var dangerSection: some View {
        let isGoogleExtra = GaugeFormat.isGoogleExtraSlot(groupID) && (group?.slot ?? 0) > 1
        if isGoogleExtra {
            let who = (group?.accountName.isEmpty == false ? group!.accountName : nil) ?? (group?.email.isEmpty == false ? group!.email : nil) ?? group?.title ?? groupID
            if confirmActionKey == "remove-account" {
                BentoCard {
                    p.confirmBar("Remove \(who) from this device?", "Remove", onCancel: { confirmActionKey = nil }) {
                        runAction(toast: "Account removed", goRoot: true) {
                            if let slot = group?.slot { try await appState.deleteGoogleAccount(slot: slot) }
                        }
                    }
                }
            } else {
                actionCard("Remove account", "Removes this Google sign-in from Gauge only.") {
                    p.btn("Remove…", .danger) { confirmActionKey = "remove-account" }
                }
            }
        }
    }

    private func fieldListCard(_ fields: [SettingFieldState], autoOpen: Bool) -> some View {
        p.listCard(fields) { _, f in
            switch f.spec.kind {
            case .switch: switchRow(f)
            case .secret: secretRow(f, autoOpen: autoOpen)
            default: textOrNumberRow(f)
            }
        }
    }
    private func switchRow(_ f: SettingFieldState) -> some View {
        let onVal = f.spec.options.first ?? "chrome", offVal = f.spec.options.dropFirst().first ?? "off"
        return p.switchRow(f.spec.label, f.spec.help, isOn: Binding(get: { f.value == onVal }, set: { on in runAction { try await appState.saveSetting(key: f.spec.key, value: on ? onVal : offVal) } }))
    }
    @ViewBuilder
    private func secretRow(_ f: SettingFieldState, autoOpen: Bool) -> some View {
        if confirmActionKey == "clear:\(f.spec.key)" {
            p.confirmBar("Remove saved \(f.spec.label)?", "Remove", onCancel: { confirmActionKey = nil }) { runAction(toast: "Removed") { try await appState.deleteSetting(key: f.spec.key) } }
        } else {
            VStack(alignment: .leading, spacing: 7) {
                p.rowLabel(f.spec.label, f.spec.help)
                SecretEditorBlock(
                    configured: f.configured, maskedValue: f.value, emptyLabel: f.spec.optional ? "Not set" : "Required",
                    setLabel: "Set…", placeholder: f.spec.placeholder, secure: true, multiline: f.spec.multiline,
                    showCancel: !(autoOpen && !f.configured), isEditing: editingSecretKey == f.spec.key || (autoOpen && !f.configured), draft: $secretDraft,
                    onEdit: { on in
                        secretDraft = ""
                        editingSecretKey = on ? f.spec.key : nil
                        if on { confirmActionKey = nil }
                        router.isEditingInput = on
                    },
                    onSave: {
                        let trimmed = secretDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else {
                            router.showToast("Paste a value first")
                            return
                        }
                        runAction(toast: "Saved · refreshing…") {
                            try await appState.saveSetting(key: f.spec.key, value: trimmed)
                            editingSecretKey = nil
                            secretDraft = ""
                            router.isEditingInput = false
                        }
                    },
                    onRequestRemove: { confirmActionKey = "clear:\(f.spec.key)"; editingSecretKey = nil; router.isEditingInput = false },
                    onFocusChange: { router.isEditingInput = $0 || editingSecretKey != nil }
                )
            }
            .bentoRowPad()
        }
    }
    private func textOrNumberRow(_ f: SettingFieldState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                p.rowLabel(f.spec.label, f.spec.help)
                Spacer(minLength: 4)
                if let fl = fieldFlags[f.spec.key] { Text(fl.text).font(GaugeFont.sans(10.5, weight: .medium)).foregroundColor(fl.ok ? p.ok : p.danger) }
            }
            TextField(f.spec.placeholder.isEmpty ? f.spec.defaultValue : f.spec.placeholder, text: draftBinding(for: f), onEditingChanged: { editing in
                router.isEditingInput = editing
                if !editing { persistField(f, raw: fieldDrafts[f.spec.key] ?? (f.configured ? f.value : "")) }
            })
            .font(f.spec.kind == .number ? GaugeFont.mono(12) : GaugeFont.sans(12)).bentoInput(p)
            .onSubmit { persistField(f, raw: fieldDrafts[f.spec.key] ?? (f.configured ? f.value : "")) }
        }
        .bentoRowPad()
    }
    private func fieldsForCurrentPage() -> [SettingFieldState] {
        guard let sec = section else { return [] }
        return sec.fields.filter { $0.spec.key != AppIconChoice.settingKey }
    }
    private func draftBinding(for f: SettingFieldState) -> Binding<String> {
        Binding(get: { fieldDrafts[f.spec.key] ?? (f.configured ? f.value : "") }, set: { fieldDrafts[f.spec.key] = $0 })
    }
    private func flushPendingFields() {
        guard !fieldDrafts.isEmpty else { return }
        let all = fieldsForCurrentPage() + (GaugeFormat.isGoogleGroup(groupID) ? (appState.settingsSections.first(where: { $0.id == "google" })?.fields ?? []) : [])
        var seen = Set<String>()
        for f in all where seen.insert(f.spec.key).inserted {
            if let draft = fieldDrafts.removeValue(forKey: f.spec.key) { persistField(f, raw: draft) }
        }
    }
    private func persistField(_ f: SettingFieldState, raw input: String, presetDefault: Int? = nil) {
        let val = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if presetDefault == nil && val == (f.configured ? f.value : "") { return }
        Task {
            do {
                if val.isEmpty {
                    try await appState.deleteSetting(key: f.spec.key)
                    fieldDrafts.removeValue(forKey: f.spec.key)
                } else {
                    try await appState.saveSetting(key: f.spec.key, value: val)
                    if presetDefault != nil { fieldDrafts[f.spec.key] = val }
                }
                showFieldFlag(f.spec.key, text: presetDefault.map { val.isEmpty ? "Default (\($0)m)" : "Saved" } ?? (val.isEmpty && !f.spec.defaultValue.isEmpty ? "Reset to \(f.spec.defaultValue)" : "Saved"), ok: true)
            } catch {
                if presetDefault == nil { showFieldFlag(f.spec.key, text: "Not saved", ok: false) }
                router.showToast(error.localizedDescription)
            }
        }
    }
    private func runAction(toast: String? = nil, goRoot: Bool = false, _ work: @escaping () async throws -> Void) {
        Task {
            do {
                try await work()
                confirmActionKey = nil
                if let toast { router.showToast(toast) }
                if goRoot { router.route = .root }
            } catch { router.showToast(error.localizedDescription) }
        }
    }
    private func showFieldFlag(_ key: String, text: String, ok: Bool) {
        fieldFlags[key] = (text, ok)
        Task {
            try? await Task.sleep(for: .milliseconds(1600))
            if fieldFlags[key]?.text == text { fieldFlags.removeValue(forKey: key) }
        }
    }
    private func startOAuth(slot: Int) {
        router.oauthFromAddFlow = false
        router.showToast("Finish sign-in in your browser")
        Task { await appState.startGoogleOAuth(slot: slot) }
    }
    private func startColabOAuth() {
        router.oauthFromAddFlow = false
        router.showToast("Finish sign-in in your browser")
        Task { await appState.startColabOAuth() }
    }
    private func cancelColabOAuth() {
        router.oauthFromAddFlow = false
        router.showToast("Sign-in canceled")
        Task { await appState.cancelOAuth() }
    }
    private func refreshColab() {
        guard !refreshingColab else { return }
        refreshingColab = true
        let start = ContinuousClock.now
        Task {
            let (run, err) = await appState.engine.runOnce(name: "colab", manual: true)
            if ContinuousClock.now - start < .milliseconds(600) {
                try? await Task.sleep(for: .milliseconds(600) - (ContinuousClock.now - start))
            }
            refreshingColab = false
            if let err {
                if case EngineError.cooldown = err {
                    router.showToast("Recently refreshed; try in a moment")
                } else {
                    router.showToast(run.error.isEmpty ? err.localizedDescription : GaugeFormat.friendlyError(run.error))
                }
            } else {
                router.showToast("Refreshed")
            }
        }
    }
}

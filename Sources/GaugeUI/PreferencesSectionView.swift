import Foundation
import GaugeCore
import SwiftUI

struct PreferencesSectionView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var router: PopoverRouter
    var updateCommitting: Bool = false
    var onUpdateAction: () -> Void = {}
    @Environment(\.gaugePalette) private var p

    @ViewState private var proxyDraft = ""
    @ViewState private var editingProxy = false
    @ViewState private var proxyFlag = ""
    @ViewState private var proxyFlagOK = true
    @ViewState private var editingWebhook = false
    @ViewState private var webhookDraft = ""
    @ViewState private var confirmClearWebhook = false
    @ViewState private var showPayload = false
    @ViewState private var checkingUpdate = false
    @ViewState private var proxyDetectActive = false
    @ViewState private var agyDeviceNameDraft = ""
    @ViewState private var agyExtraHostsDraft = ""
    @ViewState private var activeAgyFields: Set<String> = []

    private var generalFields: [SettingFieldState] { appState.settingsSections.first(where: { $0.id == "general" })?.fields ?? [] }
    private var webhookField: SettingFieldState? { generalFields.first(where: { $0.spec.key == "webhook_url" }) }
    private var proxyField: SettingFieldState? { generalFields.first(where: { $0.spec.key == ProxyResolver.proxySettingKey }) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            startupCard
            appearanceCard
            menuBarIconCard
            agyUsageSyncCard.id("agy-usage")
            networkCard.id("network")
            webhookCard.id("webhook")
            aboutCard
        }
        .onAppear {
            appState.refreshLaunchAtLoginState()
            proxyDraft = (proxyField?.configured == true) ? (proxyField?.value ?? "") : ""
            syncAgyDrafts(from: appState.agySyncConfig)
            router.onCancelEditing = {
                editingProxy = false
                editingWebhook = false
                activeAgyFields.removeAll()
                proxyDraft = (proxyField?.configured == true) ? (proxyField?.value ?? "") : ""
                syncAgyDrafts(from: appState.agySyncConfig)
                router.isEditingInput = false
            }
        }
        .onChange(of: proxyField?.value) { newVal in
            let target = (proxyField?.configured == true) ? (newVal ?? "") : ""
            if target != proxyDraft { proxyDraft = target }
        }
        .onChange(of: appState.agySyncConfig) { newCfg in
            if !newCfg.enabled {
                activeAgyFields.removeAll()
                syncEditingFlag()
            }
            if activeAgyFields.isEmpty {
                syncAgyDrafts(from: newCfg)
            }
        }
        .onDisappear {
            saveProxy(proxyDraft)
            commitAgyTextDrafts(notifyInvalid: false)
            editingProxy = false
            editingWebhook = false
            activeAgyFields.removeAll()
            router.isEditingInput = false
        }
    }

    private func cardHead<T: View>(_ title: String, @ViewBuilder trailing: () -> T) -> some View {
        HStack {
            Text(title).font(GaugeFont.sans(12.5, weight: .semibold)).foregroundColor(p.text)
            Spacer()
            trailing()
        }
    }
    private func choiceTile<Preview: View>(selected: Bool, title: String, sub: String, padX: CGFloat = 9, action: @escaping () -> Void, @ViewBuilder preview: () -> Preview) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                preview()
                Text(title).font(GaugeFont.sans(12, weight: .semibold)).foregroundColor(p.text)
                Text(sub).font(GaugeFont.sans(10.5)).foregroundColor(p.faint).lineLimit(1)
            }.padding(.horizontal, padX).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
                .bentoSurface(selected ? p.surface : p.surfaceSub, border: selected ? p.text : p.line, radius: 11, lineWidth: selected ? 1.5 : 1)
        }.buttonStyle(.plain)
    }
    private var startupCard: some View {
        BentoCard {
            p.switchRow("Launch at login", "Open Gauge automatically when you sign in", isOn: Binding(
                get: { appState.launchAtLogin },
                set: { appState.setLaunchAtLogin($0) }
            ))
        }
    }
    private var appearanceCard: some View {
        BentoCard(padded: true) {
            cardHead("Appearance") { Text("Synced with Overview").font(GaugeFont.sans(11)).foregroundColor(p.faint) }
            HStack(spacing: 7) {
                ForEach([(AppTheme.system, "System", "Follow macOS"), (.light, "Light", "Warm paper"), (.dark, "Dark", "Obsidian")], id: \.0) { theme, title, sub in
                    choiceTile(selected: appState.theme == theme, title: title, sub: sub, action: { appState.setTheme(theme) }) {
                        Group {
                            if theme == .system {
                                LinearGradient(stops: [.init(color: Color(hex: 0xF7F7F4), location: 0.5), .init(color: Color(hex: 0x0B0C0E), location: 0.5)], startPoint: .leading, endPoint: .trailing)
                            } else {
                                ZStack(alignment: .leading) {
                                    Color(hex: theme == .light ? 0xF7F7F4 : 0x0B0C0E)
                                    Capsule().fill(Color(hex: theme == .light ? 0x121417 : 0xF2F3F5).opacity(theme == .light ? 0.78 : 0.8)).frame(width: 34, height: 5).padding(.leading, 6)
                                }
                            }
                        }.frame(height: 22).bentoSurface(.clear, border: p.line, radius: 6)
                    }
                }
            }
        }
    }
    private var menuBarIconCard: some View {
        BentoCard(padded: true) {
            Text("Menu bar icon").font(GaugeFont.sans(12.5, weight: .semibold)).foregroundColor(p.text)
            HStack(spacing: 7) {
                ForEach([(AppIconChoice.gauge, "Gauge", "Dial arc"), (.classic, "Classic", "Classic G")], id: \.0) { choice, title, sub in
                    let selected = appState.iconChoice == choice
                    choiceTile(selected: selected, title: title, sub: sub, padX: 10, action: { if !selected { Task { await appState.setIconChoice(choice) } } }) {
                        HStack {
                            GaugeBrandMark(choice: choice, size: 26)
                            Spacer()
                            HStack(spacing: 4) {
                                GaugeBrandMark(choice: choice, size: 13, monochrome: true)
                                Text("09:41").font(GaugeFont.mono(10, weight: .semibold)).foregroundColor(p.text)
                            }.padding(.horizontal, 7).frame(height: 22).background(p.surface2).clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
            p.divider(inset: 0)
            HStack(spacing: 8) {
                Text("Display").font(GaugeFont.sans(11.5, weight: .medium)).foregroundColor(p.muted)
                Spacer(minLength: 4)
                HStack(spacing: 3) {
                    ForEach([(MenuBarStyle.icon, "Icon"), (.bars, "Bars"), (.iconPercent, "Dial")], id: \.0) { style, label in
                        let on = appState.menuBarStyle == style
                        Button { if !on { Task { await appState.setMenuBarStyle(style) } } } label: {
                            Text(label).font(GaugeFont.sans(11, weight: on ? .semibold : .medium)).foregroundColor(on ? p.text : p.faint)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(on ? p.surface : Color.black.opacity(0.001)).clipShape(RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                        }.buttonStyle(InstantSegmentButtonStyle())
                    }
                }.padding(2).bentoSurface(p.surfaceSub, border: p.line, radius: 8)
            }
        }
    }

    private var agyUsageSyncCard: some View {
        let cfg = appState.agySyncConfig
        let status = appState.agyUsage.status
        let hasCloudError = !(status.cloudSyncError ?? "").isEmpty
        let hasRemoteShard = appState.agyUsage.shards.contains { $0.sourceKind != .local }
        let pillInfo: (String, PillStyleKind) = {
            if !cfg.enabled { return ("Off", .neutral) }
            if hasCloudError { return ("Error", .err) }
            if !status.cloudSyncRelay.isEmpty || hasRemoteShard {
                return ("Synced", .ok)
            }
            return ("Local", .accent)
        }()
        let cloudSubtitle: String = {
            if status.isCleaningUpCloud || (appState.isTogglingAgyCloudSync && !cfg.cloudSyncEnabled) {
                return "Cleaning up remote sync data…"
            }
            if !cfg.cloudSyncEnabled {
                return "Off · turning off removes cloud shards"
            }
            if !status.cloudSyncBucket.isEmpty && !status.cloudSyncRelay.isEmpty {
                return "Auto via \(status.cloudSyncRelay) · \(status.cloudSyncBucket)"
            }
            return "Auto via LAN gcloud or Google sign-in"
        }()

        return BentoCard(padded: true) {
            cardHead("Antigravity Usage") { p.pill(pillInfo.0, pillInfo.1) }
            HStack(spacing: 8) {
                p.rowLabel("Track tokens & est. cost", "Scan local & remote Antigravity transcripts")
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(
                    get: { cfg.enabled },
                    set: { enabled in
                        var next = buildDraftAgyConfig()
                        next.enabled = enabled
                        if !enabled {
                            activeAgyFields.removeAll()
                            syncEditingFlag()
                        }
                        saveAgyConfig(next)
                    }
                ))
                .labelsHidden()
                .toggleStyle(CarbonSwitchStyle())
            }

            if cfg.enabled {
                VStack(alignment: .leading, spacing: 10) {
                    p.divider(inset: 0)
                    HStack(spacing: 10) {
                        Text("This Mac name")
                            .font(GaugeFont.sans(11.5, weight: .medium))
                            .foregroundColor(p.muted)
                            .fixedSize()
                        TextField(AgySyncConfig.defaultDeviceName(), text: $agyDeviceNameDraft, onEditingChanged: { editing in
                            setAgyFieldEditing("device", editing: editing)
                        })
                        .font(GaugeFont.sans(12))
                        .bentoInput(p, height: 27, radius: 8, padX: 9)
                        .onSubmit { commitAgyTextDrafts() }
                    }

                    p.divider(inset: 0)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("REMOTE SSH TERMINALS")
                            .font(GaugeFont.sans(10, weight: .semibold))
                            .tracking(0.6)
                            .foregroundColor(p.faint)
                        HStack(spacing: 8) {
                            Text("Auto-discover IDE SSH hosts")
                                .font(GaugeFont.sans(12, weight: .medium))
                                .foregroundColor(p.text)
                            Spacer(minLength: 4)
                            Toggle("", isOn: Binding(
                                get: { cfg.autoDiscoverSSH },
                                set: { on in
                                    var next = buildDraftAgyConfig()
                                    next.autoDiscoverSSH = on
                                    saveAgyConfig(next)
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(CarbonSwitchStyle())
                        }

                        if cfg.autoDiscoverSSH && !status.discoveredSSHHosts.isEmpty {
                            WrapChipsLayout(spacing: 5, lineSpacing: 5) {
                                ForEach(status.discoveredSSHHosts, id: \.self) { host in
                                    sshHostChip(host: host, cfg: cfg, status: status)
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Extra SSH hosts")
                                .font(GaugeFont.sans(11, weight: .medium))
                                .foregroundColor(p.muted)
                            TextField("e.g. tokyo-vps, dev-box", text: $agyExtraHostsDraft, onEditingChanged: { editing in
                                setAgyFieldEditing("extraSSH", editing: editing)
                            })
                            .font(GaugeFont.sans(12))
                            .bentoInput(p, height: 27, radius: 8, padX: 9)
                            .onSubmit { commitAgyTextDrafts() }
                        }
                    }

                    p.divider(inset: 0)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("CLOUD SYNC")
                            .font(GaugeFont.sans(10, weight: .semibold))
                            .tracking(0.6)
                            .foregroundColor(p.faint)

                        HStack(spacing: 8) {
                            p.rowLabel("Cloud sync (GCS)", cloudSubtitle)
                            Spacer(minLength: 4)
                            Toggle("", isOn: Binding(
                                get: { cfg.cloudSyncEnabled },
                                set: { on in toggleAgyCloudSync(on) }
                            ))
                            .labelsHidden()
                            .toggleStyle(CarbonSwitchStyle())
                            .disabled(appState.isTogglingAgyCloudSync || status.isCleaningUpCloud)
                        }

                        if cfg.cloudSyncEnabled && status.needsCloudSignIn && !appState.isTogglingAgyCloudSync && !status.isCleaningUpCloud {
                            let signingIn: Bool = {
                                if case .waiting(_, _, .antigravity) = appState.oauthState { return true }
                                return false
                            }()
                            HStack(spacing: 8) {
                                Text("No gcloud host found on LAN")
                                    .font(GaugeFont.sans(11))
                                    .foregroundColor(p.muted)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                p.btn(signingIn ? "Signing in…" : "Sign in", .standard, disabled: signingIn) {
                                    Task { await appState.startGoogleOAuth(slot: 1) }
                                }
                            }
                        }

                        if let err = status.cloudSyncError, !err.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(GaugeFormat.friendlyError(err))
                                    .font(GaugeFont.sans(11))
                                    .lineLimit(2)
                            }
                            .foregroundColor(p.danger)
                        }
                    }
                }
                .onDisappear {
                    activeAgyFields.removeAll()
                    syncEditingFlag()
                }
            }
        }
    }

    private func sshHostChip(host: String, cfg: AgySyncConfig, status: AgySyncStatus) -> some View {
        let isDisabled = cfg.disabledSSHHosts.contains(host)
        let sshErr = status.sshErrors[host]
        let hasCached = appState.agyUsage.shards.contains {
            $0.sourceKind == .ssh && ($0.deviceName == host || $0.deviceId == AgyUsageShard.sanitizeDeviceId("ssh-\(host)"))
        }
        let dotColor: Color = isDisabled
            ? p.faint.opacity(0.42)
            : (sshErr != nil ? p.warn : (hasCached ? p.ok : p.accent))
        let tip: String = {
            if isDisabled { return "\(host) (disabled) — click to enable" }
            if let sshErr { return "\(host) · \(sshErr) — click to disable" }
            if hasCached { return "\(host) · connected — click to disable" }
            return "\(host) · discovered — click to disable"
        }()

        return Button {
            var next = buildDraftAgyConfig()
            if next.disabledSSHHosts.contains(host) {
                next.disabledSSHHosts.removeAll { $0 == host }
            } else {
                next.disabledSSHHosts.append(host)
            }
            saveAgyConfig(next)
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                Text(host)
                    .font(GaugeFont.mono(11, weight: isDisabled ? .regular : .medium))
                    .foregroundColor(isDisabled ? p.faint : p.text)
                    .strikethrough(isDisabled, color: p.faint)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .bentoSurface(p.surfaceSub, border: isDisabled ? p.line : p.lineStrong, radius: 7)
            .opacity(isDisabled ? 0.7 : 1)
        }
        .buttonStyle(.plain)
        .help(tip)
    }

    private func syncAgyDrafts(from cfg: AgySyncConfig) {
        agyDeviceNameDraft = cfg.deviceName
        agyExtraHostsDraft = cfg.extraSSHHosts.joined(separator: ", ")
    }

    private func syncEditingFlag() {
        router.isEditingInput = editingProxy || editingWebhook || !activeAgyFields.isEmpty
    }

    private func setAgyFieldEditing(_ field: String, editing: Bool) {
        if editing {
            activeAgyFields.insert(field)
        } else {
            activeAgyFields.remove(field)
            commitAgyTextDrafts()
        }
        syncEditingFlag()
    }

    private func parsedExtraSSHHostsDraft() -> [String] {
        agyExtraHostsDraft
            .split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == " " })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func buildDraftAgyConfig() -> AgySyncConfig {
        var cfg = appState.agySyncConfig
        cfg.deviceName = agyDeviceNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        cfg.extraSSHHosts = parsedExtraSSHHostsDraft()
        return cfg.normalized()
    }

    private func commitAgyTextDrafts(notifyInvalid: Bool = true) {
        let invalidHosts = parsedExtraSSHHostsDraft().filter { !AgySSHScanner.isValidSSHHost($0) }
        let next = buildDraftAgyConfig()
        if notifyInvalid, !invalidHosts.isEmpty {
            let sample = invalidHosts.prefix(2).joined(separator: ", ")
            router.showToast("Ignored invalid SSH \(invalidHosts.count == 1 ? "host" : "hosts"): \(sample)")
            agyExtraHostsDraft = next.extraSSHHosts.joined(separator: ", ")
        }
        guard next != appState.agySyncConfig.normalized() else { return }
        saveAgyConfig(next)
    }

    private func saveAgyConfig(_ config: AgySyncConfig) {
        Task {
            do {
                try await appState.saveAgySyncConfig(config)
            } catch {
                router.showToast(error.localizedDescription)
            }
        }
    }

    private func toggleAgyCloudSync(_ enabled: Bool) {
        guard !appState.isTogglingAgyCloudSync else { return }
        let draft = buildDraftAgyConfig()
        Task {
            let message = await appState.setAgyCloudSyncEnabled(enabled, baseConfig: draft)
            if !message.isEmpty {
                router.showToast(message)
            }
        }
    }
    private var networkCard: some View {
        let cfg = appState.proxyConfig, report = appState.proxyTestReport, origin = cfg.source == "environment" ? "env" : (cfg.source == "system" ? "system" : "")
        let routeLine = report.map { $0.ok ? "Reached Google in \(max(1, $0.latencyMS)) ms" : "Failed — \($0.error.isEmpty ? "no response" : $0.error)" }
            ?? (!cfg.url.isEmpty ? (origin.isEmpty ? cfg.url : "\(cfg.url) · \(origin)") : (cfg.source == "setting" ? "Proxy disabled" : "No proxy configured"))
        return BentoCard(padded: true) {
            cardHead("Network proxy") { p.pill(!cfg.url.isEmpty ? (cfg.source == "setting" ? "Custom" : "Automatic") : "Direct", !cfg.url.isEmpty ? .ok : .neutral) }
            HStack(spacing: 6) {
                Text(routeLine).font(GaugeFont.sans(11)).foregroundColor(report.map { $0.ok ? p.ok : p.danger } ?? p.muted).lineLimit(1)
                Spacer(minLength: 4)
                if !proxyFlag.isEmpty { Text(proxyFlag).font(GaugeFont.sans(10.5, weight: .medium)).foregroundColor(proxyFlagOK ? p.ok : p.danger) }
            }
            TextField("http://127.0.0.1:7890", text: $proxyDraft, onEditingChanged: { editing in
                editingProxy = editing
                syncEditingFlag()
                if !editing { saveProxy(proxyDraft) }
            })
            .font(GaugeFont.sans(12)).bentoInput(p).onSubmit { saveProxy(proxyDraft) }
            HStack(spacing: 6) {
                p.btn(appState.isTestingProxy && !proxyDetectActive ? "Testing…" : "Test route", disabled: appState.isTestingProxy) { runProxyTest(detect: false) }
                p.btn(appState.isTestingProxy && proxyDetectActive ? "Detecting…" : "Detect local proxy", .primary, disabled: appState.isTestingProxy) { runProxyTest(detect: true) }
            }
            if let report {
                p.divider(inset: 0)
                if report.candidates.isEmpty {
                    Text("No local proxy answered on standard ports (Clash, Surge, v2rayN).").font(GaugeFont.sans(11)).foregroundColor(p.faint)
                } else {
                    Text("DETECTED LOCAL PROXIES").font(GaugeFont.sans(10, weight: .semibold)).tracking(0.6).foregroundColor(p.faint)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 5)], alignment: .leading, spacing: 5) {
                        ForEach(report.candidates) { cand in
                            Button {
                                proxyDraft = cand.url
                                saveProxy(cand.url, toast: "Proxy set · refreshing…")
                            } label: {
                                HStack(spacing: 4) {
                                    Text(cand.url.replacingOccurrences(of: "http://", with: "")).font(GaugeFont.mono(11)).foregroundColor(p.text).lineLimit(1)
                                    Text("\(max(1, cand.latencyMS))ms").font(GaugeFont.mono(10)).foregroundColor(p.faint)
                                }
                                .padding(.horizontal, 8).frame(height: 25).bentoSurface(p.surfaceSub, border: p.lineStrong, radius: 7)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            Text("Loopback calls to 127.0.0.1 (local IDE) always bypass the proxy.").font(GaugeFont.sans(11)).foregroundColor(p.faint)
        }
    }

    private func runProxyTest(detect: Bool) {
        proxyDetectActive = detect
        Task { await appState.testProxy(override: proxyDraft.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
    private func saveProxy(_ raw: String, toast: String? = nil) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if toast == nil && trimmed == ((proxyField?.configured == true) ? (proxyField?.value ?? "") : "") { return }
        Task {
            do {
                if trimmed.isEmpty { try await appState.deleteSetting(key: ProxyResolver.proxySettingKey) }
                else { try await appState.saveSetting(key: ProxyResolver.proxySettingKey, value: trimmed) }
                if let toast { router.showToast(toast) } else {
                    proxyFlagOK = true
                    proxyFlag = "Saved"
                    try? await Task.sleep(for: .milliseconds(1600))
                    if proxyFlag == "Saved" { proxyFlag = "" }
                }
            } catch {
                if toast == nil {
                    proxyFlagOK = false
                    proxyFlag = "Not saved"
                }
                router.showToast(error.localizedDescription)
            }
        }
    }
    private var webhookCard: some View {
        let configured = webhookField?.configured == true
        return BentoCard(padded: true) {
            cardHead("Alerts & notifications") { p.pill(appState.usageNotificationsEnabled || configured ? "Active" : "Off", appState.usageNotificationsEnabled || configured ? .ok : .neutral) }
            HStack(spacing: 8) {
                p.rowLabel("Usage notifications", "Alert on low quota (≤20%), depletion & reset")
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(get: { appState.usageNotificationsEnabled }, set: { val in Task { await appState.setUsageNotifications(val) } })).labelsHidden().toggleStyle(CarbonSwitchStyle())
            }
            p.divider(inset: 0)
            Text("Webhook POSTs JSON when a subscription changes status or runs low.").font(GaugeFont.sans(11)).foregroundColor(p.faint)
            if confirmClearWebhook {
                p.confirmBar("Remove saved webhook URL?", "Remove", compact: true, onCancel: { confirmClearWebhook = false }) {
                    Task {
                        try? await appState.deleteSetting(key: "webhook_url")
                        confirmClearWebhook = false
                        router.showToast("Removed")
                    }
                }
            } else {
                SecretEditorBlock(
                    configured: configured, maskedValue: webhookField?.value ?? "Saved", emptyLabel: "Not configured",
                    setLabel: "Set URL…", placeholder: "https://hooks.slack.com/services/…", secure: false, isEditing: editingWebhook, draft: $webhookDraft,
                    onEdit: { on in
                        if on { webhookDraft = "" }
                        editingWebhook = on
                        syncEditingFlag()
                    },
                    onSave: {
                        let trimmed = webhookDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else {
                            router.showToast("Paste a value first")
                            return
                        }
                        Task {
                            do {
                                try await appState.saveSetting(key: "webhook_url", value: trimmed)
                                editingWebhook = false
                                syncEditingFlag()
                                router.showToast("Saved")
                            } catch { router.showToast(error.localizedDescription) }
                        }
                    },
                    onRequestRemove: { confirmClearWebhook = true; editingWebhook = false; syncEditingFlag() },
                    onFocusChange: { focused in
                        if focused { router.isEditingInput = true } else { syncEditingFlag() }
                    }
                )
            }
            p.divider(inset: 0)
            Button { showPayload.toggle() } label: {
                HStack(spacing: 4) {
                    Text("Payload format")
                    Spacer()
                    Text("JSON")
                    Image(systemName: showPayload ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .font(GaugeFont.sans(11, weight: .medium)).foregroundColor(p.faint)
            }
            .buttonStyle(.plain)
            if showPayload {
                Text("{\n  \"text\": \"Gauge · antigravity: Claude & GPT at 12%\",\n  \"provider\": \"antigravity\",\n  \"message\": \"Claude & GPT at 12%\",\n  \"source\": \"gauge\"\n}")
                    .font(GaugeFont.mono(10, weight: .regular)).foregroundColor(p.muted).padding(9).frame(maxWidth: .infinity, alignment: .leading).bentoSurface(p.surfaceSub, border: p.line, radius: 9)
            }
        }
    }
    private var aboutCard: some View {
        let upd = appState.updateStatus
        let state: UpdateState = updateCommitting ? .installing : upd.state
        let pct = max(0, min(99, upd.progress))
        let subtitle: String = {
            switch state {
            case .downloading: return "Downloading v\(upd.latest) (\(pct)%)…"
            case .verifying: return "Verifying v\(upd.latest)…"
            case .readyToRestart: return "v\(upd.latest) ready to restart"
            case .installing: return "Restarting into v\(upd.latest)…"
            default: return upd.available ? "Release \(upd.latest) available" : "Up to date"
            }
        }()
        let (btnTitle, btnKind, btnDisabled, isAction): (String, BentoBtnKind, Bool, Bool) = {
            switch state {
            case .downloading: return ("\(pct)%", .standard, true, true)
            case .verifying: return ("Verifying…", .standard, true, true)
            case .readyToRestart: return ("Restart", .primary, false, true)
            case .installing: return ("Restarting…", .standard, true, true)
            default:
                if upd.available {
                    return upd.canApply ? ("Update", .primary, false, true) : ("Release page", .standard, false, true)
                }
                return (checkingUpdate ? "Checking…" : "Check", .standard, checkingUpdate, false)
            }
        }()
        return BentoCard {
            HStack(spacing: 10) {
                GaugeBrandMark(choice: appState.iconChoice, size: 18).frame(width: 26, height: 26).bentoSurface(p.surfaceSub, border: p.line, radius: 8)
                p.rowLabel("Gauge", subtitle, singleLine: true)
                Spacer(minLength: 4)
                p.tag(upd.current.isEmpty ? "dev" : upd.current)
                p.btn(btnTitle, btnKind, disabled: btnDisabled) {
                    if isAction {
                        onUpdateAction()
                    } else {
                        checkingUpdate = true
                        Task {
                            await appState.checkForUpdates()
                            checkingUpdate = false
                            let st = appState.updateStatus
                            router.showToast(st.state == .error ? (st.error.isEmpty ? "Update check failed" : "Update check failed: \(GaugeFormat.friendlyError(st.error))") : (st.available ? "Release \(st.latest) available" : "Gauge is up to date"))
                        }
                    }
                }
            }
            .bentoRowPad()
        }
    }
}

private struct WrapChipsLayout: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineH: CGFloat = 0
        var maxLineW: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            let w = min(sz.width, maxW)
            if x > 0 && x + w > maxW {
                maxLineW = max(maxLineW, x - spacing)
                x = 0
                y += lineH + lineSpacing
                lineH = 0
            }
            x += w + spacing
            lineH = max(lineH, sz.height)
        }
        maxLineW = max(maxLineW, max(0, x - spacing))
        return CGSize(width: proposal.width ?? maxLineW, height: y + lineH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineH: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            let clampedW = min(sz.width, bounds.width)
            if x > bounds.minX && x + clampedW > bounds.maxX {
                x = bounds.minX
                y += lineH + lineSpacing
                lineH = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: clampedW, height: sz.height))
            x += clampedW + spacing
            lineH = max(lineH, sz.height)
        }
    }
}

import Foundation
import GaugeCore
import SwiftUI

/// Explicit alias for `SwiftUI.State` so CommandLineTools builds without `SwiftUIMacros` compile cleanly.
public typealias ViewState<Value> = SwiftUI.State<Value>

public struct GaugePalette: Sendable {
    public let bg, surface, surface2, surfaceSub, line, lineStrong: Color
    public let text, muted, faint, accent, accent2, ok, warn, danger, track: Color
    public let isDark: Bool
    public let gemini = Color(hex: 0x2F6FEB), claude = Color(hex: 0xD97757)
    public let commandCode = Color(hex: 0x7C5CFF), openDesign = Color(hex: 0x0E9F8E), gcp = Color(hex: 0xE37400)

    public static let light = GaugePalette(
        bg: Color(hex: 0xF7F7F4), surface: Color(hex: 0xFFFFFF), surface2: Color(hex: 0xF0F0EA),
        surfaceSub: Color(hex: 0xF6F6F3), line: Color(hex: 0xE3E3DC), lineStrong: Color(hex: 0xD2D2C9),
        text: Color(hex: 0x121417), muted: Color(hex: 0x313740), faint: Color(hex: 0x4E5560),
        accent: Color(hex: 0x2F6FEB), accent2: Color(hex: 0x6B4DF0), ok: Color(hex: 0x12805C),
        warn: Color(hex: 0xB06400), danger: Color(hex: 0xC8403A), track: Color(hex: 0xE9E9E2), isDark: false
    )
    public static let dark = GaugePalette(
        bg: Color(hex: 0x0B0C0E), surface: Color(hex: 0x141619), surface2: Color(hex: 0x1B1E23),
        surfaceSub: Color(hex: 0x191C20), line: Color(hex: 0x262930), lineStrong: Color(hex: 0x33373F),
        text: Color(hex: 0xF2F3F5), muted: Color(hex: 0xD0D5DC), faint: Color(hex: 0xA6ACB5),
        accent: Color(hex: 0x6D97FF), accent2: Color(hex: 0x9B7BFF), ok: Color(hex: 0x41C996),
        warn: Color(hex: 0xE5A648), danger: Color(hex: 0xF0736A), track: Color(hex: 0x262A30), isDark: true
    )

    public static func forScheme(_ scheme: ColorScheme) -> GaugePalette { scheme == .dark ? .dark : .light }
    public func tint(for provider: String, metric: String = "") -> Color {
        if LayoutBuilder.metricBase(metric) == "claude_models" { return claude }
        return ["commandcode": commandCode, "opendesign": openDesign, "gcp": gcp, "gcp-billing": gcp, "gcp-monitoring": gcp][provider] ?? gemini
    }
}

private struct GaugePaletteKey: EnvironmentKey { static let defaultValue = GaugePalette.light }
extension EnvironmentValues {
    var gaugePalette: GaugePalette {
        get { self[GaugePaletteKey.self] }
        set { self[GaugePaletteKey.self] = newValue }
    }
}

public extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, opacity: alpha)
    }
}

enum GaugeFont {
    static func sans(_ size: CGFloat, weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
    static func mono(_ size: CGFloat, weight: Font.Weight = .medium) -> Font { .system(size: size, weight: weight, design: .monospaced) }
}

enum QuotaTone: Sendable { case ok, warning, danger }
enum PlanTierKind: Sendable {
    case ultra, pro, free
    static func from(_ t: String) -> PlanTierKind { t.localizedCaseInsensitiveContains("ultra") ? .ultra : (t.localizedCaseInsensitiveContains("pro") ? .pro : .free) }
}

enum GaugeFormat {
    static let severityOrder: [QuotaStatus] = [.expiredAuth, .error, .unconfigured, .warning, .running, .idle, .ok]
    static let shortMetricNames = ["compute_units": "Colab", "flow_credits": "Flow credits", "gemini_cli_requests": "CLI calls", "paid_api_requests_10m": "API calls · 10m", "credits_remaining": "Credits", "month_to_date_cost": "Cost"]
    private static let networkNeedles = ["timeout", "timed out", "deadline", "no route", "network is unreachable", "connection refused", "proxyconnect", "dial tcp", "tls handshake", "no such host", "eof", "could not connect", "internet connection appears to be offline"]

    static func tone(for percent: Double) -> QuotaTone { percent <= 5 ? .danger : (percent < 25 ? .warning : .ok) }
    static func isSessionProvider(_ p: String) -> Bool { p == "google-flow" || p == "colab" }
    static func isStale(_ s: QuotaSnapshot) -> Bool { s.status == .error || s.status == .expiredAuth }
    static func isGoogleGroup(_ id: String) -> Bool { id == "google" || id == LayoutBuilder.sessionGroupID || isGoogleExtraSlot(id) }
    static func isOAuthSlot(_ id: String) -> Bool { id == "google" || isGoogleExtraSlot(id) }
    static func isGoogleExtraSlot(_ id: String) -> Bool { id.hasPrefix("google-") && Int(id.dropFirst(7)) != nil }
    static func severityRank(_ s: QuotaStatus) -> Int { severityOrder.firstIndex(of: s) ?? severityOrder.count }
    static func themeIcon(_ t: AppTheme) -> String { t == .light ? "sun.max.fill" : (t == .dark ? "moon.fill" : "circle.lefthalf.filled") }
    static func themeLabel(_ t: AppTheme) -> String { t == .light ? "Light" : (t == .dark ? "Dark" : "Follow system") }
    static func minutes(_ m: Int) -> String { m >= 60 && m % 60 == 0 ? "\(m / 60)h" : (m > 0 ? "\(m)m" : "\(m)") }
    static func isNetworkError(_ msg: String) -> Bool { networkNeedles.contains { msg.lowercased().contains($0) } }
    static func isAutoCookiePause(provider: String, status: QuotaStatus, error: String, browserCookiesEnabled: Bool = true) -> Bool {
        status == .expiredAuth && isSessionProvider(provider) && browserCookiesEnabled && !error.localizedCaseInsensitiveContains("update the cookie")
    }
    static func number(_ value: Double, unit: String) -> String {
        guard value.isFinite else { return "—" }
        let nf = NumberFormatter(), cur = unit.count == 3 && unit.allSatisfy { $0.isASCII && $0.isUppercase }
        nf.locale = Locale(identifier: "en_US")
        nf.numberStyle = .decimal
        nf.minimumFractionDigits = cur ? 2 : 0
        nf.maximumFractionDigits = unit == "%" ? 0 : (cur ? 2 : (abs(value) >= 1000 ? 0 : 1))
        return nf.string(from: NSNumber(value: value)) ?? String(format: "%.0f", value)
    }
    static func duration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded())), m = s / 60, h = m / 60
        return s < 60 ? "\(s)s" : (m < 60 ? "\(m)m" : (h < 24 ? (m % 60 != 0 ? "\(h)h \(m % 60)m" : "\(h)h") : "\(h / 24)d \(h % 24)h"))
    }
    static func ago(_ date: Date?, now: Date) -> String {
        guard let date, date.timeIntervalSince1970 > 0 else { return "—" }
        let s = max(0, now.timeIntervalSince(date))
        return s < 5 ? "now" : "\(duration(s)) ago"
    }
    static func settingsAgo(_ date: Date?, now: Date = Date()) -> String {
        guard let date, date.timeIntervalSince1970 > 0 else { return "" }
        let s = Int(max(0, now.timeIntervalSince(date)))
        return s < 60 ? "just now" : (s < 3600 ? "\(s / 60)m ago" : (s < 86400 ? "\(s / 3600)h ago" : "\(s / 86400)d ago"))
    }
    static func countdown(_ target: Date?, now: Date) -> (text: String, soon: Bool, urgent: Bool) {
        guard let target else { return ("not started", false, false) }
        let d = target.timeIntervalSince(now)
        return d <= 0 ? ("due", false, false) : (duration(d), d <= 3600, d <= 900)
    }
    static func friendlyError(_ message: String) -> String {
        let text = message.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        if isNetworkError(text) { return "No connection — check proxy settings" }
        let stripped = text.replacingOccurrences(of: #"^[a-zA-Z][a-zA-Z ]*: "#, with: "", options: .regularExpression)
        return stripped.count > 120 ? String(stripped.prefix(120)) : stripped
    }
    static func baseGroupID(_ id: String) -> String {
        if id == LayoutBuilder.sessionGroupID { return "google" }
        if let dash = id.lastIndex(of: "-"), Int(id[id.index(after: dash)...]) != nil { return String(id[..<dash]) }
        return id
    }
    static func instanceSlot(of id: String) -> (base: String, slot: Int)? {
        guard let dash = id.lastIndex(of: "-"), let slot = Int(id[id.index(after: dash)...]), slot >= 2 else { return nil }
        let base = String(id[..<dash])
        return (base == "commandcode" || base == "opendesign") ? (base, slot) : nil
    }
    static func refreshSummaryToast(runs: [ProviderRunState], browserCookiesOn: Bool) -> String {
        let active = runs.filter { $0.status != .unconfigured }
        if active.isEmpty { return "Refreshed" }
        var ok = 0, failed = 0, paused = 0, cooldown = 0
        for r in active {
            if r.error == "cooldown" { cooldown += 1 }
            else if isAutoCookiePause(provider: r.provider, status: r.status, error: r.error, browserCookiesEnabled: browserCookiesOn) { paused += 1 }
            else if r.status == .error || r.status == .expiredAuth { failed += 1 }
            else if r.status == .ok { ok += 1 }
        }
        if ok == 0 && failed == 0 && paused == 0 && cooldown > 0 { return "Recently refreshed · try in a moment" }
        if failed > 0 && ok > 0 { return "Updated · \(failed) \(failed == 1 ? "source" : "sources") stale" }
        if failed > 0 { return "Still failing — click stale to check settings" }
        return paused > 0 ? "Refreshed · waiting on Chrome cookie" : "Refreshed"
    }
}

public enum SettingsRootTab: String, Equatable, Sendable { case accounts, preferences }
public enum DetailSubTab: String, Equatable, Sendable { case cards, config }
public enum SettingsRoute: Equatable, Sendable { case root, section(id: String, tab: DetailSubTab), add, addInstance(provider: String) }

@MainActor
public final class PopoverRouter: ObservableObject {
    @Published public var isSettingsOpen = false
    @Published public var rootTab: SettingsRootTab = .accounts
    @Published public var route: SettingsRoute = .root
    @Published public var pendingPrefScroll: String?
    @Published public var toastMessage: String?
    @Published public var isEditingInput = false
    @Published public var oauthFromAddFlow = false
    private var navStack: [SettingsRoute] = []
    private var toastTask: Task<Void, Never>?
    public var onCancelEditing: (() -> Void)?
    public init() {}

    private func resetNav() {
        navStack.removeAll()
        pendingPrefScroll = nil
        isEditingInput = false
    }
    public func openSettings(routeString: String? = nil) {
        resetNav()
        rootTab = .accounts
        route = parseRoute(routeString)
        isSettingsOpen = true
    }
    public func closeSettings() {
        resetNav()
        isSettingsOpen = false
        route = .root
    }
    public func navigate(to target: SettingsRoute, resetToRoot: Bool = false) {
        guard route != target else { return }
        if resetToRoot { navStack = [.root] } else if navStack.last != route { navStack.append(route) }
        route = target
        isEditingInput = false
    }
    @discardableResult
    public func back() -> Bool {
        if route == .root {
            closeSettings()
            return false
        }
        isEditingInput = false
        if let prev = navStack.popLast() { route = prev }
        else if case .addInstance = route { route = .add }
        else { route = .root }
        return true
    }
    public func showToast(_ raw: String) {
        let cleaned = raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        toastMessage = cleaned.count > 90 ? String(cleaned.prefix(89)) + "…" : cleaned
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2400))
            if !Task.isCancelled { self?.toastMessage = nil }
        }
    }
    public func clearTransientOnHide() {
        toastTask?.cancel()
        toastTask = nil
        toastMessage = nil
        isEditingInput = false
    }
    public func captureHandoffState(isPopoverOpen: Bool) -> [String: JSONValue] {
        var ser = ""
        switch route {
        case .root: ser = rootTab == .preferences ? "general" : ""
        case .add: ser = "add"
        case .addInstance(let p): ser = "add/\(p)"
        case .section(let id, let tab): ser = tab == .config ? "\(id)/connection" : id
        }
        return ["popover_open": .bool(isPopoverOpen), "settings_open": .bool(isSettingsOpen), "settings_route": .string(isSettingsOpen ? ser : "")]
    }
    public func restoreHandoff(_ payload: HandoffPayload) {
        if case .bool(true) = payload.appState["settings_open"] {
            if case .string(let s) = payload.appState["settings_route"], !s.isEmpty { openSettings(routeString: s) } else { openSettings() }
        }
        if !payload.toVersion.isEmpty { showToast("Updated to v\(payload.toVersion)") }
    }
    private func parseRoute(_ raw: String?) -> SettingsRoute {
        let clean = (raw ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        if clean.isEmpty { return .root }
        if clean == "add" { return .add }
        if clean.hasPrefix("add/") { return ["commandcode", "opendesign"].contains(String(clean.dropFirst(4))) ? .addInstance(provider: String(clean.dropFirst(4))) : .add }
        let parts = clean.split(separator: "/", maxSplits: 1).map(String.init), id = parts[0], sub = parts.count > 1 ? parts[1] : ""
        if ["general", "preferences", "network", "webhook"].contains(id) {
            rootTab = .preferences
            pendingPrefScroll = ["network", "webhook"].contains(id) ? id : (["network", "webhook"].contains(sub) ? sub : nil)
            return .root
        }
        return .section(id: id, tab: ["connection", "schedule", "config"].contains(sub) ? .config : .cards)
    }
}

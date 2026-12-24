import Foundation
import UserNotifications

// MARK: - Shared Quota Series Helpers

public extension QuotaSnapshot {
    var resolvedSeries: [QuotaSeries] {
        series.isEmpty ? [QuotaSeries(label: label, remaining: remaining, total: total, unit: unit, resetAt: resetAt)] : series
    }

    /// Returns the window name (e.g. `"weekly"`) of the longest sibling window in the same scope
    /// that is exhausted (`<= 0%`), meaning `series` is effectively blocked even if its shorter
    /// bucket has reset or not started yet.
    func exhaustedParentWindow(for series: QuotaSeries) -> String? {
        guard series.percentRemaining != nil,
              let dur = UsagePace.windowDuration(for: series.label) else { return nil }
        let scope = Self.seriesScopePrefix(series.label)
        return resolvedSeries
            .compactMap { parent -> (name: String, duration: TimeInterval)? in
                guard let pct = parent.percentRemaining, pct <= 0.0001,
                      Self.seriesScopePrefix(parent.label) == scope,
                      let parentDur = UsagePace.windowDuration(for: parent.label),
                      parentDur > dur else { return nil }
                return (Self.seriesWindowName(parent.label), parentDur)
            }
            .max(by: { $0.duration < $1.duration })?
            .name
    }

    private static func seriesScopePrefix(_ label: String) -> String {
        guard let dot = label.lastIndex(of: "·") else { return "" }
        return label[..<dot].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func seriesWindowName(_ label: String) -> String {
        guard let dot = label.lastIndex(of: "·") else { return label.trimmingCharacters(in: .whitespacesAndNewlines) }
        return label[label.index(after: dot)...].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public extension QuotaSeries {
    var percentRemaining: Double? {
        guard (unit.isEmpty || unit == "%"), total > 0 else { return nil }
        return max(0, min(100, (remaining / total) * 100))
    }
}

// MARK: - Menu Bar Display Style & Summary

public enum MenuBarStyle: String, CaseIterable, Codable, Sendable {
    case icon, bars
    case iconPercent = "icon_percent"
    public static let settingKey = "menubar_style"

    public static func normalized(_ raw: String?) -> MenuBarStyle {
        raw.flatMap { MenuBarStyle(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) } ?? .iconPercent
    }
}

public struct MenuBarSummary: Equatable, Sendable {
    public var primaryPercent: Double
    public var secondaryPercent: Double?
    public var label: String

    public init(primaryPercent: Double, secondaryPercent: Double? = nil, label: String = "") {
        self.primaryPercent = primaryPercent
        self.secondaryPercent = secondaryPercent
        self.label = label
    }

    public static func from(overview: OverviewSnapshot) -> MenuBarSummary? {
        var shortMin: (pct: Double, label: String)?
        var longMin: Double?
        var anyMin: (pct: Double, label: String)?

        for g in overview.layout where !g.hidden {
            for item in g.items where !item.hidden {
                guard let snap = overview.quotas.first(where: { $0.provider == item.provider && $0.metric == item.metric }) else { continue }
                for s in snap.resolvedSeries {
                    guard let pct = s.percentRemaining else { continue }
                    if anyMin == nil || pct < anyMin!.pct { anyMin = (pct, item.label) }
                    if let dur = UsagePace.windowDuration(for: s.label) {
                        if dur <= 86_400 {
                            if shortMin == nil || pct < shortMin!.pct { shortMin = (pct, item.label) }
                        } else if longMin == nil || pct < longMin! {
                            longMin = pct
                        }
                    }
                }
            }
        }
        guard let primary = shortMin ?? anyMin else { return nil }
        return MenuBarSummary(primaryPercent: primary.pct, secondaryPercent: shortMin != nil ? longMin : nil, label: primary.label)
    }
}

// MARK: - Usage Pace Projection

public struct UsagePace: Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        case farBehind, behind, onTrack, ahead, farAhead
        public var isAhead: Bool { self == .ahead || self == .farAhead }
    }

    public let stage: Stage
    public let deltaPercent: Double
    public let expectedRemainingPercent: Double
    public let etaSeconds: TimeInterval?
    public let willLastToReset: Bool

    public var summaryText: String {
        let r = Int(deltaPercent.rounded())
        let signed = r > 0 ? "+\(r)%" : "\(r)%"
        let head = stage == .onTrack ? "On track" : (stage.isAhead ? "Ahead (\(signed))" : "Behind (\(signed))")
        let tail = willLastToReset ? "Lasts to reset" : (etaSeconds.map { "Runs out in \(Self.formatSpan($0))" } ?? "Near limit")
        return "Pace: \(head) · \(tail)"
    }

    /// Compact inline label aligned with Gauge's single-line header aesthetics (`nil` when quietly on track).
    public var compactLabel: String? {
        let r = Int(deltaPercent.rounded())
        switch stage {
        case .ahead, .farAhead:
            if let eta = etaSeconds, eta > 0 { return "↑ +\(r)% · ~\(Self.formatSpan(eta))" }
            return "↑ +\(r)%"
        case .behind, .farBehind:
            return "\(r)%"
        case .onTrack:
            return nil
        }
    }

    public static func formatSpan(_ seconds: TimeInterval, includeSeconds: Bool = false) -> String {
        let s = max(0, Int(seconds.rounded()))
        if includeSeconds && s < 60 { return "\(s)s" }
        let m = max(1, (s + 30) / 60), h = m / 60
        if m < 60 { return "\(m)m" }
        if h < 24 { return m % 60 != 0 ? "\(h)h \(m % 60)m" : "\(h)h" }
        return h % 24 != 0 ? "\(h / 24)d \(h % 24)h" : "\(h / 24)d"
    }

    public static func windowDuration(for label: String) -> TimeInterval? {
        let l = label.lowercased()
        if l.contains("5-hour") || l.contains("5 hour") || l.contains("5h") { return 5 * 3600 }
        if l.contains("weekly") || l.contains("week") || l.contains("7d") { return 7 * 86_400 }
        if l.contains("monthly") || l.contains("month") || l.contains("30d") { return 30 * 86_400 }
        if l.contains("daily") || l.contains("day") || l.contains("24h") { return 86_400 }
        if l.contains("hourly") || l.contains("1-hour") || l.contains("1h") { return 3600 }
        return nil
    }

    public static func evaluate(label: String, remainingPercent: Double, resetAt: Date?, now: Date = Date()) -> UsagePace? {
        guard let resetAt, let duration = windowDuration(for: label), duration > 0 else { return nil }
        let remTime = resetAt.timeIntervalSince(now)
        guard remTime > 0, remTime <= duration + 60 else { return nil }
        let elapsed = max(0, min(duration, duration - remTime)), ratio = elapsed / duration
        let rem = max(0, min(100, remainingPercent)), used = 100 - rem
        guard ratio >= 0.02 || used >= 1 else { return nil }

        let expectedUsed = ratio * 100, delta = used - expectedUsed
        let stage: Stage = delta >= 15 ? .farAhead : (delta >= 5 ? .ahead : (delta <= -15 ? .farBehind : (delta <= -5 ? .behind : .onTrack)))
        var eta: TimeInterval?
        var willLast = true
        if used > 0.1 {
            if rem <= 0.1 {
                willLast = false
                eta = 0
            } else if elapsed > 0 {
                let projected = rem / (used / elapsed)
                if projected < remTime {
                    willLast = false
                    eta = projected
                }
            }
        }
        return UsagePace(stage: stage, deltaPercent: delta, expectedRemainingPercent: max(0, min(100, 100 - expectedUsed)), etaSeconds: eta, willLastToReset: willLast)
    }
}

// MARK: - Deduplicated Usage Alerts (Low Quota / Depletion / Reset)

public struct UsageAlertEvent: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable { case low, depleted, reset }
    public let id: String
    public let kind: Kind
    public let title: String
    public let body: String
}

public final class QuotaAlertTracker: @unchecked Sendable {
    public static let settingKey = "usage_notifications"
    public static let lowThreshold = 20.0, depletedThreshold = 1.0, restoredThreshold = 80.0

    private struct WindowState {
        var lastPct: Double
        var resetBucket: Int64
        var notifiedLow, notifiedDepleted, wasLowOrDepleted: Bool
    }

    private var states: [String: WindowState] = [:]
    private var seeded = false
    private let deliver: @Sendable (UsageAlertEvent) -> Void

    public init(deliver: (@Sendable (UsageAlertEvent) -> Void)? = nil) {
        self.deliver = deliver ?? Self.deliverSystemNotification
    }

    @discardableResult
    public func evaluate(snapshot: OverviewSnapshot, enabled: Bool) -> [UsageAlertEvent] {
        var events: [UsageAlertEvent] = []
        var sawAny = false

        for snap in snapshot.quotas where snap.status == .ok || snap.status == .warning {
            for s in snap.resolvedSeries {
                guard let pct = s.percentRemaining else { continue }
                sawAny = true
                let win = s.label.isEmpty ? "current" : s.label
                let key = "\(snap.provider)/\(snap.metric)/\(win)"
                let bucket = s.resetAt.map { Int64(($0.timeIntervalSince1970 / 300).rounded()) } ?? 0

                guard seeded, var prev = states[key] else {
                    states[key] = WindowState(lastPct: pct, resetBucket: bucket, notifiedLow: pct <= Self.lowThreshold, notifiedDepleted: pct <= Self.depletedThreshold, wasLowOrDepleted: pct <= Self.lowThreshold)
                    continue
                }

                let cycleAdvanced = bucket > 0 && prev.resetBucket > 0 && bucket > prev.resetBucket
                if prev.wasLowOrDepleted && pct >= Self.restoredThreshold && (cycleAdvanced || pct - prev.lastPct >= 30) {
                    if enabled { events.append(UsageAlertEvent(id: "reset:\(key):\(bucket)", kind: .reset, title: "\(snap.label) (\(win)) reset", body: "\(Int(pct.rounded()))% quota is now available.")) }
                    prev.notifiedLow = false
                    prev.notifiedDepleted = false
                    prev.wasLowOrDepleted = false
                } else if cycleAdvanced {
                    prev.notifiedLow = false
                    prev.notifiedDepleted = false
                }

                let suffix: String = s.resetAt.map { resetAt in
                    let sec = resetAt.timeIntervalSinceNow
                    return sec <= 60 ? "Resets shortly." : "Resets in \(UsagePace.formatSpan(sec))."
                } ?? "Open Gauge to check quota details."
                if pct <= Self.depletedThreshold {
                    prev.wasLowOrDepleted = true
                    if !prev.notifiedDepleted {
                        prev.notifiedDepleted = true
                        prev.notifiedLow = true
                        if enabled { events.append(UsageAlertEvent(id: "depleted:\(key):\(bucket)", kind: .depleted, title: "\(snap.label) (\(win)) depleted", body: suffix)) }
                    }
                } else if pct <= Self.lowThreshold {
                    prev.wasLowOrDepleted = true
                    if !prev.notifiedLow {
                        prev.notifiedLow = true
                        if enabled { events.append(UsageAlertEvent(id: "low:\(key):\(bucket)", kind: .low, title: "\(snap.label) (\(win)) at \(Int(pct.rounded()))%", body: suffix)) }
                    }
                }
                prev.lastPct = pct
                prev.resetBucket = bucket
                states[key] = prev
            }
        }
        if !seeded && sawAny { seeded = true }
        for e in events { deliver(e) }
        return events
    }

    public static func requestPermissionIfNeeded() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private static func deliverSystemNotification(_ event: UsageAlertEvent) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let post: @Sendable () -> Void = {
                let c = UNMutableNotificationContent()
                c.title = event.title
                c.body = event.body
                c.sound = .default
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: event.id, content: c, trigger: nil))
            }
            if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
                post()
            } else if settings.authorizationStatus == .notDetermined {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted { post() }
                }
            }
        }
    }
}

import AppKit
import Foundation
@testable import GaugeCore
@testable import GaugeUI
import Testing

@Suite("UsagePace, MenuBarSummary & Alerts")
struct UsagePaceTests {

    @Test("UsagePace computes ahead/on-track/behind projections, ETA, and ignores invalid or untouched windows")
    func usagePaceCalculation() throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        // 5-hour window halfway through (2.5h left -> 50% elapsed, expected remaining = 50%)
        let half5h = now.addingTimeInterval(2.5 * 3600)
        let ahead = try #require(UsagePace.evaluate(label: "5-hour", remainingPercent: 25, resetAt: half5h, now: now))
        #expect(ahead.stage == .farAhead)
        #expect(abs(ahead.deltaPercent - 25) < 0.5)
        #expect(abs(ahead.expectedRemainingPercent - 50) < 0.5)
        #expect(!ahead.willLastToReset)
        #expect(ahead.summaryText.contains("Ahead (+25%)"))
        #expect(ahead.summaryText.contains("Runs out in"))
        #expect(ahead.compactLabel?.hasPrefix("↑ +25% · ~") == true)

        let onTrack = try #require(UsagePace.evaluate(label: "Argon · 5-hour", remainingPercent: 52, resetAt: half5h, now: now))
        #expect(onTrack.stage == .onTrack)
        #expect(onTrack.willLastToReset)
        #expect(onTrack.summaryText == "Pace: On track · Lasts to reset")
        #expect(onTrack.compactLabel == nil)

        // Weekly window 50% elapsed (3.5d left), only 8% used (92% remaining -> -42% behind)
        let halfWeek = now.addingTimeInterval(3.5 * 24 * 3600)
        let behind = try #require(UsagePace.evaluate(label: "Weekly", remainingPercent: 92, resetAt: halfWeek, now: now))
        #expect(behind.stage == .farBehind)
        #expect(behind.willLastToReset)
        #expect(behind.summaryText == "Pace: Behind (-42%) · Lasts to reset")
        #expect(behind.compactLabel == "-42%")

        // Untouched window at very start (<2% elapsed, 0% used) or unknown label returns nil
        #expect(UsagePace.evaluate(label: "5-hour", remainingPercent: 100, resetAt: now.addingTimeInterval(4.98 * 3600), now: now) == nil)
        #expect(UsagePace.evaluate(label: "Credits", remainingPercent: 50, resetAt: half5h, now: now) == nil)
        #expect(UsagePace.evaluate(label: "5-hour", remainingPercent: 50, resetAt: nil, now: now) == nil)
    }

    @Test("MenuBarSummary picks lowest visible 5-hour and weekly percentages while skipping hidden groups/items")
    func menuBarSummaryVisibility() throws {
        let hiddenSnap = QuotaSnapshot(provider: "antigravity", metric: "gemini_models@2", label: "Gemini", remaining: 5, total: 100, unit: "%", series: [
            QuotaSeries(label: "5-hour", remaining: 5, total: 100, unit: "%"),
        ])
        let visibleSnap = QuotaSnapshot(provider: "antigravity", metric: "claude_models", label: "Claude", remaining: 62, total: 100, unit: "%", series: [
            QuotaSeries(label: "5-hour", remaining: 62, total: 100, unit: "%"),
            QuotaSeries(label: "weekly", remaining: 84, total: 100, unit: "%"),
        ])
        let ov = OverviewSnapshot(
            quotas: [hiddenSnap, visibleSnap],
            layout: [
                LayoutGroup(id: "google-2", title: "Google AI", providers: ["antigravity"], hidden: true, items: [
                    LayoutItem(id: "antigravity/gemini_models@2", label: "Gemini", provider: "antigravity", metric: "gemini_models@2", hidden: false),
                ]),
                LayoutGroup(id: "google", title: "Google AI", providers: ["antigravity"], hidden: false, items: [
                    LayoutItem(id: "antigravity/claude_models", label: "Claude", provider: "antigravity", metric: "claude_models", hidden: false),
                ]),
            ]
        )
        let summary = try #require(MenuBarSummary.from(overview: ov))
        #expect(summary.primaryPercent == 62)
        #expect(summary.secondaryPercent == 84)
        #expect(summary.label == "Claude")
    }

    @Test("exhaustedParentWindow blocks shorter sibling windows only when same-scope longer window is at 0%")
    func exhaustedParentWindowScoping() {
        let s5h = QuotaSeries(label: "5-hour", remaining: 100, total: 100, unit: "%")
        let sWeeklyZero = QuotaSeries(label: "weekly", remaining: 0, total: 100, unit: "%")
        let sWeeklyLow = QuotaSeries(label: "weekly", remaining: 10, total: 100, unit: "%")
        let sArgon5h = QuotaSeries(label: "Argon · 5-hour", remaining: 100, total: 100, unit: "%")
        let sArgonWeeklyZero = QuotaSeries(label: "Argon · weekly", remaining: 0, total: 100, unit: "%")

        // Claude exhausted weekly blocks 5-hour, not weekly itself
        let claude = QuotaSnapshot(provider: "antigravity", metric: "claude_models", label: "Claude", series: [s5h, sWeeklyZero])
        #expect(claude.exhaustedParentWindow(for: s5h) == "weekly")
        #expect(claude.exhaustedParentWindow(for: sWeeklyZero) == nil)

        // Non-zero weekly (10%) does NOT block 5-hour
        let claudeLow = QuotaSnapshot(provider: "antigravity", metric: "claude_models", label: "Claude", series: [s5h, sWeeklyLow])
        #expect(claudeLow.exhaustedParentWindow(for: s5h) == nil)

        // Scope isolation: Argon · weekly at 0% blocks Argon · 5-hour, not main Gemini 5-hour
        let geminiWithArgon = QuotaSnapshot(provider: "antigravity", metric: "gemini_models", label: "Gemini", series: [s5h, sWeeklyLow, sArgon5h, sArgonWeeklyZero])
        #expect(geminiWithArgon.exhaustedParentWindow(for: s5h) == nil)
        #expect(geminiWithArgon.exhaustedParentWindow(for: sArgon5h) == "weekly")

        // MenuBarSummary still reads raw 5-hour (Gemini 99% unaffected by Claude weekly 0%)
        let geminiOk = QuotaSnapshot(provider: "antigravity", metric: "gemini_models", label: "Gemini", remaining: 99, total: 100, unit: "%", series: [
            QuotaSeries(label: "5-hour", remaining: 99, total: 100, unit: "%"),
            QuotaSeries(label: "weekly", remaining: 55, total: 100, unit: "%"),
        ])
        let ov = OverviewSnapshot(
            quotas: [geminiOk, claude],
            layout: [LayoutGroup(id: "google", title: "Google AI", providers: ["antigravity"], items: [
                LayoutItem(id: "antigravity/gemini_models", label: "Gemini", provider: "antigravity", metric: "gemini_models"),
                LayoutItem(id: "antigravity/claude_models", label: "Claude", provider: "antigravity", metric: "claude_models"),
            ])]
        )
        let bar = MenuBarSummary.from(overview: ov)
        #expect(bar?.primaryPercent == 99)
        #expect(bar?.secondaryPercent == 0)

        // Reset clock tooltip formats same-day clock, short weekday (<6.5d), and month-day (>=6.5d)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let baseNow = cal.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 15, minute: 0))!
        let sameDay = cal.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 20, minute: 29))!
        let fourDays = cal.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 10, minute: 17))!
        let tenDays = cal.date(from: DateComponents(year: 2027, month: 1, day: 7, hour: 9, minute: 5))!
        #expect(GaugeFormat.resetClock(sameDay, now: baseNow, calendar: cal) == "Resets today at 20:29")
        #expect(GaugeFormat.resetClock(fourDays, now: baseNow, calendar: cal) == "Resets Fri 10:17")
        #expect(GaugeFormat.resetClock(tenDays, now: baseNow, calendar: cal) == "Resets Jan 7, 09:05")
    }

    @Test("QuotaAlertTracker seeds silently, fires once on low/depleted transitions, and alerts on reset recovery")
    func quotaAlertTrackerTransitions() {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [UsageAlertEvent] = []
            func append(_ e: UsageAlertEvent) { lock.withLock { items.append(e) } }
            func all() -> [UsageAlertEvent] { lock.withLock { items } }
        }
        let delivered = Box()
        let tracker = QuotaAlertTracker { delivered.append($0) }
        let t1 = Date(timeIntervalSince1970: 1_765_010_000)
        let t2 = t1.addingTimeInterval(5 * 3600)

        func makeOverview(rem: Double, resetAt: Date) -> OverviewSnapshot {
            OverviewSnapshot(quotas: [
                QuotaSnapshot(provider: "antigravity", metric: "gemini_models", label: "Gemini", remaining: rem, total: 100, unit: "%", series: [
                    QuotaSeries(label: "5-hour", remaining: rem, total: 100, unit: "%", resetAt: resetAt),
                ]),
            ])
        }

        // Initial seed: even if already low, must not spam on launch
        #expect(tracker.evaluate(snapshot: makeOverview(rem: 60, resetAt: t1), enabled: true).isEmpty)
        // Drop to 18% -> fires .low once
        let low1 = tracker.evaluate(snapshot: makeOverview(rem: 18, resetAt: t1), enabled: true)
        #expect(low1.map(\.kind) == [.low])
        // Still low in same cycle -> deduplicated
        #expect(tracker.evaluate(snapshot: makeOverview(rem: 12, resetAt: t1), enabled: true).isEmpty)
        // Drop to 0% -> fires .depleted once
        let dep1 = tracker.evaluate(snapshot: makeOverview(rem: 0, resetAt: t1), enabled: true)
        #expect(dep1.map(\.kind) == [.depleted])
        #expect(tracker.evaluate(snapshot: makeOverview(rem: 0, resetAt: t1), enabled: true).isEmpty)
        // Cycle rolls over to t2 with 100% -> fires .reset once and re-arms
        let reset1 = tracker.evaluate(snapshot: makeOverview(rem: 100, resetAt: t2), enabled: true)
        #expect(reset1.map(\.kind) == [.reset])
        #expect(delivered.all().map(\.kind) == [.low, .depleted, .reset])
    }

    @Test("Dual-track menu bar template icon renders centered 44x44 retina bitmap without clipping")
    func dualTrackBarsIconBounds() throws {
        let img = GaugeArtwork.trayBarsTemplateImage(primary: 68, secondary: 84)
        #expect(img.isTemplate)
        #expect(img.size == NSSize(width: 22, height: 22))
        let rep = try #require(img.representations.first as? NSBitmapImageRep)
        #expect(rep.pixelsWide == 44 && rep.pixelsHigh == 44)
        var minX = 44, maxX = -1, minY = 44, maxY = -1, nz = 0
        for y in 0..<44 {
            for x in 0..<44 where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 {
                nz += 1
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        #expect(nz > 250)
        #expect(minX >= 3 && maxX <= 40)
        #expect(minY >= 8 && maxY <= 36)
    }

    @Test("Dial arc-over-icon menu bar template image renders unclipped 44x44 retina bitmap with monotonic fill")
    func dialArcIconBounds() throws {
        func metrics(_ choice: AppIconChoice, _ pct: Double) throws -> (solid: Int, minX: Int, maxX: Int, minY: Int, maxY: Int) {
            let img = GaugeArtwork.trayArcIconTemplateImage(choice: choice, percent: pct)
            #expect(img.isTemplate)
            #expect(img.size == NSSize(width: 22, height: 22))
            let rep = try #require(img.representations.first as? NSBitmapImageRep)
            #expect(rep.pixelsWide == 44 && rep.pixelsHigh == 44)
            var minX = 44, maxX = -1, minY = 44, maxY = -1, solid = 0
            for y in 0..<44 {
                for x in 0..<44 {
                    let a = rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
                    if a > 0.05 {
                        minX = min(minX, x); maxX = max(maxX, x)
                        minY = min(minY, y); maxY = max(maxY, y)
                    }
                    if a > 0.75 { solid += 1 }
                }
            }
            return (solid, minX, maxX, minY, maxY)
        }
        for choice in [AppIconChoice.gauge, .classic] {
            let m0 = try metrics(choice, 0), m25 = try metrics(choice, 25), m68 = try metrics(choice, 68), m100 = try metrics(choice, 100)
            for m in [m0, m25, m68, m100] {
                #expect(m.minX >= 1 && m.maxX <= 42)
                #expect(m.minY >= 1 && m.maxY <= 42)
            }
            #expect(m100.solid > m68.solid)
            #expect(m68.solid > m25.solid)
            #expect(m25.solid > m0.solid)
        }
    }
}

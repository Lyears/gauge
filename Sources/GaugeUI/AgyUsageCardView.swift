import Darwin
import Foundation
import GaugeCore
import SwiftUI

@MainActor
enum AgyUsageFormat {
    private static let costFormatter: NumberFormatter = {
        let nf = NumberFormatter()
        nf.locale = Locale(identifier: "en_US")
        nf.numberStyle = .decimal
        nf.minimumFractionDigits = 2
        nf.maximumFractionDigits = 2
        return nf
    }()

    private static let callsFormatter: NumberFormatter = {
        let nf = NumberFormatter()
        nf.locale = Locale(identifier: "en_US")
        nf.numberStyle = .decimal
        return nf
    }()

    static func cost(_ usd: Double) -> String {
        guard usd.isFinite, usd > 0 else { return "$0.00" }
        if usd < 0.01 { return "<$0.01" }
        let num = costFormatter.string(from: NSNumber(value: usd)) ?? String(format: "%.2f", usd)
        return "$\(num)"
    }

    static func tokens(_ count: Int64) -> String {
        guard count > 0 else { return "0" }
        if count >= 1_000_000_000 {
            let v = Double(count) / 1_000_000_000.0
            if v >= 100 { return String(format: "%.0fB", v) }
            if v >= 10 { return String(format: "%.1fB", v) }
            return String(format: "%.2fB", v)
        }
        if count >= 1_000_000 {
            let v = Double(count) / 1_000_000.0
            return String(format: "%.1fM", v)
        }
        if count >= 1_000 {
            let v = Double(count) / 1_000.0
            return v >= 100 ? String(format: "%.0fK", v) : String(format: "%.1fK", v)
        }
        return "\(count)"
    }

    static func calls(_ count: Int64) -> String {
        if count == 1 { return "1 call" }
        if count >= 10_000 { return "\(tokens(count)) calls" }
        let num = callsFormatter.string(from: NSNumber(value: count)) ?? "\(count)"
        return "\(num) calls"
    }

    static func terminalSummary(_ terminals: [AgyTerminalBreakdown]) -> String {
        guard !terminals.isEmpty else { return "No terminals" }
        if terminals.count == 1 {
            return "1 terminal · \(terminals[0].name)"
        }
        let names = terminals.prefix(2).map(\.name).joined(separator: ", ")
        let extra = terminals.count > 2 ? " +\(terminals.count - 2)" : ""
        return "\(terminals.count) terminals · \(names)\(extra)"
    }

    nonisolated static let localHardwareModel: String = {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 else { return "" }
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }()

    private static let macMiniModelIDs: Set<String> = ["mac14,3", "mac14,12", "mac16,10", "mac16,11"]
    private static let macStudioModelIDs: Set<String> = ["mac13,1", "mac13,2", "mac14,13", "mac14,14", "mac15,14", "mac16,9"]
    private static let macProModelIDs: Set<String> = ["mac14,8"]
    private static let iMacModelIDs: Set<String> = ["mac15,4", "mac15,5", "mac16,2", "mac16,3"]

    static func sourceIcon(
        _ kind: AgySourceKind,
        deviceName: String = "",
        hardwareModel: String? = nil
    ) -> String {
        switch kind {
        case .ssh: return "terminal"
        case .cloud: return "icloud"
        case .local:
            let name = deviceName.lowercased()
            if name.contains("macbook") { return "laptopcomputer" }
            if name.contains("macmini") || name.contains("mac mini") { return "macmini" }
            if name.contains("macstudio") || name.contains("mac studio") { return "macstudio" }
            if name.contains("macpro") || name.contains("mac pro") { return "macpro.gen3" }
            if name.contains("imac") { return "desktopcomputer" }

            let model = (hardwareModel ?? localHardwareModel).lowercased()
            if model.contains("macmini") || macMiniModelIDs.contains(model) { return "macmini" }
            if model.contains("macstudio") || macStudioModelIDs.contains(model) { return "macstudio" }
            if model.contains("macpro") || macProModelIDs.contains(model) { return "macpro.gen3" }
            if model.contains("imac") || iMacModelIDs.contains(model) { return "desktopcomputer" }
            return "laptopcomputer"
        }
    }

    static func modelTint(_ modelKey: String, palette p: GaugePalette) -> Color {
        let lower = modelKey.lowercased()
        if lower.contains("claude") { return p.claude }
        if lower.contains("gpt") || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") {
            return p.accent2
        }
        return p.gemini
    }
}

struct AgyUsageCardView: View {
    let usage: AgyUsageSnapshot
    let hourStart: Date

    @ViewState private var selectedRange: AgyUsageRange = .today
    @ViewState private var hoveredRange: AgyUsageRange?
    @ViewState private var selectedBucketKey: String?
    @ViewState private var hoveredBucketKey: String?
    @ViewState private var expanded = false
    @ViewState private var footerHovered = false

    @Environment(\.gaugePalette) private var p
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let baseSummary = usage.summary(for: selectedRange, now: hourStart, selectedBucketKey: nil)
        let effectiveSelectedKey = selectedBucketKey.flatMap { key in
            baseSummary.dailySeries.contains(where: { $0.id == key }) ? key : nil
        }
        let effectiveHoveredKey = hoveredBucketKey.flatMap { key in
            baseSummary.dailySeries.contains(where: { $0.id == key }) ? key : nil
        }
        let inspectKey = effectiveHoveredKey ?? effectiveSelectedKey
        let summary = inspectKey == nil
            ? baseSummary
            : usage.summary(for: selectedRange, now: hourStart, selectedBucketKey: inspectKey)
        BentoCard(padded: false) {
            VStack(alignment: .leading, spacing: 8) {
                headerRow
                heroMetricsRow(summary: summary)
                AgyInteractiveBarChart(
                    points: baseSummary.dailySeries,
                    range: selectedRange,
                    selectedKey: effectiveSelectedKey,
                    hoveredKey: $hoveredBucketKey,
                    onToggleSelect: { key in
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                            selectedBucketKey = (effectiveSelectedKey == key) ? nil : key
                        }
                    },
                    onClearSelection: {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                            selectedBucketKey = nil
                            hoveredBucketKey = nil
                        }
                    }
                )
            }
            .padding(.init(top: 11, leading: 12, bottom: 9, trailing: 12))

            p.divider(inset: 0)
            footerToggleBar(summary: summary, baseSummary: baseSummary)

            if expanded {
                p.divider(inset: 0)
                expandedBreakdown(summary: summary, baseSummary: baseSummary, isInspecting: inspectKey != nil)
            }
        }
    }

    // MARK: - Top Row

    private var headerRow: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Text("Antigravity Usage")
                    .font(GaugeFont.sans(13, weight: .semibold))
                    .tracking(-0.15)
                    .foregroundColor(p.text)
                    .lineLimit(1)
                Text("Est. API")
                    .font(GaugeFont.sans(9.5, weight: .medium))
                    .foregroundColor(p.faint)
                    .padding(.horizontal, 5)
                    .frame(height: 16)
                    .bentoSurface(p.surfaceSub, border: p.line, radius: 5)
                    .fixedSize()
            }
            Spacer(minLength: 4)
            rangeSwitcher
        }
    }

    private var rangeSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(AgyUsageRange.allCases, id: \.self) { range in
                let selected = selectedRange == range
                let hovered = hoveredRange == range
                Button {
                    guard selectedRange != range else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                        selectedRange = range
                        selectedBucketKey = nil
                        hoveredBucketKey = nil
                    }
                } label: {
                    Text(range.label)
                        .font(GaugeFont.sans(10.5, weight: selected ? .semibold : .medium))
                        .foregroundColor(selected || hovered ? p.text : p.faint)
                        .padding(.horizontal, 7.5)
                        .frame(minWidth: 30, minHeight: 22, maxHeight: 22)
                        .background(selected ? p.surface : (hovered ? p.surface.opacity(0.45) : Color.black.opacity(0.001)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5.5)
                                .strokeBorder(selected ? p.line : .clear, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 5.5))
                }
                .buttonStyle(InstantSegmentButtonStyle())
                .onHover { isOver in
                    hoveredRange = isOver ? range : (hoveredRange == range ? nil : hoveredRange)
                }
            }
        }
        .padding(2)
        .bentoSurface(p.surfaceSub, border: p.line, radius: 7.5)
    }

    // MARK: - Hero Metrics Row

    private func heroMetricsRow(summary: AgyUsageSummary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 3.5) {
                Text(AgyUsageFormat.cost(summary.estimatedCostUSD))
                    .font(GaugeFont.sans(20, weight: .semibold).monospacedDigit())
                    .tracking(-0.5)
                    .foregroundColor(p.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text("est.")
                    .font(GaugeFont.sans(10.5, weight: .medium))
                    .foregroundColor(p.faint)
            }
            Spacer(minLength: 6)
            HStack(spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 2.5) {
                    Text(AgyUsageFormat.tokens(summary.totalTokens))
                        .font(GaugeFont.sans(13, weight: .semibold).monospacedDigit())
                        .tracking(-0.2)
                        .foregroundColor(p.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text("tok")
                        .font(GaugeFont.sans(10, weight: .medium))
                        .foregroundColor(p.faint)
                }
                if let rate = summary.cacheHitRate {
                    let pct = Int((rate * 100).rounded())
                    let high = rate >= 0.50
                    Text("\(pct)% cached")
                        .font(GaugeFont.sans(10, weight: .semibold).monospacedDigit())
                        .foregroundColor(high ? p.ok : p.muted)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(high ? p.ok.opacity(0.12) : p.surface2)
                        .clipShape(Capsule())
                        .fixedSize()
                }
            }
        }
    }

    // MARK: - Footer Collapse / Expand Bar

    private func footerToggleBar(summary: AgyUsageSummary, baseSummary: AgyUsageSummary) -> some View {
        let termText = AgyUsageFormat.terminalSummary(baseSummary.terminals)
        let callText = summary.calls > 0 ? " · \(AgyUsageFormat.calls(summary.calls))" : (summary.activeBucketLabel != nil ? " · 0 calls" : "")
        return Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                expanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text(termText + callText)
                    .font(GaugeFont.sans(11, weight: .medium).monospacedDigit())
                    .foregroundColor(p.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(footerHovered ? p.text : p.faint)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(footerHovered ? p.surfaceSub : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { footerHovered = $0 }
        .accessibilityLabel(expanded ? "Collapse usage breakdown" : "Expand usage breakdown")
    }

    // MARK: - Expanded Breakdown (Terminals & Models)

    private func expandedBreakdown(summary: AgyUsageSummary, baseSummary: AgyUsageSummary, isInspecting: Bool) -> some View {
        let liveTerminalsByID = Dictionary(uniqueKeysWithValues: summary.terminals.map { ($0.id, $0) })
        let displayTerminals: [AgyTerminalBreakdown] = baseSummary.terminals.map { base in
            if let live = liveTerminalsByID[base.id] { return live }
            return AgyTerminalBreakdown(
                deviceId: base.deviceId,
                name: base.name,
                sourceKind: base.sourceKind,
                tokens: 0,
                costUSD: 0,
                calls: 0,
                updatedAt: base.updatedAt,
                online: base.online,
                error: base.error
            )
        }

        let liveModelsByKey = Dictionary(uniqueKeysWithValues: summary.models.map { ($0.model, $0) })
        let baseTopModels = Array(baseSummary.models.prefix(5))
        let displayModels: [AgyModelBreakdown] = isInspecting
            ? baseTopModels.map { base in
                if let live = liveModelsByKey[base.model] { return live }
                return AgyModelBreakdown(
                    model: base.model,
                    displayName: base.displayName,
                    tokens: 0,
                    calls: 0,
                    costUSD: 0
                )
            }
            : baseTopModels
        let maxModelTokens = max(1, displayModels.map(\.tokens).max() ?? 1)

        return VStack(alignment: .leading, spacing: 10) {
            if !displayTerminals.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("TERMINALS")
                        .font(GaugeFont.sans(9.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundColor(p.faint)
                    ForEach(displayTerminals) { term in
                        terminalRow(term, dimmed: isInspecting && term.tokens == 0)
                    }
                }
            }

            if !displayModels.isEmpty {
                if !displayTerminals.isEmpty {
                    p.divider(inset: 0, opacity: 0.8)
                }
                VStack(alignment: .leading, spacing: 6.5) {
                    Text("MODELS")
                        .font(GaugeFont.sans(9.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundColor(p.faint)
                    ForEach(displayModels) { model in
                        modelRow(model, maxTokens: maxModelTokens, dimmed: isInspecting && model.tokens == 0)
                    }
                }
            } else if displayTerminals.isEmpty || summary.totalTokens == 0 {
                if !displayTerminals.isEmpty {
                    p.divider(inset: 0, opacity: 0.8)
                }
                Text("No token activity in this window.")
                    .font(GaugeFont.sans(11))
                    .foregroundColor(p.faint)
            }
        }
        .padding(.init(top: 10, leading: 12, bottom: 11, trailing: 12))
    }

    private func terminalRow(_ term: AgyTerminalBreakdown, dimmed: Bool = false) -> some View {
        HStack(spacing: 7) {
            Image(systemName: AgyUsageFormat.sourceIcon(term.sourceKind, deviceName: term.name))
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(term.online ? (dimmed ? p.faint : p.muted) : p.warn)
                .frame(width: 14, alignment: .center)
            HStack(spacing: 5) {
                Text(term.name)
                    .font(GaugeFont.sans(11.5, weight: .medium))
                    .foregroundColor(dimmed ? p.faint : (term.online ? p.text : p.muted))
                    .lineLimit(1)
                if !term.online {
                    HStack(spacing: 2.5) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text(term.error == nil ? "Offline" : "Error")
                            .font(GaugeFont.sans(9.5, weight: .semibold))
                    }
                    .foregroundColor(p.warn)
                    .padding(.horizontal, 5)
                    .frame(height: 15)
                    .background(p.warn.opacity(0.13))
                    .clipShape(Capsule())
                    .fixedSize()
                }
            }
            Spacer(minLength: 6)
            metricsPair(tokens: term.tokens, costUSD: term.costUSD, tokenSize: 11, costSize: 11.5, dimmed: dimmed)
        }
        .help(term.error ?? (term.online ? term.name : "\(term.name) · offline"))
    }

    private func modelRow(_ model: AgyModelBreakdown, maxTokens: Int64, dimmed: Bool = false) -> some View {
        let ratio = model.tokens > 0 ? max(0.03, min(1.0, Double(model.tokens) / Double(maxTokens))) : 0
        let tint = AgyUsageFormat.modelTint(model.model, palette: p)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(model.displayName)
                    .font(GaugeFont.sans(11.5, weight: .medium))
                    .foregroundColor(dimmed ? p.faint : p.text)
                    .lineLimit(1)
                Spacer(minLength: 6)
                metricsPair(tokens: model.tokens, costUSD: model.costUSD, tokenSize: 10.5, costSize: 11, dimmed: dimmed)
            }
            Canvas { ctx, size in
                let trackRect = CGRect(x: 0, y: 0, width: size.width, height: size.height)
                ctx.fill(Path(roundedRect: trackRect, cornerRadius: 1.5), with: .color(p.track))
                if ratio > 0 {
                    let fillW = max(3, CGFloat(ratio) * size.width)
                    let fillRect = CGRect(x: 0, y: 0, width: min(size.width, fillW), height: size.height)
                    ctx.fill(Path(roundedRect: fillRect, cornerRadius: 1.5), with: .color(tint))
                }
            }
            .frame(height: 3)
        }
    }

    private func metricsPair(tokens: Int64, costUSD: Double, tokenSize: CGFloat, costSize: CGFloat, dimmed: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(AgyUsageFormat.tokens(tokens))
                .font(GaugeFont.sans(tokenSize, weight: .medium).monospacedDigit())
                .foregroundColor(dimmed ? p.faint : p.muted)
            Text(AgyUsageFormat.cost(costUSD))
                .font(GaugeFont.sans(costSize, weight: .semibold).monospacedDigit())
                .foregroundColor(dimmed ? p.faint : p.text)
                .frame(minWidth: 50, alignment: .trailing)
        }
        .fixedSize()
    }
}

private struct AgyInteractiveBarChart: View {
    let points: [AgyDailyPoint]
    let range: AgyUsageRange
    let selectedKey: String?
    @Binding var hoveredKey: String?
    let onToggleSelect: (String) -> Void
    let onClearSelection: () -> Void

    @Environment(\.gaugePalette) private var p

    private let barAreaHeight: CGFloat = 30
    private let axisRowHeight: CGFloat = 14

    var body: some View {
        let series = resolvedSeries
        let maxTokens = max(1, series.map(\.tokens).max() ?? 0)
        let activePoint = series.first(where: { $0.id == hoveredKey })
            ?? series.first(where: { $0.id == selectedKey })
        let barGap: CGFloat = range == .today ? 2 : (range == .week ? 4 : 1.5)
        let barRadius: CGFloat = range == .today ? 2 : (range == .week ? 3.5 : 1.5)
        let colRadius: CGFloat = range == .week ? 4 : 2.5

        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .bottom, spacing: barGap) {
                ForEach(series) { point in
                    barColumn(
                        point: point,
                        maxTokens: maxTokens,
                        barRadius: barRadius,
                        colRadius: colRadius
                    )
                }
            }
            .frame(height: barAreaHeight)

            footerAxisOrReadout(series: series, activePoint: activePoint)
                .frame(height: axisRowHeight)
        }
    }

    private var resolvedSeries: [AgyDailyPoint] {
        if !points.isEmpty { return points }
        if range == .today {
            return (0..<24).map { h in
                let key = String(format: "%02d", h)
                let end = String(format: "%02d", h + 1)
                return AgyDailyPoint(date: key, label: key, detailLabel: "\(key):00–\(end):00")
            }
        }
        return (0..<range.chartDays).map { AgyDailyPoint(date: "\($0)") }
    }

    private func barColumn(
        point: AgyDailyPoint,
        maxTokens: Int64,
        barRadius: CGFloat,
        colRadius: CGFloat
    ) -> some View {
        let hasSelection = selectedKey != nil
        let isSelected = selectedKey == point.id
        let isHovered = hoveredKey == point.id
        let hasData = point.tokens > 0

        let barHeight: CGFloat = {
            guard hasData else { return isSelected ? 3 : 2 }
            let ratio = Double(point.tokens) / Double(maxTokens)
            return max(4, CGFloat(ratio) * (barAreaHeight - 1))
        }()

        let barColor: Color = {
            if hasSelection {
                if isSelected {
                    return hasData ? p.gemini : p.accent
                }
                if isHovered {
                    return hasData ? p.gemini.opacity(0.60) : p.track
                }
                return hasData ? p.gemini.opacity(0.20) : p.track.opacity(0.55)
            }
            if isHovered {
                return hasData ? p.gemini.opacity(0.82) : p.lineStrong
            }
            if hasData {
                return point.isToday ? p.gemini : p.gemini.opacity(0.42)
            }
            return p.track
        }()

        let columnWash: Color = isHovered
            ? p.surfaceSub
            : (isSelected && !hasData ? p.accent.opacity(p.isDark ? 0.14 : 0.10) : Color.black.opacity(0.001))

        let accessibilitySummary = hasData
            ? "\(point.detailLabel): \(AgyUsageFormat.cost(point.costUSD)), \(AgyUsageFormat.tokens(point.tokens)) tokens"
            : "\(point.detailLabel): no activity"

        return Button {
            onToggleSelect(point.id)
        } label: {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: colRadius)
                    .fill(columnWash)
                RoundedRectangle(cornerRadius: hasData ? barRadius : 1)
                    .fill(barColor)
                    .frame(height: barHeight)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .buttonStyle(InstantSegmentButtonStyle())
        .onHover { isOver in
            hoveredKey = isOver ? point.id : (hoveredKey == point.id ? nil : hoveredKey)
        }
        .accessibilityLabel(accessibilitySummary)
    }

    @ViewBuilder
    private func footerAxisOrReadout(series: [AgyDailyPoint], activePoint: AgyDailyPoint?) -> some View {
        if let point = activePoint {
            HStack(spacing: 5) {
                Text(point.detailLabel)
                    .font(GaugeFont.sans(9.5, weight: .semibold).monospacedDigit())
                    .foregroundColor(p.text)
                    .lineLimit(1)
                if selectedKey != nil && (hoveredKey == nil || hoveredKey == selectedKey) {
                    Button(action: onClearSelection) {
                        HStack(spacing: 2) {
                            Image(systemName: "xmark")
                                .font(.system(size: 7, weight: .bold))
                            Text("Reset")
                                .font(GaugeFont.sans(9, weight: .semibold))
                        }
                        .foregroundColor(p.muted)
                        .padding(.horizontal, 5)
                        .frame(height: 14)
                        .bentoSurface(p.surface2, border: p.line, radius: 4)
                    }
                    .buttonStyle(InstantSegmentButtonStyle())
                    .fixedSize()
                    .accessibilityLabel("Clear selected time bucket")
                }
                Spacer(minLength: 4)
                if point.tokens > 0 {
                    Text("\(AgyUsageFormat.cost(point.costUSD)) · \(AgyUsageFormat.tokens(point.tokens)) tok")
                        .font(GaugeFont.sans(9.5, weight: .medium).monospacedDigit())
                        .foregroundColor(p.muted)
                        .lineLimit(1)
                        .fixedSize()
                } else {
                    Text("No activity")
                        .font(GaugeFont.sans(9.5, weight: .medium))
                        .foregroundColor(p.faint)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        } else if range == .today {
            HStack(spacing: 0) {
                Text("00")
                Spacer(minLength: 0)
                Text("06")
                Spacer(minLength: 0)
                Text("12")
                Spacer(minLength: 0)
                Text("18")
                Spacer(minLength: 0)
                Text("24")
            }
            .font(GaugeFont.sans(9.5, weight: .regular).monospacedDigit())
            .foregroundColor(p.faint)
        } else {
            let firstLabel = series.first?.label ?? ""
            let midLabel = series.count > 2 ? series[series.count / 2].label : ""
            let lastLabel = series.last?.label ?? "Today"
            ZStack {
                HStack(spacing: 0) {
                    Text(firstLabel)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(lastLabel)
                        .lineLimit(1)
                }
                if !midLabel.isEmpty {
                    Text(midLabel)
                        .lineLimit(1)
                }
            }
            .font(GaugeFont.sans(9.5, weight: .regular).monospacedDigit())
            .foregroundColor(p.faint)
        }
    }
}

private struct InstantSegmentButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration)
    }

    private struct BodyView: View {
        let configuration: Configuration
        @ViewState private var triggered = false

        var body: some View {
            configuration.label
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard !triggered else { return }
                            triggered = true
                            configuration.trigger()
                        }
                        .onEnded { _ in
                            triggered = false
                        }
                )
        }
    }
}

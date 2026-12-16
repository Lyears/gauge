import Foundation
import GaugeCore
import SwiftUI

enum PillStyleKind { case neutral, ok, warn, err, ink, accent }
enum BentoBtnKind { case standard, primary, danger, dangerFill }

extension View {
    func bentoSurface(_ bg: Color, border: Color = .clear, radius: CGFloat = 13, lineWidth: CGFloat = 1) -> some View {
        background(bg).overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(border, lineWidth: lineWidth)).clipShape(RoundedRectangle(cornerRadius: radius))
    }
    func bentoInput(_ p: GaugePalette, height: CGFloat = 32, radius: CGFloat = 9, padX: CGFloat = 10) -> some View {
        textFieldStyle(.plain).padding(.horizontal, padX).frame(height: height).bentoSurface(p.surfaceSub, border: p.lineStrong, radius: radius)
    }
    func bentoRowPad() -> some View { padding(.horizontal, 13).padding(.vertical, 10) }
}

@MainActor
extension GaugePalette {
    func divider(inset: CGFloat = 13, opacity: Double = 1) -> some View { Rectangle().fill(line.opacity(opacity)).frame(height: 1).padding(.horizontal, inset) }
    func sectionHeader(_ title: String) -> some View { Text(title).font(GaugeFont.sans(10, weight: .semibold)).tracking(0.8).foregroundColor(faint).padding(.horizontal, 2) }
    func sourceBadge(_ groupID: String, large: Bool = false) -> some View {
        VendorGlyph(kind: vendorGlyphKind(for: GaugeFormat.baseGroupID(groupID)), size: large ? 17 : 14, color: text)
            .frame(width: large ? 34 : 26, height: large ? 34 : 26).bentoSurface(surfaceSub, border: line, radius: large ? 10 : 8)
    }
    func tag(_ text: String) -> some View {
        Text(text.uppercased()).font(GaugeFont.mono(9.5, weight: .semibold)).tracking(0.3).foregroundColor(muted)
            .padding(.horizontal, 5.5).frame(height: 17).bentoSurface(surfaceSub, border: line, radius: 5).fixedSize()
    }
    func pill(_ text: String, _ style: PillStyleKind = .neutral) -> some View {
        let (fg, bg) = ([.ok: (ok, ok.opacity(0.12)), .warn: (warn, warn.opacity(0.13)), .err: (danger, danger.opacity(0.11)), .ink: (self.text, surface2), .accent: (accent, accent.opacity(0.12))][style] ?? (faint, surface2))
        return Text(text).font(GaugeFont.sans(10, weight: .semibold)).foregroundColor(fg).padding(.horizontal, 7).frame(height: 18).background(bg).clipShape(Capsule()).fixedSize()
    }
    func btn(_ title: String, _ kind: BentoBtnKind = .standard, small: Bool = true, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        let (fg, bg, border) = ([.primary: (surface, text, Color.clear), .danger: (danger, danger.opacity(0.11), danger.opacity(0.26)), .dangerFill: (Color.white, danger, Color.clear)][kind] ?? (text, surface, lineStrong))
        return Button(action: action) { Text(title).font(GaugeFont.sans(small ? 11 : 11.5, weight: .semibold)).foregroundColor(fg).padding(.horizontal, small ? 9 : 11).frame(height: small ? 24 : 28).bentoSurface(bg, border: border, radius: small ? 7 : 8) }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.45 : 1)
    }
    func rowLabel(_ title: String, _ subtitle: String = "", singleLine: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1.5) {
            Text(title).font(GaugeFont.sans(12.5, weight: .medium)).foregroundColor(text).lineLimit(singleLine ? 1 : nil)
            if !subtitle.isEmpty { Text(subtitle).font(GaugeFont.sans(11)).foregroundColor(faint).lineLimit(singleLine ? 1 : nil) }
        }
    }
    func switchRow(_ title: String, _ subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            rowLabel(title, subtitle)
            Spacer(minLength: 4)
            Toggle("", isOn: isOn).toggleStyle(CarbonSwitchStyle()).labelsHidden()
        }.bentoRowPad()
    }
    func listCard<Item: Identifiable, Row: View>(_ items: [Item], @ViewBuilder row: @escaping (Int, Item) -> Row) -> some View {
        BentoCard {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                if idx > 0 { divider() }
                row(idx, item)
            }
        }
    }
    func reorderToggle(_ active: Binding<Bool>) -> some View {
        Button(active.wrappedValue ? "Done" : "Reorder") { active.wrappedValue.toggle() }.buttonStyle(.plain).font(GaugeFont.sans(11, weight: .semibold))
            .foregroundColor(active.wrappedValue ? surface : muted).padding(.horizontal, 6).padding(.vertical, 3)
            .background(active.wrappedValue ? text : Color.black.opacity(0.001)).clipShape(RoundedRectangle(cornerRadius: 6)).contentShape(Rectangle())
    }
    func orderArrows(canUp: Bool, canDown: Bool, onMove: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 3) {
            ForEach([("chevron.up", -1, !canUp), ("chevron.down", 1, !canDown)], id: \.0) { sym, delta, off in
                Button { onMove(delta) } label: {
                    Image(systemName: sym).font(.system(size: 9.5, weight: .semibold)).foregroundColor(text).frame(width: 24, height: 24)
                }.buttonStyle(.plain).bentoSurface(surfaceSub, border: lineStrong, radius: 6).disabled(off).opacity(off ? 0.28 : 1)
            }
        }
    }
    func confirmBar(_ message: String, _ buttonTitle: String, compact: Bool = false, onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 9) {
            Text(message).font(GaugeFont.sans(12)).foregroundColor(text)
            HStack(spacing: 6) {
                Spacer()
                btn("Cancel", action: onCancel)
                btn(buttonTitle, .dangerFill, action: onConfirm)
            }
        }.padding(.horizontal, compact ? 10 : 13).padding(.vertical, compact ? 10 : 12).background(danger.opacity(0.11)).clipShape(RoundedRectangle(cornerRadius: compact ? 10 : 0))
    }
}

struct BentoCard<Content: View>: View {
    var padded = false
    @ViewBuilder let content: () -> Content
    @Environment(\.gaugePalette) private var p
    var body: some View {
        VStack(alignment: .leading, spacing: padded ? 10 : 0) { content() }
            .padding(.horizontal, padded ? 13 : 0).padding(.vertical, padded ? 12 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(p.surface)
            .overlay(alignment: .top) { Rectangle().fill(p.rimTop).frame(height: 1) }
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(p.line, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .shadow(color: .black.opacity(p.isDark ? 0.24 : 0.035), radius: 6, y: 2)
    }
}
struct InstantSegmentButtonStyle: PrimitiveButtonStyle {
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

struct BentoSegmentedBar<Tab: Hashable>: View {
    let items: [(tab: Tab, title: String, count: Int?)]
    @Binding var selection: Tab
    @ViewState private var hoveredTab: Tab?
    @Environment(\.gaugePalette) private var p
    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                let sel = selection == item.tab
                let hovered = hoveredTab == item.tab
                Button {
                    guard selection != item.tab else { return }
                    selection = item.tab
                } label: {
                    HStack(spacing: 5) {
                        Text(item.title).font(GaugeFont.sans(12, weight: sel ? .semibold : .medium))
                        if let c = item.count, c > 0 { Text("\(c)").font(GaugeFont.mono(10, weight: .semibold)).foregroundColor(sel ? p.muted : p.faint) }
                    }
                    .foregroundColor(sel || hovered ? p.text : p.muted)
                    .frame(maxWidth: .infinity).frame(height: 28)
                    .background(sel ? p.surface : (hovered ? p.surface.opacity(0.45) : Color.black.opacity(0.001)))
                    .clipShape(RoundedRectangle(cornerRadius: 8.5))
                    .shadow(color: sel ? .black.opacity(0.08) : .clear, radius: 1.5, y: 1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(InstantSegmentButtonStyle())
                .onHover { isOver in
                    hoveredTab = isOver ? item.tab : (hoveredTab == item.tab ? nil : hoveredTab)
                }
            }
        }
        .padding(3).background(p.surface2).clipShape(RoundedRectangle(cornerRadius: 11))
    }
}
struct CarbonSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View { SwitchBody(isOn: configuration.$isOn) }
    private struct SwitchBody: View {
        @Binding var isOn: Bool
        @Environment(\.gaugePalette) private var p
        var body: some View {
            Button { isOn.toggle() } label: {
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule().fill(isOn ? p.text : p.surface2).overlay(Capsule().strokeBorder(isOn ? .clear : p.line, lineWidth: 1))
                    Circle().fill(p.surface).shadow(color: .black.opacity(0.2), radius: 1.5, y: 1).frame(width: 14, height: 14).padding(3)
                }
                .frame(width: 34, height: 20).animation(.easeOut(duration: 0.14), value: isOn)
            }
            .buttonStyle(.plain)
        }
    }
}
struct HeaderIconButton: View {
    let systemName, helpText: String
    var spinning = false
    var accentColor: Color?
    let action: () -> Void
    @ViewState private var hovered = false
    @Environment(\.gaugePalette) private var p
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Button(action: action) {
            Image(systemName: systemName).font(.system(size: 13.5, weight: .medium))
                .foregroundColor(spinning ? (accentColor ?? p.accent) : (hovered ? p.text : p.muted))
                .rotationEffect(.degrees(spinning && !reduceMotion ? 360 : 0))
                .animation(spinning && !reduceMotion ? .linear(duration: 0.8).repeatForever(autoreverses: false) : .default, value: spinning)
                .frame(width: 26, height: 26).background(hovered ? p.surface2 : Color.black.opacity(0.001)).clipShape(RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).contentShape(Rectangle()).noFocusRing().help(helpText).onHover { hovered = $0 }
    }
}

private extension View {
    @ViewBuilder func noFocusRing() -> some View {
        if #available(macOS 14.0, *) { self.focusEffectDisabled() }
        else { self }
    }
}
struct SecretEditorBlock: View {
    let configured: Bool
    let maskedValue, emptyLabel, setLabel, placeholder: String
    var secure = true, multiline = false, showCancel = true
    let isEditing: Bool
    @Binding var draft: String
    let onEdit: (Bool) -> Void
    let onSave, onRequestRemove: () -> Void
    var onFocusChange: ((Bool) -> Void)?
    @FocusState private var focused: Bool
    @Environment(\.gaugePalette) private var p
    var body: some View {
        if isEditing {
            VStack(alignment: .leading, spacing: 8) {
                if multiline { TextEditor(text: $draft).font(GaugeFont.mono(11, weight: .regular)).frame(height: 76).padding(6).bentoSurface(p.surfaceSub, border: p.lineStrong, radius: 9).focused($focused) }
                else if secure { SecureField(placeholder, text: $draft).font(GaugeFont.sans(12)).bentoInput(p).focused($focused).onSubmit(onSave) }
                else { TextField(placeholder, text: $draft).font(GaugeFont.sans(12)).bentoInput(p).focused($focused).onSubmit(onSave) }
                HStack(spacing: 6) {
                    Spacer()
                    if showCancel { p.btn("Cancel") { onEdit(false) } }
                    p.btn("Save", .primary, action: onSave)
                }
            }
            .onChange(of: focused) { onFocusChange?($0) }
            .onDisappear { if focused { onFocusChange?(false) } }
        } else {
            HStack(spacing: 8) {
                Text(configured ? (maskedValue.isEmpty ? "Saved" : maskedValue) : emptyLabel).font(GaugeFont.mono(11)).foregroundColor(configured ? p.text : p.faint).lineLimit(1)
                    .padding(.horizontal, 8).padding(.vertical, 4).bentoSurface(p.surfaceSub, border: p.line, radius: 6)
                Spacer(minLength: 4)
                if configured {
                    p.btn("Replace") { onEdit(true) }
                    p.btn("Remove", .danger, action: onRequestRemove)
                } else { p.btn(setLabel) { onEdit(true) } }
            }
        }
    }
}

import AppKit
import CoreGraphics
import GaugeCore
import SwiftUI

public enum GaugeArtwork {
    static func makeRetinaRep(size: NSSize) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        return rep
    }
    public static func trayTemplateImage(choice: AppIconChoice) -> NSImage {
        let size = NSSize(width: 22, height: 22)
        guard let rep = makeRetinaRep(size: size) else { return NSImage(size: size) }
        if let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.translateBy(x: 1.65, y: 1.65)
            ctx.scaleBy(x: 0.85, y: 0.85)
            drawMark(choice: choice, in: ctx, monochrome: NSColor.black.cgColor)
            ctx.restoreGState()
        }
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        img.isTemplate = true
        return img
    }
    public static func trayBarsTemplateImage(primary: Double, secondary: Double?) -> NSImage {
        let size = NSSize(width: 22, height: 22)
        guard let rep = makeRetinaRep(size: size) else { return NSImage(size: size) }
        if let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
            func drawTrack(y: CGFloat, h: CGFloat, pct: Double) {
                let rect = CGRect(x: 2, y: y, width: 18, height: h), r = min(2.0, h / 2)
                let framePath = CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: r, cornerHeight: r, transform: nil)
                ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.75).cgColor)
                ctx.setLineWidth(1.0)
                ctx.addPath(framePath)
                ctx.strokePath()
                let fillW = max(0, min(18, (CGFloat(max(0, min(100, pct))) / 100.0 * 18.0).rounded()))
                if fillW >= 1 {
                    ctx.saveGState()
                    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
                    ctx.clip()
                    ctx.setFillColor(NSColor.black.cgColor)
                    ctx.fill(CGRect(x: 2, y: y, width: fillW, height: h))
                    ctx.restoreGState()
                }
            }
            if let secondary {
                drawTrack(y: 5.5, h: 6.0, pct: primary)
                drawTrack(y: 13.5, h: 3.5, pct: secondary)
            } else {
                drawTrack(y: 7.5, h: 7.0, pct: primary)
            }
            ctx.restoreGState()
        }
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        img.isTemplate = true
        return img
    }
    fileprivate static func drawMark(choice: AppIconChoice, in ctx: CGContext, monochrome: CGColor?) {
        let deg = CGFloat.pi / 180.0
        ctx.setLineWidth(3.0)
        ctx.setLineJoin(.round)
        switch choice {
        case .gauge:
            ctx.setStrokeColor(monochrome ?? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.setLineCap(.butt)
            ctx.beginPath()
            ctx.addArc(center: CGPoint(x: 11, y: 8), radius: 4.5, startAngle: -20 * deg, endAngle: 270 * deg, clockwise: false)
            ctx.strokePath()
            ctx.setLineCap(.round)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 15.5, y: 8))
            ctx.addLine(to: CGPoint(x: 15.5, y: 14.5))
            ctx.addArc(center: CGPoint(x: 11.5, y: 14.5), radius: 4, startAngle: 0, endAngle: 145 * deg, clockwise: false)
            ctx.strokePath()
            let dx = 11.0 + 4.5 * cos(-55 * deg), dy = 8.0 + 4.5 * sin(-55 * deg)
            ctx.setFillColor(monochrome ?? CGColor(srgbRed: 1, green: 0.353, blue: 0.122, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: dx - 1.5, y: dy - 1.5, width: 3, height: 3))
        case .classic:
            let c = CGPoint(x: 11.5, y: 11.5), r: CGFloat = 6.0, blue = monochrome ?? CGColor(srgbRed: 0.259, green: 0.522, blue: 0.957, alpha: 1)
            let arcs: [(CGColor, CGFloat, CGFloat)] = [
                (monochrome ?? CGColor(srgbRed: 0.918, green: 0.263, blue: 0.208, alpha: 1), -42, -131),
                (monochrome ?? CGColor(srgbRed: 0.984, green: 0.737, blue: 0.020, alpha: 1), -145, -215),
                (monochrome ?? CGColor(srgbRed: 0.204, green: 0.659, blue: 0.325, alpha: 1), -229, -311),
            ]
            ctx.setLineCap(.butt)
            for (color, a0, a1) in arcs {
                ctx.setStrokeColor(color)
                ctx.beginPath()
                ctx.addArc(center: c, radius: r, startAngle: a0 * deg, endAngle: a1 * deg, clockwise: true)
                ctx.strokePath()
            }
            ctx.setStrokeColor(blue)
            ctx.beginPath()
            ctx.addArc(center: c, radius: r, startAngle: -325 * deg, endAngle: -360 * deg, clockwise: true)
            ctx.addLine(to: c)
            ctx.strokePath()
            ctx.setFillColor(blue)
            ctx.fillEllipse(in: CGRect(x: c.x - 1.5, y: c.y - 1.5, width: 3, height: 3))
        }
    }
}

struct GaugeBrandMark: View {
    let choice: AppIconChoice
    var size: CGFloat = 22, monochrome = false
    var body: some View {
        Canvas { context, sz in
            let w = min(sz.width, sz.height)
            context.withCGContext { cg in
                cg.saveGState()
                if choice == .gauge && !monochrome {
                    let r = w * 185.4 / 824.0
                    cg.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: w, height: w), cornerWidth: r, cornerHeight: r, transform: nil))
                    cg.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                    cg.fillPath()
                    cg.translateBy(x: w * 0.14, y: w * 0.14)
                    cg.scaleBy(x: w * 0.72 / 22.0, y: w * 0.72 / 22.0)
                    GaugeArtwork.drawMark(choice: .gauge, in: cg, monochrome: nil)
                } else {
                    let off = monochrome ? w * 0.075 : 0, scale = (monochrome ? w * 0.85 : w) / 22.0
                    cg.translateBy(x: off, y: off)
                    cg.scaleBy(x: scale, y: scale)
                    GaugeArtwork.drawMark(choice: choice, in: cg, monochrome: monochrome ? NSColor.labelColor.cgColor : nil)
                }
                cg.restoreGState()
            }
        }
        .frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct SegmentedMeterBar: View {
    let percent: Double
    let tint: Color
    let tone: QuotaTone
    var expectedRemaining: Double?
    var paceStage: UsagePace.Stage = .onTrack
    @Environment(\.gaugePalette) private var p
    var body: some View {
        let clamped = max(0, min(100, percent)), lit = Int((clamped / 100.0 * 40.0).rounded())
        let onColor = tone == .danger ? p.danger : (tone == .warning ? p.warn : tint)
        let tickColor = paceStage == .farAhead ? p.danger : (paceStage == .ahead ? p.warn : p.text.opacity(0.62))
        Canvas { ctx, size in
            let segW = max(1, (size.width - 78) / 40), barY: CGFloat = 2, barH = max(4, size.height - 2)
            for i in 0..<40 {
                ctx.fill(Path(roundedRect: CGRect(x: CGFloat(i) * (segW + 2), y: barY, width: segW, height: barH), cornerRadius: 1), with: .color(i < lit ? onColor : onColor.opacity(0.16)))
            }
            if let expected = expectedRemaining, expected > 4, expected < 96 {
                let cx = max(2, min(size.width - 2, CGFloat(expected / 100.0) * size.width))
                // Crisp background cutout + 1pt gauge tick + subtle top pointer triangle
                ctx.fill(Path(CGRect(x: cx - 1.25, y: barY, width: 2.5, height: barH)), with: .color(p.bg.opacity(0.88)))
                ctx.fill(Path(roundedRect: CGRect(x: cx - 0.5, y: barY, width: 1.0, height: barH), cornerRadius: 0.5), with: .color(tickColor))
                var tri = Path()
                tri.move(to: CGPoint(x: cx, y: barY + 0.5))
                tri.addLine(to: CGPoint(x: cx - 2.2, y: 0))
                tri.addLine(to: CGPoint(x: cx + 2.2, y: 0))
                tri.closeSubpath()
                ctx.fill(tri, with: .color(tickColor))
            }
        }
        .frame(height: 11).accessibilityLabel("\(Int(clamped.rounded()))% remaining")
    }
}

enum VendorGlyphKind: Sendable { case gemini, claude, commandCode, openDesign, google, gcp }
func vendorGlyphKind(for baseID: String) -> VendorGlyphKind {
    ["commandcode": VendorGlyphKind.commandCode, "opendesign": .openDesign, "gcp": .gcp][baseID] ?? .google
}

struct VendorGlyph: View {
    let kind: VendorGlyphKind
    var size: CGFloat = 13, color: Color = .primary
    var body: some View {
        Canvas { ctx, sz in
            let u = min(sz.width, sz.height) / 24.0, sc = CGAffineTransform(scaleX: u, y: u)
            let pt: (CGFloat, CGFloat) -> CGPoint = { CGPoint(x: $0, y: $1) }
            switch kind {
            case .gemini:
                ctx.fill(Path { p in
                    p.move(to: pt(12, 1.2))
                    p.addQuadCurve(to: pt(22.8, 12), control: pt(13.4, 10.6))
                    p.addQuadCurve(to: pt(12, 22.8), control: pt(13.4, 13.4))
                    p.addQuadCurve(to: pt(1.2, 12), control: pt(10.6, 13.4))
                    p.addQuadCurve(to: pt(12, 1.2), control: pt(10.6, 10.6))
                    p.closeSubpath()
                }.applying(sc), with: .color(color))
            case .claude:
                for deg in stride(from: 0.0, to: 180.0, by: 30.0) {
                    let rad = deg * .pi / 180.0, r: CGFloat = Int(deg) % 60 == 0 ? 9.8 : 8.2
                    ctx.stroke(Path { $0.addLines([pt(12 - cos(rad) * r, 12 - sin(rad) * r), pt(12 + cos(rad) * r, 12 + sin(rad) * r)]) }.applying(sc), with: .color(color), style: StrokeStyle(lineWidth: 2.1 * u, lineCap: .round))
                }
            case .commandCode:
                ctx.stroke(Path { p in
                    p.addRect(CGRect(x: 8.5, y: 8.5, width: 7, height: 7))
                    for (cx, cy) in [(6.0, 6.0), (18.0, 6.0), (6.0, 18.0), (18.0, 18.0)] { p.addEllipse(in: CGRect(x: cx - 2.6, y: cy - 2.6, width: 5.2, height: 5.2)) }
                }.applying(sc), with: .color(color), style: StrokeStyle(lineWidth: 2.1 * u, lineJoin: .round))
            case .openDesign:
                ctx.stroke(Path(roundedRect: CGRect(x: 3, y: 3, width: 18, height: 18), cornerRadius: 6).applying(sc), with: .color(color), style: StrokeStyle(lineWidth: 2.0 * u))
                ctx.fill(Path { p in
                    p.addLines([pt(9.2, 8.5), pt(16.2, 11.4), pt(12.6, 12.6), pt(11.4, 16.2)])
                    p.closeSubpath()
                }.applying(sc), with: .color(color))
            case .google:
                ctx.stroke(Path { p in
                    p.addArc(center: pt(12, 12), radius: 7.8, startAngle: .degrees(-38), endAngle: .degrees(0), clockwise: true)
                    p.addLine(to: pt(12, 12))
                }.applying(sc), with: .color(color), style: StrokeStyle(lineWidth: 3.4 * u, lineCap: .butt, lineJoin: .round))
            case .gcp:
                ctx.stroke(Path { p in
                    p.addArc(center: pt(8.2, 14.5), radius: 4.5, startAngle: .degrees(90), endAngle: .degrees(260), clockwise: false)
                    p.addArc(center: pt(12.6, 9.6), radius: 5.2, startAngle: .degrees(200), endAngle: .degrees(350), clockwise: false)
                    p.addArc(center: pt(17.5, 14.5), radius: 4.5, startAngle: .degrees(280), endAngle: .degrees(90), clockwise: false)
                    p.closeSubpath()
                }.applying(sc), with: .color(color), style: StrokeStyle(lineWidth: 2.2 * u, lineJoin: .round))
            }
        }
        .frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct GoogleAvatarView: View {
    let slotKey, name, email, tier: String
    let size: CGFloat
    @ObservedObject var appState: AppState
    @Environment(\.gaugePalette) private var p
    var body: some View {
        let pad: CGFloat = size <= 24 ? 1.5 : 2.0, kind = PlanTierKind.from(tier)
        let initial = String((!name.isEmpty ? name : (!email.isEmpty ? email : "G")).trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
        let ring: [Color]? = kind == .ultra ? [Color(hex: 0x4285F4), Color(hex: 0x9B72CB), Color(hex: 0xD96570), Color(hex: 0xF2A600), Color(hex: 0x4285F4)] : (kind == .pro ? [Color(hex: 0x4285F4), Color(hex: 0x34A853), Color(hex: 0x4285F4)] : nil)
        ZStack {
            if let ring { Circle().fill(AngularGradient(colors: ring, center: .center, angle: .degrees(140))) } else { Circle().fill(p.lineStrong) }
            Group {
                if !slotKey.isEmpty, let data = appState.avatarImageData(slotKey: slotKey), let img = NSImage(data: data) { Image(nsImage: img).resizable().scaledToFill() }
                else {
                    ZStack {
                        p.surface2
                        Text(initial).font(GaugeFont.sans(max(9, size * 0.42), weight: .semibold)).foregroundColor(p.text)
                    }
                }
            }
            .frame(width: size - pad * 2, height: size - pad * 2).clipShape(Circle())
        }
        .frame(width: size, height: size)
    }
}

struct PlanPillView: View {
    let text: String
    var compact = false
    @Environment(\.gaugePalette) private var p
    var body: some View {
        let kind = PlanTierKind.from(text)
        let grad: [Color]? = kind == .ultra ? [Color(hex: 0x4285F4), Color(hex: 0x9B72CB), Color(hex: 0xD96570)] : (kind == .pro ? [Color(hex: 0x1A73E8), Color(hex: 0x34A853)] : nil)
        Text(text).font(GaugeFont.sans(compact ? 10.5 : 11, weight: .semibold)).foregroundColor(kind == .free ? p.muted : .white)
            .padding(.horizontal, compact ? 7.5 : 8).padding(.vertical, compact ? 2 : 2.5)
            .background(Group { if let grad { LinearGradient(colors: grad, startPoint: .leading, endPoint: .trailing) } else { p.surface2 } })
            .clipShape(Capsule()).fixedSize()
    }
}

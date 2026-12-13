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
            func drawCapsule(y: CGFloat, h: CGFloat, pct: Double) {
                let rect = CGRect(x: 2.5, y: y, width: 17.0, height: h), r = h / 2.0
                let track = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
                ctx.setFillColor(NSColor.black.withAlphaComponent(0.26).cgColor)
                ctx.addPath(track)
                ctx.fillPath()
                let clamped = max(0, min(100, pct))
                let fillW = clamped <= 0.5 ? 0 : max(h, CGFloat(clamped / 100.0) * rect.width)
                if fillW > 0 {
                    ctx.saveGState()
                    ctx.addPath(track)
                    ctx.clip()
                    let fillRect = CGRect(x: rect.minX, y: rect.minY, width: min(rect.width, fillW), height: h)
                    let fr = min(r, fillRect.width / 2.0)
                    ctx.setFillColor(NSColor.black.cgColor)
                    ctx.addPath(CGPath(roundedRect: fillRect, cornerWidth: fr, cornerHeight: fr, transform: nil))
                    ctx.fillPath()
                    ctx.restoreGState()
                }
            }
            if let secondary {
                drawCapsule(y: 6.0, h: 5.0, pct: primary)
                drawCapsule(y: 13.5, h: 2.8, pct: secondary)
            } else {
                drawCapsule(y: 8.2, h: 5.6, pct: primary)
            }
            ctx.restoreGState()
        }
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        img.isTemplate = true
        return img
    }
    public static func trayArcIconTemplateImage(choice: AppIconChoice, percent: Double) -> NSImage {
        let size = NSSize(width: 22, height: 22)
        guard let rep = makeRetinaRep(size: size) else { return NSImage(size: size) }
        if let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext {
            ctx.saveGState()
            ctx.setShouldAntialias(true)
            ctx.setAllowsAntialiasing(true)

            // 225° open-bottom canopy arc (y-up CG coords: 202.5° clockwise to -22.5°)
            let deg = CGFloat.pi / 180.0
            let center = CGPoint(x: 11.0, y: 10.2)
            let radius: CGFloat = 9.0
            let startA = 202.5 * deg
            let sweep = 225.0 * deg
            let endFull = startA - sweep

            ctx.setLineWidth(2.15)
            ctx.setLineCap(.round)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.28).cgColor)
            ctx.beginPath()
            ctx.addArc(center: center, radius: radius, startAngle: startA, endAngle: endFull, clockwise: true)
            ctx.strokePath()

            let clamped = max(0, min(100, percent))
            if clamped >= 1.0 {
                let activeEnd = startA - CGFloat(clamped / 100.0) * sweep
                ctx.setStrokeColor(NSColor.black.cgColor)
                ctx.beginPath()
                ctx.addArc(center: center, radius: radius, startAngle: startA, endAngle: activeEnd, clockwise: true)
                ctx.strokePath()
            } else {
                let dx = center.x + radius * cos(startA)
                let dy = center.y + radius * sin(startA)
                ctx.setFillColor(NSColor.black.withAlphaComponent(0.65).cgColor)
                ctx.fillEllipse(in: CGRect(x: dx - 1.05, y: dy - 1.05, width: 2.1, height: 2.1))
            }

            // Brand mark nestled cleanly beneath the progress arc (flip to y-down 22x22)
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
            let isClassic = choice == .classic
            let iconScale: CGFloat = isClassic ? 0.56 : 0.62
            let iconOffsetY: CGFloat = isClassic ? 1.5 : 2.35
            let inset = (22.0 - 22.0 * iconScale) / 2.0
            ctx.translateBy(x: inset - (isClassic ? 0.25 : 0), y: inset + iconOffsetY)
            ctx.scaleBy(x: iconScale, y: iconScale)
            drawMark(choice: choice, in: ctx, monochrome: NSColor.black.cgColor)
            ctx.restoreGState()
        }
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        img.isTemplate = true
        return img
    }
    fileprivate static func drawMark(choice: AppIconChoice, in ctx: CGContext, monochrome: CGColor?, gaugeInk: CGColor? = nil, gaugeDot: CGColor? = nil) {
        let deg = CGFloat.pi / 180.0
        ctx.setLineWidth(3.0)
        ctx.setLineJoin(.round)
        switch choice {
        case .gauge:
            ctx.setStrokeColor(monochrome ?? gaugeInk ?? CGColor(srgbRed: 0.106, green: 0.106, blue: 0.118, alpha: 1))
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
            ctx.setFillColor(monochrome ?? gaugeDot ?? CGColor(srgbRed: 0.918, green: 0.325, blue: 0.153, alpha: 1))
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
                    let cardRect = CGRect(x: 0.5, y: 0.5, width: max(1, w - 1), height: max(1, w - 1))
                    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: r, cornerHeight: r, transform: nil)
                    cg.saveGState()
                    cg.addPath(cardPath)
                    cg.clip()
                    let cs = CGColorSpaceCreateDeviceRGB()
                    let plateColors = [
                        CGColor(srgbRed: 0.965, green: 0.957, blue: 0.937, alpha: 1), // #F6F4EF
                        CGColor(srgbRed: 0.918, green: 0.902, blue: 0.871, alpha: 1), // #EAE6DE
                        CGColor(srgbRed: 0.855, green: 0.835, blue: 0.792, alpha: 1), // #DAD5CA
                    ] as CFArray
                    if let grad = CGGradient(colorsSpace: cs, colors: plateColors, locations: [0.0, 0.5, 1.0]) {
                        let center = CGPoint(x: w * 0.28, y: w * 0.14)
                        cg.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: w * 0.98, options: [.drawsAfterEndLocation])
                    }
                    cg.restoreGState()
                    cg.addPath(cardPath)
                    cg.setStrokeColor(CGColor(srgbRed: 0.078, green: 0.078, blue: 0.086, alpha: 0.14))
                    cg.setLineWidth(1.0)
                    cg.strokePath()
                    cg.translateBy(x: w * 0.14, y: w * 0.14)
                    cg.scaleBy(x: w * 0.72 / 22.0, y: w * 0.72 / 22.0)
                    GaugeArtwork.drawMark(
                        choice: .gauge, in: cg, monochrome: nil,
                        gaugeInk: CGColor(srgbRed: 0.106, green: 0.106, blue: 0.118, alpha: 1),
                        gaugeDot: CGColor(srgbRed: 0.918, green: 0.325, blue: 0.153, alpha: 1)
                    )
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
        let tickColor = paceStage == .farAhead ? p.danger : (paceStage == .ahead ? p.warn : p.text)
        Canvas { ctx, size in
            let segW = max(1, (size.width - 78) / 40), barY: CGFloat = 4, barH: CGFloat = 9
            for i in 0..<40 {
                ctx.fill(Path(roundedRect: CGRect(x: CGFloat(i) * (segW + 2), y: barY, width: segW, height: barH), cornerRadius: 1), with: .color(i < lit ? onColor : onColor.opacity(0.16)))
            }
            if let expected = expectedRemaining, expected > 3, expected < 97 {
                let cx = max(4, min(size.width - 4, CGFloat(expected / 100.0) * size.width))
                // Wide clean cutout + bold 2pt gauge needle + crisp top pointer triangle
                ctx.fill(Path(CGRect(x: cx - 2.2, y: barY - 0.5, width: 4.4, height: barH + 1.5)), with: .color(p.bg))
                ctx.fill(Path(roundedRect: CGRect(x: cx - 1.0, y: barY - 1.0, width: 2.0, height: barH + 2.5), cornerRadius: 1.0), with: .color(tickColor))
                var tri = Path()
                tri.move(to: CGPoint(x: cx, y: barY + 0.5))
                tri.addLine(to: CGPoint(x: cx - 3.6, y: 0))
                tri.addLine(to: CGPoint(x: cx + 3.6, y: 0))
                tri.closeSubpath()
                ctx.fill(tri, with: .color(tickColor))
            }
        }
        .frame(height: 15).accessibilityLabel("\(Int(clamped.rounded()))% remaining")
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

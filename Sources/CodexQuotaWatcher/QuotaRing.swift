import AppKit
import CoreText

struct QuotaRing {
    private struct DisplayState: Equatable {
        let remaining: Int?
        let stale: Bool
        let appearance: NSAppearance.Name
    }

    private var displayed: DisplayState?

    @MainActor
    mutating func update(_ button: NSButton, remaining: Int?, stale: Bool) {
        let appearance = button.effectiveAppearance
        let state = DisplayState(remaining: remaining, stale: stale, appearance: appearance.name)
        // Setting the image can trigger another effectiveAppearance notification.
        guard displayed != state else { return }
        displayed = state
        button.image = Self.image(remaining: remaining, stale: stale, appearance: appearance)
    }

    private static let silver = NSColor(name: nil) { appearance in
        let darkMenuBar = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let shade: CGFloat = darkMenuBar ? 0.83 : 0.38
        return NSColor(srgbRed: shade, green: shade, blue: shade, alpha: 1)
    }

    static func image(remaining: Int?, stale: Bool, appearance: NSAppearance) -> NSImage {
        NSImage(size: NSSize(width: 22, height: 22), flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            appearance.performAsCurrentDrawingAppearance {
                draw(remaining: remaining, stale: stale, in: bounds, context: context)
            }
            return true
        }
    }

    private static func draw(remaining: Int?, stale: Bool, in bounds: NSRect, context: CGContext) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let radius: CGFloat = 9.8
        let track = NSBezierPath(ovalIn: bounds.insetBy(dx: bounds.midX - radius, dy: bounds.midY - radius))
        track.lineWidth = 1.8
        if stale { track.setLineDash([2, 1.3], count: 2, phase: 0) }
        NSColor.tertiaryLabelColor.setStroke()
        track.stroke()

        if let remaining, remaining > 0 {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90,
                          endAngle: 90 - 360 * CGFloat(remaining) / 100, clockwise: true)
            arc.lineWidth = track.lineWidth
            if stale { arc.setLineDash([2, 1.3], count: 2, phase: 0) }
            silver.setStroke()
            arc.stroke()
        }

        let digits = NSMutableAttributedString(string: remaining.map { String($0) } ?? "–", attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold, width: .condensed),
            .foregroundColor: NSColor.labelColor
        ])
        if remaining != nil {
            digits.append(NSAttributedString(string: "%", attributes: [
                .font: NSFont.systemFont(ofSize: 8, weight: .medium, width: .condensed),
                .foregroundColor: NSColor.labelColor
            ]))
        }
        let line = CTLineCreateWithAttributedString(digits)
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let scale = min(1, 16 / max(1, ink.width))
        context.saveGState()
        context.translateBy(x: center.x, y: center.y)
        context.scaleBy(x: scale, y: scale)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: -ink.midX, y: -ink.midY)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}

import AppKit
import Testing
@testable import CodexQuotaWatcher

@MainActor
@Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
func ringAndDigitsFollowMenuBarAppearance(_ name: NSAppearance.Name) throws {
    let appearance = try #require(NSAppearance(named: name))
    let ring = QuotaRing.image(remaining: 50, stale: false, appearance: appearance)
    let context = try #require(CGContext(data: nil, width: 44, height: 44, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.scaleBy(x: 2, y: 2)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    ring.draw(in: NSRect(origin: .zero, size: ring.size))
    NSGraphicsContext.restoreGraphicsState()

    let pixels = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
    // On a half-full ring the right edge is silver and the left edge is only the track.
    let arc = try #require(pixels.colorAt(x: 41, y: 22)?.usingColorSpace(.sRGB))
    let track = try #require(pixels.colorAt(x: 2, y: 22)?.usingColorSpace(.sRGB))
    #expect(abs(arc.redComponent - arc.greenComponent) < 0.02)
    #expect(abs(arc.redComponent - arc.blueComponent) < 0.02)
    #expect(arc.alphaComponent > 0.9)
    let background: CGFloat = name == .darkAqua ? 0 : 1
    let trackShade = track.redComponent * track.alphaComponent + background * (1 - track.alphaComponent)
    if name == .darkAqua {
        #expect(arc.redComponent > trackShade + 0.25)
    } else {
        #expect(arc.redComponent < trackShade - 0.25)
    }
    // Between the glyphs and the track, the wallpaper should be fully visible.
    for y in [9, 34] {
        for x in 18...25 {
            #expect(pixels.colorAt(x: x, y: y)?.alphaComponent == 0)
        }
    }
    let ink = (17...26).flatMap { y in
        (8...35).compactMap { x in pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) }
    }.filter { $0.alphaComponent > 0.8 }
    #expect(!ink.isEmpty)
    #expect(ink.allSatisfy { name == .darkAqua ? $0.redComponent > 0.7 : $0.redComponent < 0.3 })
}

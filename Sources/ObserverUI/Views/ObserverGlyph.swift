import AppKit
import SwiftUI

/// Observer's one-colour mark: a round eye with a slit pupil and three sensor
/// stalks, the app icon (`assets/icon.svg`) reduced to what reads at menu bar
/// size. A template image, so macOS tints it for a light or dark menu bar.
@MainActor
public enum ObserverGlyph {
    /// The glyph at menu bar size.
    public static let menuBar = image(size: 18)

    /// The glyph `size` points square.
    public static func image(size: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            draw(in: rect)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Observer"
        return image
    }

    /// Draws the glyph, designed on a 36-unit square with y down.
    private static func draw(in rect: NSRect) {
        let scale = rect.width / 36
        // Small sizes get heavier strokes and dots, so the stalks do not vanish.
        let small = rect.width < 24
        let transform = NSAffineTransform()
        transform.translateX(by: rect.minX, yBy: rect.minY)
        transform.scale(by: scale)
        transform.concat()
        NSColor.black.set()

        let lines = NSBezierPath()
        lines.lineWidth = small ? 2.6 : 2.2
        lines.lineCapStyle = .round
        for (from, to) in [
            (NSPoint(x: 11.5, y: 12.6), NSPoint(x: 8, y: 6.6)),
            (NSPoint(x: 18, y: 10.4), NSPoint(x: 18, y: 4)),
            (NSPoint(x: 24.5, y: 12.6), NSPoint(x: 28, y: 6.6)),
        ] {
            lines.move(to: from)
            lines.line(to: to)
        }
        lines.appendOval(in: NSRect(x: 18 - 11.4, y: 22 - 11.4, width: 22.8, height: 22.8))
        lines.stroke()

        let radius: CGFloat = small ? 2.3 : 2
        for centre in [NSPoint(x: 7.4, y: 5.4), NSPoint(x: 18, y: 2.8), NSPoint(x: 28.6, y: 5.4)] {
            NSBezierPath(
                ovalIn: NSRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)
            ).fill()
        }

        let pupil = NSBezierPath()
        pupil.move(to: NSPoint(x: 18, y: 15))
        pupil.curve(to: NSPoint(x: 18, y: 29), controlPoint1: NSPoint(x: 21.6, y: 18.6), controlPoint2: NSPoint(x: 21.6, y: 25.4))
        pupil.curve(to: NSPoint(x: 18, y: 15), controlPoint1: NSPoint(x: 14.4, y: 25.4), controlPoint2: NSPoint(x: 14.4, y: 18.6))
        pupil.close()
        pupil.fill()
    }
}

/// The picture for a menu bar state: Observer's glyph when idle, an SF Symbol otherwise.
struct StateImage: View {
    let state: MenuBarState
    /// The glyph's size in points (the SF Symbols follow the font).
    var glyphSize: CGFloat = 18

    var body: some View {
        if state == .idle {
            Image(nsImage: glyphSize == 18 ? ObserverGlyph.menuBar : ObserverGlyph.image(size: glyphSize))
                .renderingMode(.template)
        } else {
            Image(systemName: state.symbolName)
        }
    }
}

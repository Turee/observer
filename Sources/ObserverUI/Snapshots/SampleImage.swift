import AppKit
import Foundation
import ObserverCore

/// A synthetic screenshot of a Finnish chat thread for the snapshot renderer,
/// drawn off-screen, and the record the pipeline would make of it.
enum SampleImage {
    struct Message {
        var author: String
        var time: String
        var text: String
        var color: NSColor
    }

    static let channel = "# mokkiporukka"

    static let messages: [Message] = [
        Message(
            author: "Liisa Nieminen", time: "08.15", text: "Keittiön lattialla on vettä, tiskipöydän alta tihkuu.",
            color: NSColor(calibratedRed: 0.85, green: 0.35, blue: 0.35, alpha: 1)),
        Message(
            author: "Ture", time: "08.20", text: "Voitko sulkea pääventtiilin? Se on eteisen kaapissa.",
            color: NSColor(calibratedRed: 0.25, green: 0.5, blue: 0.85, alpha: 1)),
        Message(
            author: "Liisa Nieminen", time: "08.26", text: "Suljettu. Soitan putkimiehelle, Pallaksen LVI tulee huomenna.",
            color: NSColor(calibratedRed: 0.85, green: 0.35, blue: 0.35, alpha: 1)),
        Message(
            author: "Matti Virtanen", time: "08.41", text: "Hyvä. Otan kuivaimen mukaan perjantaina.",
            color: NSColor(calibratedRed: 0.3, green: 0.65, blue: 0.4, alpha: 1)),
    ]

    /// The note the user gave with the image.
    static let note = "Mökkiporukan ketju Pallastunturin mökin vesivuodosta. Ture olen minä."

    /// What text recognition found: exact words, a line order of its own.
    static var recognizedText: String {
        ([channel] + messages.flatMap { ["\($0.author) \($0.time)", $0.text] }).joined(separator: "\n")
    }

    /// The record the chat model made, in the thread prompt's line form.
    static var record: String {
        messages.map { "[\($0.time.replacingOccurrences(of: ".", with: ":"))] \($0.author): \($0.text)" }
            .joined(separator: "\n")
    }

    /// The screenshot as PNG, 1040×620 pixels (a 2× capture of a 520×310 window).
    static func png() -> Data {
        let width = 1040
        let height = 620
        guard
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: bitmap)
        else { return Data() }
        NSGraphicsContext.saveGraphicsState()
        // Top-left origin at 2×, so the layout reads like the screen in points.
        let cg = context.cgContext
        cg.translateBy(x: 0, y: CGFloat(height))
        cg.scaleBy(x: 2, y: -2)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        draw(size: NSSize(width: width / 2, height: height / 2))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:]) ?? Data()
    }

    private static func draw(size: NSSize) {
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor(calibratedWhite: 0.96, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: size.width, height: 38).fill()
        NSColor(calibratedWhite: 0.85, alpha: 1).setFill()
        NSRect(x: 0, y: 38, width: size.width, height: 1).fill()
        text(channel, font: .boldSystemFont(ofSize: 14), color: .black, at: NSPoint(x: 16, y: 11))
        var y: CGFloat = 54
        for message in messages {
            let avatar = NSBezierPath(roundedRect: NSRect(x: 16, y: y, width: 34, height: 34), xRadius: 7, yRadius: 7)
            message.color.setFill()
            avatar.fill()
            let initials = message.author.split(separator: " ").compactMap(\.first).map(String.init).joined()
            text(initials, font: .boldSystemFont(ofSize: 13), color: .white, at: NSPoint(x: initials.count == 1 ? 28 : 23, y: y + 9))
            text(message.author, font: .boldSystemFont(ofSize: 13), color: .black, at: NSPoint(x: 62, y: y))
            let nameWidth = (message.author as NSString).size(withAttributes: [.font: NSFont.boldSystemFont(ofSize: 13)]).width
            text(message.time, font: .systemFont(ofSize: 11), color: .gray, at: NSPoint(x: 70 + nameWidth, y: y + 2))
            text(message.text, font: .systemFont(ofSize: 13), color: NSColor(calibratedWhite: 0.15, alpha: 1), at: NSPoint(x: 62, y: y + 18))
            y += 62
        }
    }

    private static func text(_ string: String, font: NSFont, color: NSColor, at point: NSPoint) {
        (string as NSString).draw(at: point, withAttributes: [.font: font, .foregroundColor: color])
    }
}

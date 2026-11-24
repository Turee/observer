import CoreGraphics
import CoreText
import Foundation
import ImageIO
import ObserverCore
import ObserverTestSupport
import Testing
import UniformTypeIdentifiers

@testable import ObserverVision

@Suite struct VisionTextRecognizerTests {
    /// The tests that run the real recogniser are opt-in (`OBSERVER_VISION_TESTS=1`):
    /// Vision's start-up after an idle period takes tens of seconds.
    static let realVision = ProcessInfo.processInfo.environment["OBSERVER_VISION_TESTS"] != nil

    /// Black `lines` on white, one under the other, as a PNG file.
    private func writeText(_ lines: [String], to url: URL) throws {
        let width = 900, lineHeight = 60, height = lineHeight * (lines.count + 1)
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica" as CFString, 32, nil)
        for (index, line) in lines.enumerated() {
            let text = NSAttributedString(
                string: line,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
                ])
            context.textPosition = CGPoint(x: 30, y: height - lineHeight * (index + 1))
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }

    @Test(.enabled(if: realVision)) func recognisesFinnishTextOnThisMac() async throws {
        let root = TempRoot()
        let url = root.url.appending(path: "source.png")
        try writeText(["Matti Virtanen 10:42", "Pallastunturin mökin vesijohto vuotaa."], to: url)
        let result = try await VisionTextRecognizer().recognizeText(in: url, languages: ImageConfig.defaultRecognitionLanguages)
        #expect(result.text == "Matti Virtanen 10:42\nPallastunturin mökin vesijohto vuotaa.")
        #expect(result.wordCount == 7)
        let first = try #require(result.lines.first?.box)
        let second = try #require(result.lines.last?.box)
        #expect(first.y < second.y)  // the origin is at the top left
        #expect(result.lines.allSatisfy { $0.confidence > 0 && $0.confidence <= 1 })
    }

    @Test(.enabled(if: realVision)) func anImageWithoutTextGivesNoLines() async throws {
        let root = TempRoot()
        let url = root.url.appending(path: "blank.png")
        try writeText([], to: url)
        let result = try await VisionTextRecognizer().recognizeText(in: url, languages: ["fi-FI"])
        #expect(result.isEmpty)
    }

    @Test func unsupportedLanguagesAreSkipped() {
        let supported = [Locale.Language(identifier: "fi-FI"), Locale.Language(identifier: "en-US")]
        #expect(VisionTextRecognizer.supported(["xx-YY", "en-GB", "fi"], by: supported).map(\.languageCode) == ["en", "fi"])
    }

    @Test(.enabled(if: realVision)) func onlyUnsupportedLanguagesAreRefused() async throws {
        let root = TempRoot()
        let url = root.url.appending(path: "source.png")
        try writeText(["moi"], to: url)
        await #expect(throws: ObserverError.self) {
            try await VisionTextRecognizer().recognizeText(in: url, languages: ["xx-YY"])
        }
    }
}

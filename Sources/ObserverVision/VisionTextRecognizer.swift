import Foundation
import ObserverCore
import Vision

/// ``TextRecognizing`` with Apple Vision's text recognition
/// (`RecognizeTextRequest`, accurate level, language correction on), on this
/// Mac: the image never leaves it.
///
/// Lines come in Vision's order, which is mostly top to bottom but not always
/// the reading order (a diagram's labels, for example).
public struct VisionTextRecognizer: TextRecognizing {
    /// "Apple Vision".
    public var engineName: String { "Apple Vision" }

    /// A recogniser; it holds no state.
    public init() {}

    /// Recognises the text in the image file at `image` in the `languages`
    /// Vision supports (others are skipped; when none is supported the
    /// request fails with the list Vision offers).
    public func recognizeText(in image: URL, languages: [String]) async throws -> ObserverCore.RecognizedText {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let chosen = Self.supported(languages, by: request.supportedRecognitionLanguages)
        guard !chosen.isEmpty else {
            let offered = request.supportedRecognitionLanguages.map(\.maximalIdentifier).joined(separator: ", ")
            throw ObserverError.invalidValue(
                "text recognition supports none of \(languages.joined(separator: ", ")); it supports \(offered)")
        }
        request.recognitionLanguages = chosen
        let observations = try await request.perform(on: image)
        return ObserverCore.RecognizedText(
            lines: observations.compactMap { observation in
                guard let best = observation.topCandidates(1).first else { return nil }
                let box = observation.boundingBox
                // Vision's normalised rectangles have their origin at the bottom left.
                return RecognizedLine(
                    text: best.string, confidence: Double(best.confidence),
                    box: RecognizedLine.Box(
                        x: box.origin.x, y: 1 - box.origin.y - box.height, width: box.width, height: box.height))
            })
    }

    /// The `wanted` languages (BCP 47 identifiers, in order) that `available`
    /// offers: the same language and region, or the same language when the
    /// region differs or is not given.
    static func supported(_ wanted: [String], by available: [Locale.Language]) -> [Locale.Language] {
        var chosen: [Locale.Language] = []
        for identifier in wanted {
            let language = Locale.Language(identifier: identifier)
            let match =
                available.first { $0.maximalIdentifier == language.maximalIdentifier }
                ?? available.first { $0.languageCode == language.languageCode }
            if let match, !chosen.contains(match) { chosen.append(match) }
        }
        return chosen
    }
}

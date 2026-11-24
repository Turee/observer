import Foundation

/// Settings for reading a saved image (`image` in `config.json`). Missing or
/// malformed fields decode with defaults.
public struct ImageConfig: Codable, Sendable, Equatable {
    /// The languages text recognition looks for, most likely first, as BCP 47
    /// identifiers (default Finnish, then English). Languages the recogniser
    /// does not support are skipped.
    public var recognitionLanguages: [String]
    /// The chat model reads the image with the recognised text as context (on
    /// by default). When false, `source.txt` is the recognised text as it is.
    public var modelReading: Bool

    /// Finnish, then English: meetings and threads are Finnish.
    public static let defaultRecognitionLanguages = ["fi-FI", "en-US"]

    /// The defaults: ``defaultRecognitionLanguages`` and model reading on.
    public init(recognitionLanguages: [String] = defaultRecognitionLanguages, modelReading: Bool = true) {
        self.recognitionLanguages = recognitionLanguages
        self.modelReading = modelReading
    }

    enum CodingKeys: String, CodingKey { case recognitionLanguages, modelReading }

    /// Decodes leniently: a missing, malformed or empty language list and a
    /// missing or malformed switch take their defaults.
    public init(from decoder: any Decoder) throws {
        let defaults = ImageConfig()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let languages = ((try? container.decodeIfPresent([String].self, forKey: .recognitionLanguages)) ?? nil)
            .map(Self.cleaned) ?? []
        recognitionLanguages = languages.isEmpty ? defaults.recognitionLanguages : languages
        modelReading = (try? container.decodeIfPresent(Bool.self, forKey: .modelReading)) ?? defaults.modelReading
    }

    /// Keys accepted by ``set(key:value:)``, without the `image.` prefix.
    public static let settableKeys = ["recognitionLanguages", "modelReading"]

    /// Sets one of ``settableKeys`` from text: the languages as a comma-separated
    /// list (`fi-FI,en-US`), the switch as true or false.
    public mutating func set(key: String, value: String) throws {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch key {
        case "recognitionLanguages":
            let languages = Self.cleaned(value.split(separator: ",").map(String.init))
            guard !languages.isEmpty else {
                throw ObserverError.invalidValue("image.recognitionLanguages needs at least one language, for example fi-FI,en-US")
            }
            recognitionLanguages = languages
        case "modelReading":
            switch value.lowercased() {
            case "true", "yes", "1": modelReading = true
            case "false", "no", "0": modelReading = false
            default: throw ObserverError.invalidValue("image.modelReading must be true or false")
            }
        default:
            throw ObserverError.invalidValue("unknown key image.\(key)")
        }
    }

    /// Problems with the values; empty when valid.
    func validate() -> [String] {
        recognitionLanguages.isEmpty ? ["image.recognitionLanguages is empty"] : []
    }

    private static func cleaned(_ languages: [String]) -> [String] {
        languages.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

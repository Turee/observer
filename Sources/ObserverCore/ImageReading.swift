import Foundation

/// One line of text found in an image.
public struct RecognizedLine: Codable, Sendable, Equatable {
    /// The text as recognised.
    public var text: String
    /// The recogniser's confidence, 0...1.
    public var confidence: Double
    /// Where the line is, as fractions of the image's width and height with
    /// the origin at the top left; nil when the recogniser does not say.
    public var box: Box?

    /// A rectangle in fractions of the image size, origin at the top left.
    public struct Box: Codable, Sendable, Equatable {
        /// Left edge, 0...1 from the left.
        public var x: Double
        /// Top edge, 0...1 from the top.
        public var y: Double
        /// Width, 0...1.
        public var width: Double
        /// Height, 0...1.
        public var height: Double

        /// A box from its top-left corner and size.
        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    /// A line with its confidence and, when known, its box.
    public init(text: String, confidence: Double = 1, box: Box? = nil) {
        self.text = text
        self.confidence = confidence
        self.box = box
    }
}

/// The text a recogniser found in an image, in the recogniser's order (which
/// may not be the reading order).
public struct RecognizedText: Sendable, Equatable {
    /// The lines found, with empty ones left out.
    public var lines: [RecognizedLine]

    /// The given lines without the empty ones.
    public init(lines: [RecognizedLine]) {
        self.lines = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// The lines, one per line.
    public var text: String { lines.map(\.text).joined(separator: "\n") }
    /// Whitespace-separated words in all lines.
    public var wordCount: Int { lines.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count } }
    /// True when no text was found.
    public var isEmpty: Bool { lines.isEmpty }
}

/// Finds the text in an image, on this machine. The Apple Vision
/// implementation is in ObserverVision.
public protocol TextRecognizing: Sendable {
    /// The recogniser's name for stage notes, for example "Apple Vision".
    var engineName: String { get }
    /// Recognises the text in the image file at `image`. `languages` are BCP 47
    /// identifiers, most likely first; ones the recogniser does not support
    /// are skipped. An image without text gives an empty result, not an error.
    func recognizeText(in image: URL, languages: [String]) async throws -> RecognizedText
}

/// What the chat model gets to turn an image into a text record.
public struct ImageReadingRequest: Sendable, Equatable {
    /// The image file (the session's `source.png`); the reader may send a
    /// smaller copy, never the file's path.
    public var image: URL
    /// The text recognised in the image; empty when none was found.
    public var recognizedText: String
    /// The user's note about the image; nil when none was given.
    public var note: String?
    /// The system prompt (``PromptLibrary/Kind/image``).
    public var instructions: String
    /// The user message's text part: the note and the recognised text, each
    /// in its own delimited block. The image follows it.
    public var prompt: String

    /// A request with its prompts as given.
    public init(image: URL, recognizedText: String, note: String?, instructions: String, prompt: String) {
        self.image = image
        self.recognizedText = recognizedText
        self.note = note
        self.instructions = instructions
        self.prompt = prompt
    }

    /// A request with the prompts rendered from `prompts`: the note goes into
    /// `{{NOTE}}` and the recognised text into `{{OCR}}`. Text that would close
    /// either block early is defused, so neither can pose as the other.
    public init(image: URL, recognizedText: String, note: String?, prompts: PromptLibrary) {
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let given = (note?.isEmpty ?? true) ? nil : note
        let ocr = recognizedText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(
            image: image, recognizedText: recognizedText, note: given, instructions: prompts.system(.image),
            prompt: prompts.user(
                .image,
                [
                    "NOTE": given.map { Self.defuse($0) } ?? "(no note)",
                    "OCR": ocr.isEmpty ? "(no text was recognised)" : Self.defuse(ocr),
                ]))
    }

    /// Breaks the prompt's block tags (`<note>`, `</ocr>`, ...) inside untrusted text.
    static func defuse(_ text: String) -> String {
        var text = text
        for tag in ["note", "ocr"] {
            for form in ["<\(tag)>", "</\(tag)>"] {
                text = text.replacingOccurrences(of: form, with: form.replacingOccurrences(of: "<", with: "‹"), options: .caseInsensitive)
            }
        }
        return text
    }
}

/// The text record a chat model made of an image.
public struct ImageRecord: Sendable, Equatable {
    /// The record: the image's text in reading order, with what is not text described.
    public var text: String
    /// The model that read the image.
    public var model: String
    /// Prompt tokens, when the server reports them.
    public var promptTokens: Int?
    /// Completion tokens, when the server reports them.
    public var completionTokens: Int?
    /// Seconds the request took.
    public var wallSeconds: Double

    /// A record with its usage figures.
    public init(text: String, model: String, promptTokens: Int? = nil, completionTokens: Int? = nil, wallSeconds: Double = 0) {
        self.text = text
        self.model = model
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.wallSeconds = wallSeconds
    }
}

/// Turns an image into a text record with a chat model that accepts images.
/// The OpenAI-compatible implementation is in ObserverOpenAI.
public protocol ImageReading: Sendable {
    /// The model's name, for stage notes and error messages.
    var modelName: String { get }
    /// Sends the image and the prompts to the model and returns its record.
    /// Throws when the model cannot be reached, refuses the image or answers
    /// with nothing.
    func read(_ request: ImageReadingRequest) async throws -> ImageRecord
}

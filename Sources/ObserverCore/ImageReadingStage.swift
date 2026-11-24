import Foundation

/// The `transcribed` stage of a text session saved from an image
/// (``SessionImage``): it turns `source.png` into the session's `source.txt`,
/// which the later stages summarise and ingest as they do a pasted thread.
///
/// 1. Text recognition (``PipelineServices/textRecognizer``, on this machine)
///    reads the full-size image in `config.image.recognitionLanguages`; the
///    lines go to `source-ocr.txt`. Its spelling is exact, its line order may
///    not be.
/// 2. With `config.image.modelReading` (the default), the chat model
///    (``PipelineServices/imageReader``) gets the image, the recognised text
///    and the user's note (`source-note.txt`) and writes the record: the words
///    as recognised, in reading order, messages attributed to their authors,
///    and what is not text described. No recognised text is not an error: the
///    model then reads the image alone (and a warning says so). A model that
///    fails or refuses the image fails the stage with its name and the reason;
///    the recognised text is never used in its place.
/// 3. Without model reading, `source.txt` is the recognised text, and an image
///    without text fails the stage.
///
/// The stage note says how many words were recognised and which model read
/// the image. `--from transcribed` reads the image again.
struct ImageReadingStage {
    let pipeline: Pipeline

    /// Why the image could not be read; the stage fails with ``description``.
    struct Failure: Error, CustomStringConvertible, LocalizedError {
        var description: String
        var errorDescription: String? { description }
    }

    func run(
        meta: SessionMeta, directory: URL, report: @escaping @Sendable (Double?, String) -> Void,
        warn: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> String {
        let services = pipeline.services
        let config = pipeline.config.image
        let image = directory.appending(path: SessionImage.fileName)
        guard let recognizer = services.textRecognizer else {
            throw Failure(description: "no text recognizer is configured, so the image cannot be read")
        }
        report(0, "recognising text with \(recognizer.engineName)")
        let recognized: RecognizedText
        do {
            recognized = try await recognizer.recognizeText(in: image, languages: config.recognitionLanguages)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure(description: "text recognition (\(recognizer.engineName)) failed: \(Pipeline.describe(error))")
        }
        try writeAtomically(
            Data((recognized.isEmpty ? "" : recognized.text + "\n").utf8),
            to: directory.appending(path: SessionImage.recognizedTextFileName))
        let words = "\(recognized.wordCount) word(s) recognised by \(recognizer.engineName)"

        guard config.modelReading else {
            guard !recognized.isEmpty else {
                throw Failure(description: "no text was recognised in the image, and image.modelReading is false: nothing to save")
            }
            try writeSource(recognized.text, in: directory)
            return "\(words); model reading off: \(Pipeline.sourceFileName) is the recognised text"
        }
        guard let reader = services.imageReader else {
            throw Failure(description: "no chat model is configured to read the image (image.modelReading is true)")
        }
        if recognized.isEmpty { warn("no text was recognised in the image: \(reader.modelName) reads the image alone") }
        report(0.3, (recognized.isEmpty ? "" : "\(words); ") + "reading the image with \(reader.modelName)")
        let request = ImageReadingRequest(
            image: image, recognizedText: recognized.text, note: SessionImage.note(in: directory),
            prompts: try services.prompts())
        let record: ImageRecord
        do {
            record = try await reader.read(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure(description: "the chat model \(reader.modelName) could not read the image: \(Pipeline.describe(error))")
        }
        let text = Self.unfenced(record.text)
        guard !text.isEmpty else {
            throw Failure(description: "the chat model \(record.model) returned no text for the image")
        }
        try writeSource(text, in: directory)
        var usage: [String] = []
        if let prompt = record.promptTokens, let completion = record.completionTokens {
            usage.append("\(prompt)+\(completion) tokens")
        }
        usage.append(String(format: "%.1f s", record.wallSeconds))
        return "\(words); read by \(record.model) (\(usage.joined(separator: ", ")))"
    }

    private func writeSource(_ text: String, in directory: URL) throws {
        try writeAtomically(
            Data((text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n").utf8),
            to: directory.appending(path: Pipeline.sourceFileName))
    }

    /// `text` trimmed, without a code fence wrapped around all of it.
    static func unfenced(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```"), trimmed.hasSuffix("```"), trimmed.count > 6 else { return trimmed }
        var lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 2 else { return trimmed }
        lines.removeFirst()
        lines.removeLast()
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

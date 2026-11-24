import Foundation

/// One recognised stretch of speech, in seconds from the start of the audio sent.
public struct STTSegment: Codable, Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

/// Turns an audio file into timed text. The HTTP implementation for OpenAI-compatible servers is in ObserverOpenAI.
public protocol SpeechTranscribing: Sendable {
    /// Transcribes `file`; `durationSeconds` is the audio length (used for the
    /// timeout and for servers that return text without segments).
    func transcribe(file: URL, durationSeconds: Double) async throws -> [STTSegment]
}

/// Request bodies an HTTP transcriber stages inside the session directory,
/// next to the audio it sends.
package enum SpeechUploads {
    /// Name prefix of the staged request bodies (removed after each request;
    /// ``removeStale(in:)`` clears any a crash left behind).
    package static let filePrefix = ".stt-upload-"

    /// Removes request bodies left in `directory` by an interrupted run.
    package static func removeStale(in directory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(filePrefix) {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }
}

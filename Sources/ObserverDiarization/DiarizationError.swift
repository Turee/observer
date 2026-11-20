import Foundation

/// Errors raised by this module.
public enum DiarizationError: Error, Equatable, LocalizedError {
    /// The listed model files are not in the model directory.
    case modelsMissing([String])
    /// The audio file could not be read.
    case unreadableAudio(String)

    public var errorDescription: String? {
        switch self {
        case .modelsMissing(let files):
            "Diarization models missing (\(files.joined(separator: ", "))); install them with `observer speakers models --download`"
        case .unreadableAudio(let reason):
            "Cannot read audio: \(reason)"
        }
    }
}

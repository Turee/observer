import Foundation

/// One stretch of speech attributed to a single speaker.
public struct SpeakerTurn: Sendable, Codable, Equatable {
    /// Start time in seconds from the beginning of the recording.
    public var start: Double
    /// End time in seconds from the beginning of the recording.
    public var end: Double
    /// Zero-based speaker index, numbered in order of first appearance.
    /// Display it as `"Puhuja \(speaker + 1)"`.
    public var speaker: Int

    /// Creates a turn.
    public init(start: Double, end: Double, speaker: Int) {
        self.start = start
        self.end = end
        self.speaker = speaker
    }

    /// `end - start`, in seconds.
    public var duration: Double { end - start }
}

/// A speaker found in one recording.
public struct DiarizedSpeaker: Sendable, Codable, Equatable {
    /// Zero-based index, matching ``SpeakerTurn/speaker``.
    public var index: Int
    /// Speaker embedding (FluidAudio's WeSpeaker cluster centroid, 256 values).
    /// Compare embeddings with ``VoicePrintMath/cosineSimilarity(_:_:)``.
    public var embedding: [Float]
    /// Total seconds attributed to this speaker.
    public var speechSeconds: Double

    /// Creates a speaker record.
    public init(index: Int, embedding: [Float], speechSeconds: Double) {
        self.index = index
        self.embedding = embedding
        self.speechSeconds = speechSeconds
    }

    /// The Finnish display label, `"Puhuja N"` with N starting at 1.
    public var label: String { Self.label(index) }

    /// `"Puhuja N"` for zero-based speaker `index`.
    public static func label(_ index: Int) -> String { "Puhuja \(index + 1)" }
}

/// The result of diarizing one recording.
public struct DiarizationOutput: Sendable, Codable, Equatable {
    /// Non-overlapping turns sorted by start time.
    public var turns: [SpeakerTurn]
    /// One entry per speaker index that appears in ``turns``, sorted by index.
    public var speakers: [DiarizedSpeaker]
    /// Wall-clock seconds spent diarizing (excluding model loading).
    public var processingSeconds: Double

    /// Creates an output value.
    public init(turns: [SpeakerTurn], speakers: [DiarizedSpeaker], processingSeconds: Double) {
        self.turns = turns
        self.speakers = speakers
        self.processingSeconds = processingSeconds
    }
}

/// Splits one audio file into speaker turns, on this machine.
///
/// ObserverCore only defines the contract; the FluidAudio implementation is
/// `LocalSpeakerDiarizer` in the ObserverDiarization module, and tests use fakes.
/// Implementations must not use the network except to fetch missing models.
public protocol SpeakerDiarizing: Sendable {
    /// A short description of the engine and model, stored in `diarization.json`.
    var engineName: String { get }

    /// Diarizes `wavURL` (any format Core Audio reads). Silence yields no turns.
    func diarize(wavURL: URL) async throws -> DiarizationOutput
}

import Foundation

/// The contents of `diarization.json` in a meeting's session directory: what
/// speaker diarization found on the system-audio track, how each speaker is
/// labelled, and how well each matched the profile's voice prints.
///
/// Times are seconds in track-file time (from the first frame of `system.wav`).
public struct DiarizationRecord: Codable, Sendable, Equatable {
    public static let fileName = "diarization.json"
    public static let currentVersion = 1

    public enum Status: String, Codable, Sendable {
        /// Two or more speakers: the track was transcribed range by range.
        case diarized
        /// One speaker: the track was transcribed whole, labelled with the
        /// speaker's label ("Muut" unless a voice print matched or it was named).
        case singleSpeaker
        /// No speech found: the track was transcribed whole.
        case noSpeech
        /// Diarization failed (see ``DiarizationRecord/warning``): the track was transcribed whole as "Muut".
        case failed
    }

    /// Where a speaker's current label came from.
    public enum LabelSource: String, Codable, Sendable {
        /// "Puhuja N" (or "Muut" for a single speaker).
        case generic
        /// A voice print of the session's profile matched automatically.
        case voicePrint
        /// The user named the speaker (`observer speakers name`).
        case user
    }

    /// The similarity between one speaker and one voice print.
    public struct Score: Codable, Sendable, Equatable {
        public var printID: UUID
        public var name: String
        public var similarity: Double

        public init(printID: UUID, name: String, similarity: Double) {
            self.printID = printID
            self.name = name
            self.similarity = similarity
        }
    }

    public struct Speaker: Codable, Sendable, Equatable {
        /// Zero-based index; ``SpeakerTurn/speaker`` and ``TranscriptionRange/speaker`` refer to it.
        public var index: Int
        /// The label used in the transcript and page.
        public var label: String
        public var labelSource: LabelSource
        public var speechSeconds: Double
        /// The speaker's embedding (unit length not guaranteed); compare with ``VoicePrintMath``.
        public var embedding: [Float]
        /// The voice print this speaker was matched to automatically, if any.
        public var match: Score?
        /// The best voice-print similarities (at most three), whether or not they reached the threshold.
        public var scores: [Score]
        /// The voice print enrolled or reinforced from this speaker when the user named it.
        public var enrolledPrintID: UUID?

        public init(
            index: Int, label: String, labelSource: LabelSource = .generic, speechSeconds: Double,
            embedding: [Float], match: Score? = nil, scores: [Score] = [], enrolledPrintID: UUID? = nil
        ) {
            self.index = index
            self.label = label
            self.labelSource = labelSource
            self.speechSeconds = speechSeconds
            self.embedding = embedding
            self.match = match
            self.scores = scores
            self.enrolledPrintID = enrolledPrintID
        }
    }

    public var version: Int
    public var sessionID: SessionID
    /// The diarized track (always `system`).
    public var track: TrackRole
    public var status: Status
    /// Why the plain path was used, for ``Status/failed``, ``Status/singleSpeaker`` and ``Status/noSpeech``.
    public var warning: String?
    public var engine: String
    public var createdAt: Date
    public var audioSeconds: Double
    public var processingSeconds: Double
    public var turns: [SpeakerTurn]
    /// The speech-to-text ranges planned from ``turns`` (used only for ``Status/diarized``).
    public var ranges: [TranscriptionRange]
    public var speakers: [Speaker]

    public init(
        sessionID: SessionID, track: TrackRole = .system, status: Status, warning: String? = nil, engine: String,
        createdAt: Date = Date(), audioSeconds: Double, processingSeconds: Double, turns: [SpeakerTurn] = [],
        ranges: [TranscriptionRange] = [], speakers: [Speaker] = []
    ) {
        version = Self.currentVersion
        self.sessionID = sessionID
        self.track = track
        self.status = status
        self.warning = warning
        self.engine = engine
        self.createdAt = createdAt
        self.audioSeconds = audioSeconds
        self.processingSeconds = processingSeconds
        self.turns = turns
        self.ranges = ranges
        self.speakers = speakers
    }

    /// The speaker with `index`, if present.
    public func speaker(_ index: Int) -> Speaker? { speakers.first { $0.index == index } }

    /// The label transcription uses for speaker `index`.
    public func label(of index: Int) -> String { speaker(index)?.label ?? DiarizedSpeaker.label(index) }

    /// The speaker ranges to transcribe for ``Status/diarized``; nil otherwise
    /// (the track is then transcribed whole).
    public var speakerRanges: SpeakerRanges? {
        guard status == .diarized else { return nil }
        return SpeakerRanges(tracks: [
            track: ranges.map { SpeakerRange(start: $0.start, end: $0.end, speaker: label(of: $0.speaker)) }
        ])
    }

    /// The label for transcribing the whole track (single speaker); nil otherwise.
    public var wholeTrackLabel: String? {
        status == .singleSpeaker ? speakers.first?.label : nil
    }

    /// The speaker a transcript segment of this track starting at `trackTime`
    /// (seconds in file time) belongs to: the range containing it, else the
    /// nearest range. A single speaker owns every segment.
    public func speakerIndex(atTrackTime trackTime: Double) -> Int? {
        switch status {
        case .singleSpeaker: return speakers.first?.index
        case .noSpeech, .failed: return nil
        case .diarized:
            let tolerance = 0.05
            if let range = ranges.first(where: { $0.start - tolerance <= trackTime && trackTime <= $0.end + tolerance }) {
                return range.speaker
            }
            return ranges.min {
                Self.distance(trackTime, $0) < Self.distance(trackTime, $1)
            }?.speaker
        }
    }

    private static func distance(_ time: Double, _ range: TranscriptionRange) -> Double {
        time < range.start ? range.start - time : max(0, time - range.end)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    /// Loads `diarization.json` from a session directory; nil when there is none.
    public static func load(from directory: URL) throws -> DiarizationRecord? {
        let url = directory.appending(path: fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(DiarizationRecord.self, from: data)
        } catch {
            throw ObserverError.invalidValue("\(url.path) is invalid: \(error)")
        }
    }

    /// Writes `diarization.json` atomically.
    public func write(to directory: URL) throws {
        try writeAtomically(try Self.encoder.encode(self), to: directory.appending(path: Self.fileName))
    }
}

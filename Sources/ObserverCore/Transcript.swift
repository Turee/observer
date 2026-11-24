import Foundation

/// One line of a meeting transcript, on the session timeline (seconds from `meta.startedAt`).
public struct TranscriptSegment: Codable, Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var speaker: String
    /// The audio track the text came from.
    public var track: TrackRole
    public var text: String

    public init(start: Double, end: Double, speaker: String, track: TrackRole, text: String) {
        self.start = start
        self.end = end
        self.speaker = speaker
        self.track = track
        self.text = text
    }
}

/// A microphone segment removed (or trimmed) by echo suppression, kept for debugging.
public struct DroppedSegment: Codable, Sendable, Equatable {
    public enum Reason: String, Codable, Sendable {
        /// The whole segment repeats overlapping system-track speech.
        case echo
        /// Part of the segment was echo; the rest was kept as `keptText`.
        case partialEcho
    }

    public var segment: TranscriptSegment
    public var reason: Reason
    /// Fraction of the segment's words found in the overlapping system text (0...1).
    public var matchFraction: Double
    /// The overlapping system-track text the segment was compared with.
    public var systemText: String
    /// For `partialEcho`: the text that stayed in the transcript.
    public var keptText: String?
}

/// How one track was transcribed.
public struct TrackTranscription: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable {
        /// The whole file in one request.
        case whole
        /// Caller-supplied speaker ranges, one request per range.
        case slices
    }

    public var role: TrackRole
    public var mode: Mode
    public var requests: Int
    public var segments: Int
    public var audioSeconds: Double
    public var wallSeconds: Double
}

/// The contents of `transcript.json`: interleaved segments plus what echo suppression removed.
public struct Transcript: Codable, Sendable, Equatable {
    public static let fileName = "transcript.json"
    public static let markdownFileName = "transcript.md"
    public static let currentVersion = 1

    public var version: Int
    public var sessionID: SessionID
    public var segments: [TranscriptSegment]
    public var dropped: [DroppedSegment]
    public var tracks: [TrackTranscription]

    public init(
        sessionID: SessionID, segments: [TranscriptSegment], dropped: [DroppedSegment] = [],
        tracks: [TrackTranscription] = []
    ) {
        version = Self.currentVersion
        self.sessionID = sessionID
        self.segments = segments
        self.dropped = dropped
        self.tracks = tracks
    }

    public var wordCount: Int { segments.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count } }

    /// gbrain's speaker-anchor format, one line per segment: `**Name** (HH:MM:SS): text`.
    public func markdown() -> String {
        segments.map { "**\(Self.anchorName($0.speaker))** (\(Self.clock($0.start))): \(Self.oneLine($0.text))" }
            .joined(separator: "\n") + (segments.isEmpty ? "" : "\n")
    }

    /// The summariser's input format, `[hh:mm:ss] Speaker: text`. Microphone
    /// segments spoken by `userDisplayName` are labelled `userLabel` ("Minä", the
    /// prompts' name for the user) whatever the display name is.
    public func promptText(userDisplayName: String, userLabel: String = "Minä") -> String {
        segments.map { segment in
            let speaker = segment.track == .mic && segment.speaker == userDisplayName ? userLabel : segment.speaker
            return "[\(Self.clock(segment.start))] \(speaker): \(Self.oneLine(segment.text))"
        }.joined(separator: "\n")
    }

    /// Distinct speaker names in order of first appearance.
    public var speakers: [String] {
        var seen = Set<String>()
        return segments.compactMap { seen.insert($0.speaker).inserted ? $0.speaker : nil }
    }

    /// Formats seconds as `HH:MM:SS` (rounded down).
    public static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    /// A speaker name safe for the anchor format: `*:()[]` removed, whitespace collapsed.
    public static func anchorName(_ name: String) -> String {
        let cleaned = String(name.unicodeScalars.filter { !"*:()[]".unicodeScalars.contains($0) })
        let collapsed = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.isEmpty ? "Puhuja" : collapsed
    }

    /// `text` on one line: line breaks become spaces, outer spaces are trimmed.
    package static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func load(from directory: URL) throws -> Transcript {
        let url = directory.appending(path: fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw ObserverError.notFound("\(url.path) does not exist")
        }
        return try JSONDecoder().decode(Transcript.self, from: data)
    }

    /// Writes `transcript.json` and `transcript.md` atomically into `directory`.
    public func write(to directory: URL) throws {
        try writeAtomically(try encoded(), to: directory.appending(path: Self.fileName))
        try writeAtomically(Data(markdown().utf8), to: directory.appending(path: Self.markdownFileName))
    }
}

import Foundation

/// A stretch of one track spoken by one speaker, in seconds from the start of
/// that track's WAV file (file time, not session time).
public struct SpeakerRange: Codable, Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var speaker: String

    public init(start: Double, end: Double, speaker: String) {
        self.start = start
        self.end = end
        self.speaker = speaker
    }
}

/// Speaker ranges for a session's tracks: the hand-off from speaker diarization
/// to transcription.
///
/// A diarization stage writes `speaker-ranges.json` into the session directory
/// (or passes the value to ``TranscriptAssembler`` directly). For each track
/// listed, transcription then cuts every range out of the WAV, transcribes it on
/// its own and labels its text with the range's speaker. Tracks not listed are
/// transcribed whole and labelled with the default speaker (the user's display
/// name for the microphone, "Muut" for system audio).
///
/// File format: `{"tracks": {"system": [{"start": 0.0, "end": 4.2, "speaker": "Aino"}, ...], "mic": [...]}}`.
public struct SpeakerRanges: Codable, Sendable, Equatable {
    public static let fileName = "speaker-ranges.json"

    public var tracks: [TrackRole: [SpeakerRange]]

    public init(tracks: [TrackRole: [SpeakerRange]] = [:]) { self.tracks = tracks }

    public subscript(role: TrackRole) -> [SpeakerRange]? {
        get { tracks[role] }
        set { tracks[role] = newValue }
    }

    enum CodingKeys: String, CodingKey { case tracks }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decodeIfPresent([String: [SpeakerRange]].self, forKey: .tracks) ?? [:]
        var tracks: [TrackRole: [SpeakerRange]] = [:]
        for (key, ranges) in raw {
            guard let role = TrackRole(rawValue: key) else {
                throw ObserverError.invalidValue("\(Self.fileName): unknown track \(key)")
            }
            tracks[role] = ranges
        }
        self.tracks = tracks
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Dictionary(uniqueKeysWithValues: tracks.map { ($0.key.rawValue, $0.value) }), forKey: .tracks)
    }

    /// Loads `speaker-ranges.json` from a session directory; nil when the file does not exist.
    public static func load(from directory: URL) throws -> SpeakerRanges? {
        let url = directory.appending(path: fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        do {
            return try JSONDecoder().decode(SpeakerRanges.self, from: data)
        } catch {
            throw ObserverError.invalidValue("\(url.path) is invalid: \(error)")
        }
    }

    public func write(to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writeAtomically(try encoder.encode(self), to: directory.appending(path: Self.fileName))
    }

    /// Cleans ranges for transcription: clamps them to `0...duration`, drops
    /// ranges without a speaker, sorts them by start, merges neighbours of the
    /// same speaker separated by at most `mergeGap` seconds (fewer, longer
    /// requests transcribe better) as long as the merged range stays within
    /// `maximumMergedLength` (the speech-to-text request limit, so the pieces a
    /// long turn was split into stay apart) and finally drops ranges shorter
    /// than `minimumLength`.
    public static func normalised(
        _ ranges: [SpeakerRange], duration: Double, minimumLength: Double = 0.3, mergeGap: Double = 0.5,
        maximumMergedLength: Double = 28.0
    ) -> [SpeakerRange] {
        let cleaned =
            ranges
            .map { range -> SpeakerRange in
                var copy = range
                copy.start = max(0, min(duration, range.start))
                copy.end = max(copy.start, min(duration, range.end))
                copy.speaker = range.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
                return copy
            }
            .filter { $0.end > $0.start && !$0.speaker.isEmpty }
            .sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        var merged: [SpeakerRange] = []
        for range in cleaned {
            if let last = merged.last, last.speaker == range.speaker, range.start - last.end <= mergeGap,
                max(last.end, range.end) - last.start <= maximumMergedLength
            {
                merged[merged.count - 1].end = max(last.end, range.end)
            } else {
                merged.append(range)
            }
        }
        return merged.filter { $0.end - $0.start >= minimumLength }
    }
}

import Foundation

/// A slice of the recording to send to speech-to-text as one request.
public struct TranscriptionRange: Sendable, Codable, Equatable {
    /// Start time in seconds.
    public var start: Double
    /// End time in seconds.
    public var end: Double
    /// Zero-based speaker index (see ``SpeakerTurn/speaker``).
    public var speaker: Int

    /// Creates a range.
    public init(start: Double, end: Double, speaker: Int) {
        self.start = start
        self.end = end
        self.speaker = speaker
    }

    /// `end - start`, in seconds.
    public var duration: Double { end - start }
}

/// Rules for ``TranscriptionRangePlanner``.
public struct TranscriptionRangeRules: Sendable, Equatable {
    /// Same-speaker turns separated by at most this many seconds are merged.
    public var mergeGap: Double = 1.0
    /// No range is longer than this. The speech-to-text server's own limit is 28 s.
    public var maxDuration: Double = 28.0
    /// Ranges shorter than this (after merging) are dropped: speech-to-text
    /// tends to hallucinate on fragments this short.
    public var minDuration: Double = 0.5
    /// Seconds added before and after each range, without overlapping its
    /// neighbours, so word onsets and endings are not clipped.
    public var padding: Double = 0.15

    /// Creates the default rules.
    public init() {}
}

/// Turns diarized speaker turns into speech-to-text request ranges.
public enum TranscriptionRangePlanner {
    /// Plans ranges from `turns`, in four steps:
    /// 1. merge consecutive same-speaker turns separated by at most ``TranscriptionRangeRules/mergeGap``;
    /// 2. split any merged group longer than ``TranscriptionRangeRules/maxDuration``
    ///    at the latest pause between its turns that keeps the piece within the
    ///    limit (a single turn longer than the limit is cut into equal pieces);
    /// 3. drop pieces shorter than ``TranscriptionRangeRules/minDuration``;
    /// 4. pad each piece, never past the neighbouring ranges, 0, or `audioDuration`.
    public static func ranges(
        from turns: [SpeakerTurn],
        rules: TranscriptionRangeRules = TranscriptionRangeRules(),
        audioDuration: Double? = nil
    ) -> [TranscriptionRange] {
        let groups = mergeGroups(turns.filter { $0.end > $0.start }.sorted { $0.start < $1.start }, gap: rules.mergeGap)
        let pieces = groups.flatMap { split($0, maxDuration: rules.maxDuration) }
            .filter { $0.duration >= rules.minDuration }
        return pad(pieces, by: rules.padding, maxDuration: rules.maxDuration, audioDuration: audioDuration)
    }

    private static func mergeGroups(_ turns: [SpeakerTurn], gap: Double) -> [[SpeakerTurn]] {
        var groups: [[SpeakerTurn]] = []
        for turn in turns {
            if let last = groups.last?.last, last.speaker == turn.speaker, turn.start - last.end <= gap {
                groups[groups.count - 1].append(turn)
            } else {
                groups.append([turn])
            }
        }
        return groups
    }

    private static func split(_ group: [SpeakerTurn], maxDuration: Double) -> [TranscriptionRange] {
        guard let first = group.first else { return [] }
        var result: [TranscriptionRange] = []
        var pieceStart = first.start
        var pieceEnd = first.start
        for turn in group {
            if turn.end - pieceStart > maxDuration, pieceEnd > pieceStart {
                result.append(TranscriptionRange(start: pieceStart, end: pieceEnd, speaker: first.speaker))
                pieceStart = turn.start
            }
            pieceEnd = turn.end
            if pieceEnd - pieceStart > maxDuration {
                let count = Int((pieceEnd - pieceStart) / maxDuration) + 1
                let step = (pieceEnd - pieceStart) / Double(count)
                for index in 0..<(count - 1) {
                    let start = pieceStart + Double(index) * step
                    result.append(TranscriptionRange(start: start, end: start + step, speaker: first.speaker))
                }
                pieceStart += Double(count - 1) * step
            }
        }
        result.append(TranscriptionRange(start: pieceStart, end: pieceEnd, speaker: first.speaker))
        return result
    }

    private static func pad(
        _ ranges: [TranscriptionRange], by padding: Double, maxDuration: Double, audioDuration: Double?
    ) -> [TranscriptionRange] {
        guard padding > 0 else { return ranges }
        var padded = ranges
        for index in padded.indices {
            let original = ranges[index]
            // Neighbours share the gap between them at its midpoint, so padded ranges never overlap.
            let lowerLimit = index > 0 ? max(ranges[index - 1].end, (ranges[index - 1].end + original.start) / 2) : 0
            let upperLimit =
                index + 1 < ranges.count
                ? min(ranges[index + 1].start, (original.end + ranges[index + 1].start) / 2)
                : (audioDuration ?? .infinity)
            let room = max(0, maxDuration - original.duration) / 2
            let pad = min(padding, room)
            padded[index].start = min(original.start, max(lowerLimit, original.start - pad, 0))
            padded[index].end = max(original.end, min(upperLimit, original.end + pad))
        }
        return padded
    }
}

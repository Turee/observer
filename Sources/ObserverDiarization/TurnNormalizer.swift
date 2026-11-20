import Foundation
import ObserverCore

/// A segment as FluidAudio returns it, before renumbering.
struct RawSegment: Equatable {
    var id: String
    var start: Double
    var end: Double
}

/// Turns FluidAudio's string-keyed segments into numbered, sorted,
/// non-overlapping turns with per-speaker totals.
enum TurnNormalizer {
    /// - Parameter minSpeakerSeconds: clusters with less speech are folded into
    ///   the cluster with the most similar embedding (when one exists).
    static func normalize(
        segments: [RawSegment], embeddings: [String: [Float]], minSpeakerSeconds: Double = 0
    ) -> DiarizationOutput {
        let sorted = segments.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        let target = foldTargets(sorted, embeddings: embeddings, minSeconds: minSpeakerSeconds)
        var indexByID: [String: Int] = [:]
        var turns: [SpeakerTurn] = []
        for segment in sorted {
            let id = target[segment.id] ?? segment.id
            let start = max(segment.start, turns.last?.end ?? 0)
            guard segment.end > start else { continue }
            let index = indexByID[id] ?? indexByID.count
            indexByID[id] = index
            turns.append(SpeakerTurn(start: start, end: segment.end, speaker: index))
        }
        let speakers = indexByID.sorted { $0.value < $1.value }.map { id, index in
            DiarizedSpeaker(
                index: index,
                embedding: embeddings[id] ?? [],
                speechSeconds: turns.filter { $0.speaker == index }.reduce(0) { $0 + $1.duration }
            )
        }
        return DiarizationOutput(turns: turns, speakers: speakers, processingSeconds: 0)
    }

    /// Maps each too-small cluster id to the kept cluster id it should join.
    private static func foldTargets(
        _ segments: [RawSegment], embeddings: [String: [Float]], minSeconds: Double
    ) -> [String: String] {
        guard minSeconds > 0 else { return [:] }
        var seconds: [String: Double] = [:]
        for segment in segments { seconds[segment.id, default: 0] += segment.end - segment.start }
        let kept = seconds.filter { $0.value >= minSeconds }.keys
        guard !kept.isEmpty else { return [:] }
        var targets: [String: String] = [:]
        for (id, total) in seconds where total < minSeconds {
            let embedding = embeddings[id] ?? []
            let best = kept.max { lhs, rhs in
                VoicePrintMath.cosineSimilarity(embedding, embeddings[lhs] ?? [])
                    < VoicePrintMath.cosineSimilarity(embedding, embeddings[rhs] ?? [])
            }
            targets[id] = best
        }
        return targets
    }
}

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
    /// - Parameters:
    ///   - minSpeakerSeconds: clusters with less speech are folded into the
    ///     cluster with the most similar embedding (when one exists).
    ///   - mergeSimilarity: clusters whose embeddings have at least this cosine
    ///     similarity are one speaker and are merged; nil keeps every cluster.
    static func normalize(
        segments: [RawSegment], embeddings: [String: [Float]], minSpeakerSeconds: Double = 0,
        mergeSimilarity: Double? = nil
    ) -> DiarizationOutput {
        let sorted = segments.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var target = foldTargets(sorted, embeddings: embeddings, minSeconds: minSpeakerSeconds)
        var embeddings = embeddings
        if let mergeSimilarity {
            mergeSimilar(sorted, targets: &target, embeddings: &embeddings, similarity: mergeSimilarity)
        }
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

    /// Merges the pair of clusters with the most similar embeddings until no
    /// pair reaches `similarity`. The cluster with more speech keeps its id; its
    /// embedding becomes the mean of the two, weighted by seconds of speech.
    /// VBx with a high Fa splits one voice into several clusters (the same
    /// person at 0.81-0.99 in a real meeting, different people at 0.75 or less).
    private static func mergeSimilar(
        _ segments: [RawSegment], targets: inout [String: String], embeddings: inout [String: [Float]],
        similarity: Double
    ) {
        var seconds: [String: Double] = [:]
        for segment in segments { seconds[targets[segment.id] ?? segment.id, default: 0] += segment.end - segment.start }
        var ids = seconds.keys.filter { !(embeddings[$0] ?? []).isEmpty }.sorted()
        while ids.count > 1 {
            var best: (lhs: String, rhs: String, value: Double)?
            for (offset, lhs) in ids.enumerated() {
                for rhs in ids[(offset + 1)...] {
                    let value = Double(VoicePrintMath.cosineSimilarity(embeddings[lhs] ?? [], embeddings[rhs] ?? []))
                    if value > (best?.value ?? -2) { best = (lhs, rhs, value) }
                }
            }
            guard let best, best.value >= similarity else { return }
            let lhsSeconds = seconds[best.lhs] ?? 0
            let rhsSeconds = seconds[best.rhs] ?? 0
            let (kept, gone) = lhsSeconds >= rhsSeconds ? (best.lhs, best.rhs) : (best.rhs, best.lhs)
            let keptEmbedding = embeddings[kept] ?? []
            let goneEmbedding = embeddings[gone] ?? []
            if keptEmbedding.count == goneEmbedding.count, lhsSeconds + rhsSeconds > 0 {
                let keptWeight = Float((seconds[kept] ?? 0) / (lhsSeconds + rhsSeconds))
                embeddings[kept] = zip(keptEmbedding, goneEmbedding).map { $0 * keptWeight + $1 * (1 - keptWeight) }
            }
            seconds[kept] = lhsSeconds + rhsSeconds
            seconds[gone] = nil
            for (id, destination) in targets where destination == gone { targets[id] = kept }
            targets[gone] = kept
            ids.removeAll { $0 == gone }
        }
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

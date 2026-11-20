import Foundation

/// Assigns voice-print names to a record's speakers.
enum VoicePrintMatcher {
    /// Recomputes ``DiarizationRecord/Speaker/scores``, ``DiarizationRecord/Speaker/match``
    /// and the label of every speaker the user has not named.
    ///
    /// Matching is one-to-one and greedy by similarity: a print already used by
    /// a user-named speaker, or by a more similar speaker, is not reused. Only
    /// speakers with at least `minimumSeconds` of speech are matched. Unmatched
    /// speakers get `genericLabel(index)`.
    static func apply(
        prints: [VoicePrint], to record: inout DiarizationRecord, threshold: Double, minimumSeconds: Double,
        genericLabel: (Int) -> String
    ) {
        var usedPrints = Set(record.speakers.filter { $0.labelSource == .user }.compactMap(\.enrolledPrintID))
        var candidates: [(speaker: Int, score: DiarizationRecord.Score)] = []
        for position in record.speakers.indices {
            let speaker = record.speakers[position]
            let scores = prints.map {
                DiarizationRecord.Score(
                    printID: $0.id, name: $0.name, similarity: VoicePrintMath.cosineSimilarity($0.embedding, speaker.embedding))
            }.sorted { $0.similarity > $1.similarity }
            record.speakers[position].scores = Array(scores.prefix(3))
            guard speaker.labelSource != .user else { continue }
            record.speakers[position].match = nil
            record.speakers[position].label = genericLabel(speaker.index)
            record.speakers[position].labelSource = .generic
            guard speaker.speechSeconds >= minimumSeconds else { continue }
            candidates += scores.filter { $0.similarity >= threshold }.map { (position, $0) }
        }
        var matchedSpeakers = Set<Int>()
        for candidate in candidates.sorted(by: { $0.score.similarity > $1.score.similarity })
        where !matchedSpeakers.contains(candidate.speaker) && !usedPrints.contains(candidate.score.printID) {
            matchedSpeakers.insert(candidate.speaker)
            usedPrints.insert(candidate.score.printID)
            record.speakers[candidate.speaker].match = candidate.score
            record.speakers[candidate.speaker].label = candidate.score.name
            record.speakers[candidate.speaker].labelSource = .voicePrint
        }
    }
}

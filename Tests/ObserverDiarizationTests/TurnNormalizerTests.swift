import Testing

@testable import ObserverDiarization
import ObserverCore

@Suite struct TurnNormalizerTests {
    @Test func numbersSpeakersByFirstAppearanceAndSortsTurns() {
        let output = TurnNormalizer.normalize(
            segments: [
                RawSegment(id: "S7", start: 5, end: 8),
                RawSegment(id: "S2", start: 0, end: 4),
                RawSegment(id: "S7", start: 9, end: 10),
            ],
            embeddings: ["S7": [1, 0], "S2": [0, 1]]
        )
        #expect(output.turns == [
            SpeakerTurn(start: 0, end: 4, speaker: 0),
            SpeakerTurn(start: 5, end: 8, speaker: 1),
            SpeakerTurn(start: 9, end: 10, speaker: 1),
        ])
        #expect(output.speakers.map(\.embedding) == [[0, 1], [1, 0]])
        #expect(output.speakers.map(\.speechSeconds) == [4, 4])
        #expect(output.speakers.map(\.label) == ["Puhuja 1", "Puhuja 2"])
    }

    @Test func trimsOverlapsSoTurnsNeverOverlap() {
        let output = TurnNormalizer.normalize(
            segments: [RawSegment(id: "A", start: 0, end: 5), RawSegment(id: "B", start: 4, end: 7)],
            embeddings: [:]
        )
        #expect(output.turns == [SpeakerTurn(start: 0, end: 5, speaker: 0), SpeakerTurn(start: 5, end: 7, speaker: 1)])
    }

    @Test func dropsSegmentsFullyInsideAnEarlierTurnWithoutCreatingASpeaker() {
        let output = TurnNormalizer.normalize(
            segments: [RawSegment(id: "A", start: 0, end: 5), RawSegment(id: "B", start: 1, end: 2)],
            embeddings: [:]
        )
        #expect(output.speakers.count == 1)
    }

    @Test func foldsTinyClustersIntoTheMostSimilarSpeaker() {
        let output = TurnNormalizer.normalize(
            segments: [
                RawSegment(id: "A", start: 0, end: 20),
                RawSegment(id: "B", start: 21, end: 40),
                RawSegment(id: "tiny", start: 41, end: 43),
            ],
            embeddings: ["A": [1, 0], "B": [0, 1], "tiny": [0.1, 0.9]],
            minSpeakerSeconds: 5
        )
        #expect(output.speakers.count == 2)
        #expect(output.turns.last?.speaker == 1)
        #expect(output.speakers[1].speechSeconds == 21)
    }

    @Test func keepsEverythingWhenNoClusterIsLargeEnough() {
        let output = TurnNormalizer.normalize(
            segments: [RawSegment(id: "A", start: 0, end: 2), RawSegment(id: "B", start: 3, end: 4)],
            embeddings: [:],
            minSpeakerSeconds: 5
        )
        #expect(output.speakers.count == 2)
    }

    /// Real meeting on 2026-11-20: three remote speakers came out as six, because
    /// one voice was split into clusters that were 0.81 to 0.91 similar.
    @Test func mergesClustersOfTheSameVoice() {
        let segments = [
            RawSegment(id: "A1", start: 0, end: 30),
            RawSegment(id: "B", start: 30, end: 50),
            RawSegment(id: "A2", start: 50, end: 60),
            RawSegment(id: "A3", start: 60, end: 62),
        ]
        // A1 and A2 are 0.95 similar, B is 0.6 or less from both; A3 is tiny and closest to A2.
        let embeddings: [String: [Float]] = ["A1": [1, 0, 0], "A2": [0.95, 0.312, 0], "B": [0.6, 0, 0.8], "A3": [0.9, 0.436, 0]]
        let merged = TurnNormalizer.normalize(
            segments: segments, embeddings: embeddings, minSpeakerSeconds: 5, mergeSimilarity: 0.8)
        #expect(merged.speakers.count == 2)
        #expect(merged.turns.map(\.speaker) == [0, 1, 0, 0])
        #expect(merged.speakers[0].speechSeconds == 42)
        #expect(merged.speakers[1].speechSeconds == 20)
        // The merged voice print is the mean weighted by speech: 30 s of A1 and 12 s of A2.
        let first = merged.speakers[0].embedding
        #expect(abs(first[0] - (30 * 1 + 12 * 0.95) / 42) < 1e-5)
        #expect(abs(first[1] - 12 * 0.312 / 42) < 1e-5)
        let kept = TurnNormalizer.normalize(segments: segments, embeddings: embeddings, minSpeakerSeconds: 5)
        #expect(kept.speakers.count == 3)
        let strict = TurnNormalizer.normalize(
            segments: segments, embeddings: embeddings, minSpeakerSeconds: 5, mergeSimilarity: 0.99)
        #expect(strict.speakers.count == 3)
    }
}

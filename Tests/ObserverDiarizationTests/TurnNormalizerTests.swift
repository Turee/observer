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
}

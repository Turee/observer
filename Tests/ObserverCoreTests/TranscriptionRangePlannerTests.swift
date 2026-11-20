import Testing

@testable import ObserverCore

@Suite struct TranscriptionRangePlannerTests {
    private var noPadding: TranscriptionRangeRules {
        var rules = TranscriptionRangeRules()
        rules.padding = 0
        return rules
    }

    @Test func mergesSameSpeakerTurnsAcrossShortGaps() {
        let turns = [
            SpeakerTurn(start: 0, end: 3, speaker: 0),
            SpeakerTurn(start: 3.5, end: 6, speaker: 0),
            SpeakerTurn(start: 8, end: 10, speaker: 0),
        ]
        let ranges = TranscriptionRangePlanner.ranges(from: turns, rules: noPadding)
        #expect(ranges == [
            TranscriptionRange(start: 0, end: 6, speaker: 0),
            TranscriptionRange(start: 8, end: 10, speaker: 0),
        ])
    }

    @Test func neverMergesDifferentSpeakers() {
        let turns = [
            SpeakerTurn(start: 0, end: 3, speaker: 0),
            SpeakerTurn(start: 3.1, end: 6, speaker: 1),
            SpeakerTurn(start: 6.2, end: 9, speaker: 0),
        ]
        let ranges = TranscriptionRangePlanner.ranges(from: turns, rules: noPadding)
        #expect(ranges.map(\.speaker) == [0, 1, 0])
    }

    @Test func capsAtMaxDurationCuttingAtTheLatestPause() {
        // Five 8 s turns with 0.5 s pauses: 42 s of one speaker.
        let turns = (0..<5).map { SpeakerTurn(start: Double($0) * 8.5, end: Double($0) * 8.5 + 8, speaker: 0) }
        let ranges = TranscriptionRangePlanner.ranges(from: turns, rules: noPadding)
        #expect(ranges.count == 2)
        #expect(ranges.allSatisfy { $0.duration <= 28 })
        // Adding the fourth turn (25.5-33.5) would exceed 28 s, so the cut falls
        // in the pause before it (25-25.5).
        #expect(ranges[0] == TranscriptionRange(start: 0, end: 25, speaker: 0))
        #expect(ranges[1] == TranscriptionRange(start: 25.5, end: 42, speaker: 0))
    }

    @Test func splitsASingleOverlongTurnIntoEqualPieces() {
        let ranges = TranscriptionRangePlanner.ranges(
            from: [SpeakerTurn(start: 10, end: 70, speaker: 2)], rules: noPadding)
        #expect(ranges.count == 3)
        #expect(ranges.allSatisfy { abs($0.duration - 20) < 1e-9 && $0.speaker == 2 })
        #expect(ranges.first?.start == 10)
        #expect(ranges.last?.end == 70)
    }

    /// Review finding: SpeakerRanges.normalised merged the planner's pieces back into one 70 s slice.
    @Test func normalisingKeepsThePlannersPiecesWithinTheLimit() {
        let pieces = TranscriptionRangePlanner.ranges(
            from: [SpeakerTurn(start: 0, end: 70.15, speaker: 0)], audioDuration: 70.15)
        let ranges = pieces.map { SpeakerRange(start: $0.start, end: $0.end, speaker: "Puhuja 1") }
        let slices = SpeakerRanges.normalised(ranges, duration: 70.15)
        #expect(slices.count == pieces.count)
        #expect(slices.allSatisfy { $0.end - $0.start <= 28 })
        // Short neighbours are still merged.
        let short = [SpeakerRange(start: 0, end: 5, speaker: "A"), SpeakerRange(start: 5.2, end: 9, speaker: "A")]
        #expect(SpeakerRanges.normalised(short, duration: 10) == [SpeakerRange(start: 0, end: 9, speaker: "A")])
    }

    @Test func dropsVeryShortFragments() {
        let turns = [
            SpeakerTurn(start: 0, end: 5, speaker: 0),
            SpeakerTurn(start: 5.2, end: 5.5, speaker: 1),
            SpeakerTurn(start: 7, end: 12, speaker: 0),
        ]
        let ranges = TranscriptionRangePlanner.ranges(from: turns, rules: noPadding)
        #expect(ranges.map(\.speaker) == [0, 0])
    }

    @Test func padsWithoutOverlappingNeighboursOrLeavingTheRecording() {
        let turns = [
            SpeakerTurn(start: 0.05, end: 3, speaker: 0),
            SpeakerTurn(start: 3.1, end: 6, speaker: 1),
        ]
        let ranges = TranscriptionRangePlanner.ranges(from: turns, audioDuration: 6.05)
        #expect(ranges[0].start == 0)
        #expect(abs(ranges[0].end - 3.05) < 1e-9)
        #expect(abs(ranges[1].start - 3.05) < 1e-9)
        #expect(ranges[1].end == 6.05)
    }

    @Test func emptyInputGivesNoRanges() {
        #expect(TranscriptionRangePlanner.ranges(from: []).isEmpty)
    }
}

import Foundation
import Testing

@testable import ObserverCore

@Suite struct HashLinesTests {
    let session = try! SessionID("20261118-130600-meeting-test0001")

    func transcript(_ lines: [(Double, String, String)]) -> Transcript {
        Transcript(
            sessionID: session,
            segments: lines.map { TranscriptSegment(start: $0.0, end: $0.0 + 2, speaker: $0.1, track: .system, text: $0.2) })
    }

    @Test func hashesAreShortStableAndIgnoreSpacing() {
        let hash = HashLine.hash(of: "Joo pilfoorge oli alhaalla.")
        #expect(hash.count == 4)
        #expect(hash.allSatisfy { HashLine.alphabet.contains($0) })
        #expect(hash == HashLine.hash(of: "Joo  pilfoorge oli\talhaalla. "))
        #expect(hash != HashLine.hash(of: "Joo Billforge oli alhaalla."))
        let lines = HashLine.number(["a", "b"])
        #expect(lines.map(\.number) == [1, 2])
        #expect(lines[0].rendered == "1#\(HashLine.hash(of: "a"))|a")
    }

    @Test func anchorsParseTolerantlyAndRefuseAnythingElse() throws {
        let hash = HashLine.hash(of: "x")
        for text in ["12#\(hash)", " 12#\(hash.lowercased()) ", "`12#\(hash)`", "12#\(hash)|[00:00:10] Muut: x", "12 # \(hash)"] {
            let anchor = try LineAnchor(text)
            #expect(anchor.number == 12 && anchor.hash == hash)
        }
        for text in ["12", "#\(hash)", "0#\(hash)", "12#ZZ", "12#12345", "line 12", ""] {
            #expect(throws: ObserverError.self) { _ = try LineAnchor(text) }
        }
    }

    @Test func anAnchorFollowsALineThatMovedAndIsStaleWhenTheLineChanged() throws {
        let lines = HashLine.number(["one", "two", "three"])
        #expect(try LineAnchor(lines[1].anchor).resolve(in: lines, what: "the summary") == 1)
        // A line was removed above: "three" is line 2 now, and its old anchor still finds it.
        let shorter = HashLine.number(["one", "three"])
        #expect(try LineAnchor(lines[2].anchor).resolve(in: shorter, what: "the summary") == 1)
        // The line changed: the error shows what is there now.
        let changed = HashLine.number(["one", "TWO", "three"])
        do {
            _ = try LineAnchor(lines[1].anchor).resolve(in: changed, what: "the summary")
            Issue.record("a stale anchor was accepted")
        } catch let error as ObserverError {
            #expect(error.description.contains("is stale: line 2 of the summary is now `\(changed[1].rendered)`"))
        }
        #expect(throws: ObserverError.self) {
            _ = try LineAnchor("9#\(HashLine.hash(of: "nine"))").resolve(in: lines, what: "the summary")
        }
        // Two lines with the same hash: a wrong number is not guessed.
        let twins = HashLine.number(["same", "other", "same"])
        #expect(throws: ObserverError.self) {
            _ = try LineAnchor("2#\(twins[0].hash)").resolve(in: twins, what: "the summary")
        }
    }

    @Test func transcriptLinesAreAnchoredAndRewritten() throws {
        var transcript = transcript([(3, "Matti", "Joo."), (75, "Muut", "pilfoorge kaatui\ntaas."), (80, "Matti", "Joo.")])
        let lines = transcript.hashLines()
        #expect(lines.map(\.content) == ["[00:00:03] Matti: Joo.", "[00:01:15] Muut: pilfoorge kaatui taas.", "[00:01:20] Matti: Joo."])
        // The same words at another time are another line.
        #expect(lines[0].hash != lines[2].hash)

        // The new text only; a copied prefix is taken off.
        let changed = try transcript.apply([
            LineEdit(.replace, anchor: lines[1].anchor, text: "[00:01:15] Muut: Billforge kaatui taas."),
            LineEdit(.replace, anchor: lines[2].anchor, text: "Joo."),
        ])
        #expect(changed == [1])
        #expect(transcript.segments[1].text == "Billforge kaatui taas.")
        #expect(transcript.segments[1].start == 75 && transcript.segments[1].speaker == "Muut")

        let before = transcript
        // Stale, twice, empty, or not a replacement: nothing changes.
        for edits in [
            [LineEdit(.replace, anchor: lines[0].anchor, text: "Kyllä."), LineEdit(.replace, anchor: lines[1].anchor, text: "x")],
            [LineEdit(.replace, anchor: lines[0].anchor, text: "a"), LineEdit(.replace, anchor: lines[0].anchor, text: "b")],
            [LineEdit(.replace, anchor: lines[0].anchor, text: "  ")],
            [LineEdit(.delete, anchor: lines[0].anchor)],
            [],
        ] {
            #expect(throws: ObserverError.self) { _ = try transcript.apply(edits) }
            #expect(transcript == before)
        }
    }

    let notes = Notes(
        title: "Weekly sync", summary: "The team went through the release.\n\nThe outage was discussed.",
        decisions: [.init(decision: "Ship on Friday", rationale: "the fix is in"), .init(decision: "Freeze on Thursday")],
        actionItems: [
            .init(task: "Send the report", owner: "Matti", dueText: "ensi perjantai", dueDate: "2026-11-27"),
            .init(task: "Check A | B routing", owner: "Minä"),
        ],
        openQuestions: ["Who owns the migration?"], people: [.init(name: "Matti Virtanen", role: "backend lead")],
        projects: ["Billforge"])

    @Test func summaryLinesRoundTrip() throws {
        let lines = NotesLines.hashLines(notes).map(\.content)
        #expect(lines == [
            "title: Weekly sync",
            "summary: The team went through the release.",
            "summary: The outage was discussed.",
            "decision: Ship on Friday | rationale: the fix is in",
            "decision: Freeze on Thursday",
            "action: Send the report | owner: Matti | due: ensi perjantai | date: 2026-11-27",
            "action: Check A | B routing | owner: Minä",
            "question: Who owns the migration?",
            "person: Matti Virtanen | role: backend lead",
            "topic: Billforge",
        ])
        // Every line parses back to its item, also one with " | " in its text.
        #expect(try lines.map(NotesLines.parse) == NotesLines.items(notes))
        #expect(try NotesLines.parse("Action:  Call Liisa  | Owner: Matti") == .action(.init(task: "Call Liisa", owner: "Matti")))
        for line in ["Ship on Friday", "note: x", "decision:", "action: x | date: next week", "action: x | owner: a | owner: b"] {
            #expect(throws: ObserverError.self) { _ = try NotesLines.parse(line) }
        }
    }

    @Test func summaryEditsReplaceDeleteAndAdd() throws {
        var edited = notes
        let lines = NotesLines.hashLines(notes)
        let counts = try NotesLines.apply(
            [
                LineEdit(.replace, anchor: lines[3].anchor, text: "decision: Ship on Monday | rationale: the fix is in"),
                LineEdit(.delete, anchor: lines[7].anchor),
                LineEdit(.add, text: "decision: Tell the customers"),
                LineEdit(.add, text: "question: Is the fix tested?"),
                LineEdit(.add, text: "topic: Release"),
                // Unchanged text is not counted.
                LineEdit(.replace, anchor: lines[0].anchor, text: "title: Weekly sync"),
            ], to: &edited)
        #expect(counts == NotesLines.Counts(replaced: 1, deleted: 1, added: 3))
        #expect(edited.decisions.map(\.decision) == ["Ship on Monday", "Freeze on Thursday", "Tell the customers"])
        #expect(edited.openQuestions == ["Is the fix tested?"])
        #expect(edited.projects == ["Billforge", "Release"])
        // What was not edited is as it was, line breaks of the summary included.
        #expect(edited.summary == notes.summary && edited.actionItems == notes.actionItems && edited.people == notes.people)

        // A summary paragraph that changes joins the paragraphs again.
        var reworded = notes
        _ = try NotesLines.apply([LineEdit(.replace, anchor: lines[2].anchor, text: "summary: The Billforge outage was discussed.")], to: &reworded)
        #expect(reworded.summary == "The team went through the release.\n\nThe Billforge outage was discussed.")
    }

    @Test func aRefusedSummaryEditChangesNothing() throws {
        let lines = NotesLines.hashLines(notes)
        let good = LineEdit(.replace, anchor: lines[0].anchor, text: "title: Changed")
        for bad in [
            LineEdit(.replace, anchor: "4#ZZZZ", text: "decision: x"),  // stale
            LineEdit(.replace, anchor: lines[3].anchor, text: "topic: x"),  // another kind
            LineEdit(.replace, anchor: lines[0].anchor, text: "title: Twice"),
            LineEdit(.delete, anchor: lines[0].anchor),  // the title
            LineEdit(.add, text: "title: Second title"),
            LineEdit(.add, text: "no kind"),
        ] {
            var edited = notes
            #expect(throws: ObserverError.self) { _ = try NotesLines.apply([good, bad], to: &edited) }
            #expect(edited == notes)
        }
        var edited = notes
        #expect(throws: ObserverError.self) {
            _ = try NotesLines.apply([LineEdit(.delete, anchor: lines[1].anchor), LineEdit(.delete, anchor: lines[2].anchor)], to: &edited)
        }
    }
}

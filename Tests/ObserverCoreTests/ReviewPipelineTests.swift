import Foundation
import ObserverTestSupport
import Synchronization
import Testing

@testable import ObserverCore

/// A reviewer that runs a script against the workspace and counts its calls.
final class FakeReviewer: TranscriptReviewing {
    typealias Script = @Sendable (ReviewRequest, ReviewWorkspace) async throws -> ReviewOutcome
    private struct State {
        var calls = 0
        var seen: [String] = []
    }

    private let state = Mutex(State())
    let script: Script
    var modelName: String { "fake-reviewer" }

    init(script: @escaping Script) { self.script = script }

    var calls: Int { state.withLock { $0.calls } }
    /// The transcript text the reviewer saw on each call.
    var seen: [String] { state.withLock { $0.seen } }

    func review(_ request: ReviewRequest, in workspace: ReviewWorkspace, progress: @escaping @Sendable (String) -> Void)
        async throws -> ReviewOutcome
    {
        state.withLock {
            $0.calls += 1
            $0.seen.append(workspace.transcriptText(userDisplayName: request.userDisplayName))
        }
        progress("fake review")
        return try await script(request, workspace)
    }

    /// Corrects Jarviz from gbrain and asks about "kuupernetti".
    static func correctsAndAsks() -> FakeReviewer {
        FakeReviewer { _, workspace in
            let hits = try await workspace.search("jarvis", limit: 3)
            if let hit = hits.first { try workspace.correct("jarvis", to: hit.title, source: .gbrain) }
            try workspace.ask(about: "kuupernetti", question: "Is \"kuupernetti\" Kubernetes?")
            return ReviewOutcome(message: "Corrected Jarvis. One question.")
        }
    }
}

/// A search that answers from a fixed list and records its queries.
final class FakeSearch: BrainSearching {
    private let queries = Mutex<[String]>([])
    let hits: [BrainSearchHit]

    init(hits: [BrainSearchHit]) { self.hits = hits }

    var asked: [String] { queries.withLock { $0 } }

    func search(_ query: String, limit: Int) async throws -> [BrainSearchHit] {
        queries.withLock { $0.append(query) }
        return Array(hits.prefix(limit))
    }
}

/// A clock tests move by hand.
final class TestClock: Sendable {
    private let value: Mutex<Date>
    init(_ start: Date = Date(timeIntervalSince1970: 1_795_000_000)) { value = Mutex(start) }
    var now: Date { value.withLock { $0 } }
    func advance(hours: Double) { value.withLock { $0 = $0.addingTimeInterval(hours * 3600) } }
    var closure: @Sendable () -> Date { { self.now } }
}

@Suite struct ReviewPipelineTests {
    static func speech(_ file: URL, _ duration: Double) -> [STTSegment] {
        file.lastPathComponent == "mic.wav"
            ? [STTSegment(start: 1, end: 3, text: "Asennetaan kuperneetes-klusteriin uusi jarvis.")]
            : [STTSegment(start: 4, end: 6, text: "Kuupernetti on jo päivitetty, jarvis toimii.")]
    }

    static let jarviz = BrainSearchHit(slug: "projects/jarviz", title: "Jarviz", snippet: "Jarviz on sisäinen palvelu.")

    struct Setup {
        var fixture: PipelineFixture
        let clock = TestClock()
        let search = FakeSearch(hits: [ReviewPipelineTests.jarviz])
        let reviewer: FakeReviewer
        var meta: SessionMeta

        init(reviewer: FakeReviewer = .correctsAndAsks(), configure: (inout ObserverConfig) -> Void = { _ in }) throws {
            fixture = PipelineFixture(stt: FakeSTT(answer: ReviewPipelineTests.speech))
            configure(&fixture.config)
            self.reviewer = reviewer
            meta = try fixture.meeting()
        }

        var directory: URL { fixture.store.directory(for: meta) }
        var profile: ProfileID { meta.profileID }

        func pipeline(reviewer: (any TranscriptReviewing)? = nil, useReviewer: Bool = true) throws -> Pipeline {
            try fixture.pipeline(reviewer: useReviewer ? (reviewer ?? self.reviewer) : nil, search: search, now: clock.closure)
        }

        func process(from: PipelineStage? = nil, events: EventLog = EventLog()) async throws -> SessionMeta {
            try await pipeline().process(profile: profile, session: meta.id, from: from) { events.append($0) }
        }

        var actions: ReviewActions {
            ReviewActions(
                paths: fixture.root.paths, config: fixture.config,
                timeZone: TimeZone(identifier: "Europe/Helsinki") ?? .current, now: clock.closure)
        }

        func transcript() throws -> Transcript { try Transcript.load(from: directory) }
        func review() throws -> SessionReview { try #require(try SessionReview.load(from: directory)) }
        func load() throws -> SessionMeta { try fixture.store.load(profile: profile, id: meta.id) }
    }

    @Test func glossaryThenReviewerThenTheSessionWaitsForAnswers() async throws {
        let setup = try Setup()
        try TermGlossary(paths: setup.fixture.root.paths, profile: setup.profile)
            .add(wrong: "kuperneetes", right: "Kubernetes", source: .user)
        let events = EventLog()
        let result = try await setup.process(events: events)

        #expect(result.status.transcribed.state == .done)
        #expect(result.status.reviewed.state == .blocked)
        #expect(result.status.reviewed.error?.contains("waiting for 1 answer(s) until 2026-11-18 21:06") == true)
        #expect(result.status.summarized.state == .pending)
        #expect(result.status.ingested.state == .pending)
        #expect(events.all.last?.kind == .blocked)
        #expect(setup.fixture.chat.callCount == 0)
        #expect(setup.fixture.brain.pages.isEmpty)

        // The glossary was applied before the reviewer looked.
        #expect(setup.reviewer.seen.first?.contains("Kubernetes-klusteriin") == true)
        #expect(setup.search.asked == ["jarvis"])
        let text = try setup.transcript().segments.map(\.text)
        #expect(text == ["Asennetaan Kubernetes-klusteriin uusi Jarviz.", "Kuupernetti on jo päivitetty, Jarviz toimii."])
        let original = try #require(try ReviewFiles.transcribed(in: setup.directory))
        #expect(original.segments.map(\.text).first == "Asennetaan kuperneetes-klusteriin uusi jarvis.")
        #expect(String(decoding: try Data(contentsOf: setup.directory.appending(path: "transcript.md")), as: UTF8.self).contains("Jarviz toimii"))

        let review = try setup.review()
        #expect(review.model == "fake-reviewer")
        #expect(review.message == "Corrected Jarvis. One question.")
        #expect(review.corrections.map(\.source) == [.glossary, .gbrain])
        #expect(review.corrections.map(\.count) == [1, 2])
        #expect(review.questions.map(\.id) == ["q1"])
        #expect(review.questions.first?.term == "kuupernetti")
        #expect(review.questions.first?.context == "[00:00:04] Muut: Kuupernetti on jo päivitetty, Jarviz toimii.")
        #expect(review.deadline == setup.clock.now.addingTimeInterval(8 * 3600).roundedToMilliseconds)
        #expect(result.review == review.summary)
        #expect(result.review?.needsInput == true)
        #expect(result.review?.isWaiting(at: setup.clock.now) == true)

        // A later run before the deadline does not call the reviewer again.
        setup.clock.advance(hours: 1)
        let again = try await setup.process()
        #expect(again.status.reviewed.state == .blocked)
        #expect(setup.reviewer.calls == 1)
    }

    @Test func answeringTheLastQuestionLetsTheSessionGoOn() async throws {
        let setup = try Setup()
        _ = try await setup.process()
        let change = try await setup.actions.correct(
            profile: setup.profile, session: setup.meta.id, wrong: "kuupernetti", right: "Kubernetes", question: "q1")
        #expect(change.replacements == 1)
        #expect(change.needsProcessing)
        #expect(change.glossaryEntry?.right == "Kubernetes")
        #expect(change.updatedFiles == ["review.json", "transcript.json", "transcript.md"])
        #expect(change.review.questions.first?.state == .answered)
        #expect(change.review.questions.first?.answer == "Kubernetes")
        #expect(change.review.corrections.last?.source == .user)
        #expect(try setup.load().status.reviewed.state == .pending)
        #expect(try setup.load().review?.needsInput == false)
        #expect(try TermGlossary(paths: setup.fixture.root.paths, profile: setup.profile).lookup("KUUPERNETTI") != nil)

        let result = try await setup.process()
        for stage in Pipeline.stages { #expect(result.status[stage].state == .done) }
        #expect(result.status.reviewed.error?.contains("1 question(s) settled") == true)
        #expect(setup.reviewer.calls == 1)
        let prompt = setup.fixture.chat.requests.first?.messages.last?.content ?? ""
        #expect(prompt.contains("Kubernetes on jo päivitetty, Jarviz toimii."))
        #expect(setup.fixture.brain.pages.first?.markdown.contains("Kubernetes on jo päivitetty") == true)
    }

    @Test func dismissingWithAnotherQuestionOpenKeepsWaiting() async throws {
        let reviewer = FakeReviewer { _, workspace in
            try workspace.ask(about: "jarvis", question: "Which Jarvis?")
            try workspace.ask(about: "kuupernetti", question: "Kubernetes?")
            return ReviewOutcome(message: "Two questions.")
        }
        let setup = try Setup(reviewer: reviewer)
        _ = try await setup.process()
        let first = try await setup.actions.dismiss(profile: setup.profile, session: setup.meta.id, question: "q1")
        #expect(!first.needsProcessing)
        #expect(try setup.load().status.reviewed.state == .blocked)
        let second = try await setup.actions.answer(profile: setup.profile, session: setup.meta.id, question: "q2", answer: "Yes")
        #expect(second.needsProcessing)
        #expect(second.review.questions.map(\.state) == [.dismissed, .answered])
        await #expect(throws: ObserverError.self) {
            try await setup.actions.answer(profile: setup.profile, session: setup.meta.id, question: "q9", answer: "x")
        }
    }

    @Test func sendingItAsItIsReleasesTheSession() async throws {
        let setup = try Setup()
        _ = try await setup.process()
        let change = try await setup.actions.release(profile: setup.profile, session: setup.meta.id)
        #expect(change.needsProcessing)
        #expect(change.review.release?.reason == .sentAsIs)
        let result = try await setup.process()
        #expect(result.status.ingested.state == .done)
        #expect(result.status.reviewed.error?.contains("1 question(s) left open (sent as it is)") == true)
        #expect(result.review?.needsInput == false)
        #expect(setup.reviewer.calls == 1)
    }

    @Test func theDeadlinePassingReleasesTheSession() async throws {
        let setup = try Setup()
        _ = try await setup.process()
        setup.clock.advance(hours: 8.01)
        let result = try await setup.process()
        #expect(result.status.ingested.state == .done)
        #expect(result.review?.released == .deadlinePassed)
        #expect(result.review?.needsInput == true)
        #expect(try setup.review().release?.reason == .deadlinePassed)
        #expect(setup.reviewer.calls == 1)
    }

    /// With autoIngestHours 0 the session goes on at once; a later answer
    /// corrects the transcript and notes and sends the same page again.
    @Test func answersAfterIngestionUpdateThePage() async throws {
        let setup = try Setup { $0.review.autoIngestHours = 0 }
        setup.fixture.chat.enqueue(
            ChatResponse(
                content: FakeChat.notesJSON(title: "Kuupernetti päivitys").replacingOccurrences(of: "Observer", with: "kuupernetti"),
                finishReason: "stop"))
        let first = try await setup.process()
        for stage in Pipeline.stages { #expect(first.status[stage].state == .done) }
        #expect(first.status.reviewed.error?.contains("answers will update the page") == true)
        #expect(try setup.review().deadline == nil)
        #expect(first.review?.needsInput == true)
        #expect(first.review?.isWaiting(at: setup.clock.now) == false)
        #expect(setup.fixture.brain.pages.count == 1)

        let change = try await setup.actions.correct(
            profile: setup.profile, session: setup.meta.id, wrong: "kuupernetti", right: "Kubernetes", question: "q1")
        #expect(change.needsProcessing)
        #expect(change.replacements == 1)
        #expect(change.notesReplacements == 2)
        #expect(change.updatedFiles.contains("page.md"))
        #expect(change.updatedFiles.contains("summary.md"))
        let pending = try setup.load()
        #expect(pending.status.ingested.state == .pending)
        #expect(pending.status.reviewed.state == .done)
        let notes = try NotesFile.load(from: setup.directory).notes
        #expect(notes.title == "Kubernetes päivitys")
        #expect(notes.projects == ["Kubernetes"])

        let result = try await setup.process()
        #expect(result.status.ingested.state == .done)
        #expect(setup.fixture.chat.callCount == 1)  // not summarised again
        #expect(setup.fixture.brain.pages.count == 2)
        #expect(setup.fixture.brain.pages.last?.slug == first.pageSlug)
        #expect(setup.fixture.brain.pages.last?.markdown.contains("Kubernetes on jo päivitetty") == true)
    }

    @Test func aMeetingSentWithoutAReviewCanBeOpenedAndCorrected() async throws {
        let setup = try Setup { $0.review.enabled = false }
        // Before the review stage has run there is nothing to open: a review made now would stop the reviewer.
        #expect(try setup.actions.unreviewed(profile: setup.profile, session: setup.meta.id) == nil)
        await #expect(throws: ObserverError.self) {
            _ = try await setup.actions.open(profile: setup.profile, session: setup.meta.id)
        }

        let first = try await setup.process()
        for stage in Pipeline.stages { #expect(first.status[stage].state == .done) }
        #expect(setup.reviewer.calls == 0)
        #expect(try SessionReview.load(from: setup.directory) == nil)
        #expect(setup.fixture.brain.pages.count == 1)

        // The empty review is the same on every read, and reading it writes nothing.
        let empty = try #require(try setup.actions.unreviewed(profile: setup.profile, session: setup.meta.id))
        #expect(empty == (try setup.actions.unreviewed(profile: setup.profile, session: setup.meta.id)))
        #expect(empty.model == nil)
        #expect(empty.message == ReviewActions.openedMessage)
        #expect(empty.questions.isEmpty && empty.corrections.isEmpty && empty.deadline == nil)
        #expect(try SessionReview.load(from: setup.directory) == nil)

        let opened = try await setup.actions.open(profile: setup.profile, session: setup.meta.id)
        #expect(opened == empty)
        #expect(try setup.review() == empty)
        #expect(try setup.load().review == empty.summary)
        #expect(try setup.load().status.ingested.state == .done)
        // Opening again keeps the review that is there.
        #expect(try await setup.actions.open(profile: setup.profile, session: setup.meta.id) == empty)

        let change = try await setup.actions.correct(
            profile: setup.profile, session: setup.meta.id, wrong: "kuupernetti", right: "Kubernetes")
        #expect(change.replacements == 1)
        #expect(change.needsProcessing)
        #expect(try setup.load().status.ingested.state == .pending)
        let result = try await setup.process()
        #expect(result.status.ingested.state == .done)
        #expect(setup.reviewer.calls == 0)
        #expect(setup.fixture.brain.pages.count == 2)
        #expect(setup.fixture.brain.pages.last?.slug == first.pageSlug)
        #expect(setup.fixture.brain.pages.last?.markdown.contains("Kubernetes on jo päivitetty") == true)
    }

    @Test func lineEditsOfASentMeetingUpdateItsPage() async throws {
        let setup = try Setup { $0.review.enabled = false }
        let first = try await setup.process()
        #expect(first.status.ingested.state == .done)
        _ = try await setup.actions.open(profile: setup.profile, session: setup.meta.id)

        // A transcript line, by its anchor.
        let lines = try setup.transcript().hashLines()
        let line = try #require(lines.first { $0.content.contains("Kuupernetti") })
        let text = try setup.transcript().segments[line.number - 1].text.replacingOccurrences(of: "Kuupernetti", with: "Kubernetes")
        let edited = try await setup.actions.editTranscript(
            profile: setup.profile, session: setup.meta.id, edits: [LineEdit(.replace, anchor: line.anchor, text: text)])
        #expect(edited.replacements == 1 && edited.needsProcessing)
        #expect(edited.lines.map(\.number) == [line.number])
        #expect(edited.lines.first?.anchor != line.anchor)
        #expect(try setup.transcript().segments[line.number - 1].text == text)
        #expect(try ReviewFiles.transcribed(in: setup.directory) != nil)
        #expect(try setup.load().status.ingested.state == .pending)
        // The old anchor is stale now: nothing is written.
        await #expect(throws: ObserverError.self) {
            _ = try await setup.actions.editTranscript(
                profile: setup.profile, session: setup.meta.id, edits: [LineEdit(.replace, anchor: line.anchor, text: "x")])
        }
        #expect(try setup.transcript().segments[line.number - 1].text == text)

        // The summary, by line.
        let summary = try #require(try setup.actions.summaryLines(profile: setup.profile, session: setup.meta.id))
        let title = try #require(summary.first)
        let change = try await setup.actions.editSummary(
            profile: setup.profile, session: setup.meta.id,
            edits: [
                LineEdit(.replace, anchor: title.anchor, text: "title: Kubernetes päivitys"),
                LineEdit(.add, text: "decision: Upgrade Kubernetes in December"),
            ])
        #expect(change.summaryEdits == NotesLines.Counts(replaced: 1, deleted: 0, added: 1))
        #expect(change.lines.first?.content == "title: Kubernetes päivitys")
        let notes = try NotesFile.load(from: setup.directory).notes
        #expect(notes.title == "Kubernetes päivitys")
        #expect(notes.decisions.last?.decision == "Upgrade Kubernetes in December")

        let result = try await setup.process()
        #expect(result.status.ingested.state == .done)
        #expect(setup.fixture.brain.pages.count == 2)
        #expect(setup.fixture.brain.pages.last?.slug == first.pageSlug)
        let page = try #require(setup.fixture.brain.pages.last?.markdown)
        #expect(page.contains("Upgrade Kubernetes in December"))
        #expect(page.contains(text))
    }

    @Test func aDamagedGlossaryLeavesTheSessionAsItWas() async throws {
        let setup = try Setup { $0.review.autoIngestHours = 0 }
        setup.fixture.chat.enqueue(
            ChatResponse(
                content: FakeChat.notesJSON(title: "Kuupernetti päivitys").replacingOccurrences(of: "Observer", with: "kuupernetti"),
                finishReason: "stop"))
        _ = try await setup.process()
        let glossary = TermGlossary(paths: setup.fixture.root.paths, profile: setup.profile)
        try Data("not json".utf8).write(to: glossary.fileURL)
        let transcriptBefore = try setup.transcript()
        let notesBefore = try NotesFile.load(from: setup.directory).notes

        await #expect(throws: ObserverError.self) {
            _ = try await setup.actions.correct(
                profile: setup.profile, session: setup.meta.id, wrong: "kuupernetti", right: "Kubernetes", question: "q1")
        }
        #expect(try setup.transcript() == transcriptBefore)
        #expect(try NotesFile.load(from: setup.directory).notes == notesBefore)
        #expect(try setup.review().corrections.count == 1)  // the reviewer's only
        #expect(try setup.review().question("q1")?.isOpen == true)
        #expect(try setup.load().status.ingested.state == .done)
    }

    @Test func undoingACorrectionNeverPutsTheReverseInTheGlossary() async throws {
        let setup = try Setup { $0.review.autoIngestHours = 0 }
        _ = try await setup.process()
        let glossary = TermGlossary(paths: setup.fixture.root.paths, profile: setup.profile)
        _ = try await setup.actions.correct(
            profile: setup.profile, session: setup.meta.id, wrong: "kuupernetti", right: "Kubernetes", question: "q1")
        #expect(try glossary.lookup("kuupernetti")?.right == "Kubernetes")

        // "That was wrong, it was kuupernetti": the entry goes, no reverse comes.
        let undo = try await setup.actions.correct(
            profile: setup.profile, session: setup.meta.id, wrong: "Kubernetes", right: "kuupernetti")
        #expect(undo.glossaryEntry == nil)
        #expect(undo.glossaryRemoved?.wrong == "kuupernetti")
        #expect(try glossary.entries().isEmpty)
        #expect(try setup.transcript().segments.contains { $0.text.hasPrefix("Kuupernetti on jo päivitetty") })

        // The reviewer's gbrain correction (Jarviz) undone: not remembered either.
        let jarvis = try await setup.actions.correct(
            profile: setup.profile, session: setup.meta.id, wrong: "Jarviz", right: "jarvis")
        #expect(jarvis.replacements == 2)
        #expect(jarvis.glossaryEntry == nil)
        #expect(try glossary.entries().isEmpty)
    }

    @Test func fromReviewedStartsOverFromTheTranscriptAsTranscribed() async throws {
        let setup = try Setup()
        _ = try await setup.process()
        _ = try await setup.actions.release(profile: setup.profile, session: setup.meta.id)
        _ = try await setup.process()
        let result = try await setup.process(from: .reviewed)
        #expect(setup.reviewer.calls == 2)
        #expect(setup.reviewer.seen.last?.contains("uusi jarvis.") == true)  // uncorrected again
        #expect(result.status.reviewed.state == .blocked)
        #expect(try setup.review().release == nil)
        #expect(result.status.summarized.state == .pending)
        #expect(setup.fixture.stt.calls.count == 2)  // not transcribed again
    }

    @Test func reTranscribingDiscardsTheReview() async throws {
        let setup = try Setup()
        _ = try await setup.process()
        #expect(FileManager.default.fileExists(atPath: setup.directory.appending(path: ReviewFiles.transcribedFileName).path))
        let result = try await setup.process(from: .transcribed)
        #expect(setup.fixture.stt.calls.count == 4)
        #expect(setup.reviewer.calls == 2)
        #expect(result.status.reviewed.state == .blocked)
        #expect(try setup.review().reviewedAt == setup.clock.now.roundedToMilliseconds)
    }

    @Test func aReviewerFailureFailsTheStageAndChangesNothing() async throws {
        struct Boom: Error {}
        let setup = try Setup(reviewer: FakeReviewer { _, workspace in
            try workspace.correct("jarvis", to: "Jarviz", source: .agent)
            throw Boom()
        })
        try TermGlossary(paths: setup.fixture.root.paths, profile: setup.profile)
            .add(wrong: "kuperneetes", right: "Kubernetes", source: .user)
        await #expect(throws: PipelineError.self) { try await setup.process() }
        let meta = try setup.load()
        #expect(meta.status.reviewed.state == .failed)
        #expect(meta.status.summarized.state == .pending)
        #expect(meta.review == nil)
        #expect(try SessionReview.load(from: setup.directory) == nil)
        #expect(try setup.transcript().segments.first?.text == "Asennetaan kuperneetes-klusteriin uusi jarvis.")
    }

    @Test func doneWithANoteWhenThereIsNothingToReview() async throws {
        // Disabled: no glossary correction, no reviewer call.
        let disabled = try Setup { $0.review.enabled = false }
        try TermGlossary(paths: disabled.fixture.root.paths, profile: disabled.profile)
            .add(wrong: "jarvis", right: "Jarviz", source: .user)
        let off = try await disabled.process()
        #expect(off.status.reviewed.error == "review disabled")
        #expect(off.status.ingested.state == .done)
        #expect(disabled.reviewer.calls == 0)
        #expect(try disabled.transcript().segments.first?.text.contains("jarvis") == true)

        // No reviewer: the glossary is still applied.
        let bare = try Setup()
        try TermGlossary(paths: bare.fixture.root.paths, profile: bare.profile).add(wrong: "jarvis", right: "Jarviz", source: .user)
        let result = try await bare.pipeline(useReviewer: false).process(profile: bare.profile, session: bare.meta.id)
        #expect(result.status.reviewed.error == "no reviewer configured; 1 correction(s), no questions")
        #expect(try bare.review().model == nil)
        #expect(try bare.transcript().segments.first?.text.contains("Jarviz") == true)

        // Empty transcript.
        let silent = PipelineFixture(stt: FakeSTT { _, _ in [] })
        let meeting = try silent.meeting()
        let reviewer = FakeReviewer.correctsAndAsks()
        let quiet = try await silent.pipeline(reviewer: reviewer).process(profile: meeting.profileID, session: meeting.id)
        #expect(quiet.status.reviewed.error == "empty transcript: nothing to review")
        #expect(reviewer.calls == 0)

        // Text sessions are reviewed when created.
        let text = try SessionImport.captureText(
            store: silent.store, profile: silent.config.activeProfileID, kind: .note, title: "", text: "Muistiinpano.")
        #expect(text.status.reviewed.state == .done)
        _ = try await silent.pipeline(reviewer: reviewer).process(profile: text.profileID, session: text.id)
        #expect(reviewer.calls == 0)
        await #expect(throws: ObserverError.self) {
            try await ReviewActions(paths: silent.root.paths, config: silent.config)
                .release(profile: text.profileID, session: text.id)
        }
    }

    @Test func aSessionFromBeforeTheReviewIsNotReviewedWhenItsSummaryIsRedone() async throws {
        let setup = try Setup()
        try setup.fixture.store.update(profile: setup.profile, id: setup.meta.id) { meta in
            meta.status = SessionStatus(recorded: meta.status.recorded, transcribed: .init(state: .done), summarized: .init(state: .done))
        }
        try Transcript(
            sessionID: setup.meta.id,
            segments: [TranscriptSegment(start: 1, end: 2, speaker: "Muut", track: .system, text: "jarvis")]
        ).write(to: setup.directory)
        let result = try await setup.process(from: .summarized)
        #expect(result.status.reviewed.state == .done)
        #expect(setup.reviewer.calls == 0)
        #expect(result.status.ingested.state == .done)
    }

    @Test func theWorkspaceKeepsAMisledModelInBounds() async throws {
        let transcript = Transcript(
            sessionID: SessionID.make(startedAt: Date(), kind: .meeting),
            segments: [TranscriptSegment(start: 0, end: 1, speaker: "Muut", track: .system, text: "alfa beta gamma delta epsilon")])
        let workspace = ReviewWorkspace(
            transcript: transcript, limits: .init(maxQuestions: 2, maxCorrections: 1, maxSearches: 1), search: nil)
        #expect(throws: ReviewWorkspace.Refusal.self) { try workspace.correct("omega", to: "Omega", source: .agent) }
        #expect(try workspace.correct("alfa", to: "Alfa", source: .agent) == 1)
        #expect(throws: ReviewWorkspace.Refusal.self) { try workspace.correct("beta", to: "Beta", source: .agent) }
        #expect(try workspace.correct("beta", to: "Beta", source: .glossary) == 1)  // the glossary has no budget
        #expect(try workspace.ask(about: "gamma", question: "?").id == "q1")
        #expect(try workspace.ask(about: "GAMMA", question: "again?").id == "q1")
        #expect(try workspace.ask(about: "delta", question: "?").id == "q2")
        #expect(throws: ReviewWorkspace.Refusal.self) { try workspace.ask(about: "epsilon", question: "?") }
        #expect(throws: ReviewWorkspace.Refusal.self) { try workspace.ask(about: "omega", question: "?") }
        #expect(!workspace.canSearch)
        await #expect(throws: ReviewWorkspace.Refusal.self) { try await workspace.search("x") }
        #expect(workspace.occurrences(of: "Gamma") == 1)

        let searching = ReviewWorkspace(
            transcript: transcript, limits: .init(maxQuestions: 0, maxSearches: 1),
            search: FakeSearch(hits: [ReviewPipelineTests.jarviz]))
        #expect(try await searching.search("jarviz").count == 1)
        await #expect(throws: ReviewWorkspace.Refusal.self) { try await searching.search("again") }
        #expect(throws: ReviewWorkspace.Refusal.self) { try searching.ask(about: "gamma", question: "?") }
    }
}

@Suite struct ReviewedStatusTests {
    @Test func aSessionFromBeforeTheReviewCountsAsReviewedOnceSummarised() throws {
        let json = #"""
            {"id":"20261118-130640-meeting-a1b2c3","profileID":"default","startedAt":"2026-11-18T11:06:40.000Z",
             "status":{"recorded":{"state":"done"},"transcribed":{"state":"done"},"summarized":{"state":"done"},"ingested":{"state":"done"}}}
            """#
        let meta = try SessionMeta.decode(Data(json.utf8))
        #expect(meta.status.reviewed.state == .done)
        #expect(!String(decoding: try meta.encoded(), as: UTF8.self).contains("reviewed"))
        let unsummarised = try SessionMeta.decode(Data(json.replacingOccurrences(of: #""summarized":{"state":"done"},"#, with: "").utf8))
        #expect(unsummarised.status.reviewed.state == .pending)

        // Resetting the summary keeps an old session reviewed once settled.
        var status = meta.status
        status.settleReviewed()
        status.summarized = .pending
        #expect(status.reviewed.state == .done)
        var marked = meta
        marked.mark(.reviewed, .blocked, error: "waiting")
        let decoded = try SessionMeta.decode(try marked.encoded())
        #expect(decoded.status.reviewed.state == .blocked)
        #expect(decoded == marked)
    }
}

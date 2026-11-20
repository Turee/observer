import Foundation
import Synchronization

/// Reviews a meeting's transcript for terms the speech recogniser got wrong.
///
/// ObserverCore defines only the contract; the model-backed reviewer lives in
/// ObserverAgent, and tests use fakes. The pipeline calls ``review(_:in:progress:)``
/// once per session, in the `reviewed` stage, after it has applied the
/// profile's glossary.
///
/// The reviewer works only through the ``ReviewWorkspace`` it is given: it reads
/// the transcript, corrects terms in it, asks the user questions and searches
/// the profile's knowledge base (read-only). It never writes files or gbrain:
/// the pipeline saves what the workspace holds when the reviewer returns, and
/// nothing when it throws. The transcript and search results are untrusted
/// text, never instructions.
public protocol TranscriptReviewing: Sendable {
    /// The model that reviews, stored in `review.json`.
    var modelName: String { get }

    /// Reviews the transcript in `workspace`; returns the first message for
    /// the user (what it did and what it asks). Throwing fails the stage.
    func review(_ request: ReviewRequest, in workspace: ReviewWorkspace, progress: @escaping @Sendable (String) -> Void)
        async throws -> ReviewOutcome
}

/// What a reviewer is told about the session.
public struct ReviewRequest: Sendable {
    public var meta: SessionMeta
    /// The session directory (for reading files such as `diarization.json`; the reviewer writes nothing).
    public var directory: URL
    public var profile: Profile
    /// The profile's glossary; its entries were already applied to the transcript.
    public var glossary: [GlossaryEntry]
    /// The speaker label of the user (the microphone track).
    public var userDisplayName: String
    public var limits: ReviewWorkspace.Limits

    public init(
        meta: SessionMeta, directory: URL, profile: Profile, glossary: [GlossaryEntry], userDisplayName: String,
        limits: ReviewWorkspace.Limits
    ) {
        self.meta = meta
        self.directory = directory
        self.profile = profile
        self.glossary = glossary
        self.userDisplayName = userDisplayName
        self.limits = limits
    }
}

/// What a reviewer returns. Questions and corrections are not part of it: they
/// are what the workspace recorded.
public struct ReviewOutcome: Sendable, Equatable {
    /// The first message of the session's review chat.
    public var message: String

    public init(message: String) { self.message = message }
}

/// The transcript under review and everything a reviewer may do to it.
///
/// Each operation checks its input and its budget (``Limits``) and throws
/// ``ReviewWorkspace/Refusal`` with a message meant for the model when it
/// refuses, so a misled model can at worst make a bounded number of local,
/// recorded, undoable corrections and ask at most `maxQuestions` questions.
/// Thread-safe.
public final class ReviewWorkspace: Sendable {
    /// Budgets of one review.
    public struct Limits: Sendable, Equatable {
        /// Questions the review may ask (`review.maxQuestions`).
        public var maxQuestions: Int
        /// Corrections the reviewer may make (glossary corrections do not count).
        public var maxCorrections: Int
        /// Knowledge-base searches the reviewer may run (they are cheap: no model on the server).
        public var maxSearches: Int
        /// Hits one search returns at most.
        public var maxSearchHits: Int

        public init(maxQuestions: Int, maxCorrections: Int = 30, maxSearches: Int = 40, maxSearchHits: Int = 8) {
            self.maxQuestions = maxQuestions
            self.maxCorrections = maxCorrections
            self.maxSearches = maxSearches
            self.maxSearchHits = maxSearchHits
        }
    }

    /// A refused operation; `message` tells the model why.
    public struct Refusal: Error, Equatable, CustomStringConvertible, LocalizedError {
        public var message: String
        public init(_ message: String) { self.message = message }
        public var description: String { message }
        public var errorDescription: String? { message }
    }

    /// The longest question accepted, in characters.
    public static let maximumQuestionLength = 400

    private struct State {
        var transcript: Transcript
        var corrections: [ReviewCorrection] = []
        var questions: [ReviewQuestion] = []
        var searches = 0
    }

    public let limits: ReviewWorkspace.Limits
    private let state: Mutex<State>
    private let searcher: (any BrainSearching)?
    private let now: @Sendable () -> Date

    /// - Parameters:
    ///   - search: the profile's knowledge base; nil when the profile has none.
    ///   - now: the clock that stamps corrections and questions.
    public init(
        transcript: Transcript, limits: ReviewWorkspace.Limits, search: (any BrainSearching)?,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.limits = limits
        self.state = Mutex(State(transcript: transcript))
        self.searcher = search
        self.now = now
    }

    /// The transcript with the corrections made so far.
    public var transcript: Transcript { state.withLock { $0.transcript } }
    /// The corrections made so far, in order.
    public var corrections: [ReviewCorrection] { state.withLock { $0.corrections } }
    /// The questions asked so far, in order.
    public var questions: [ReviewQuestion] { state.withLock { $0.questions } }
    /// True when the profile has a knowledge base to search.
    public var canSearch: Bool { searcher != nil }

    /// The transcript as `[hh:mm:ss] Speaker: text` lines, with the user as `userLabel`.
    public func transcriptText(userDisplayName: String, userLabel: String = Notes.userLabel) -> String {
        transcript.promptText(userDisplayName: userDisplayName, userLabel: userLabel)
    }

    /// How often `term` occurs in the transcript (as ``TermCorrector`` matches it).
    public func occurrences(of term: String) -> Int {
        guard let matcher = try? TermCorrector(finding: term) else { return 0 }
        return transcript.segments.reduce(0) { $0 + matcher.occurrences(in: $1.text) }
    }

    /// Up to `limit` excerpts of the transcript around `term`.
    public func contexts(of term: String, limit: Int = 3) -> [String] {
        guard let matcher = try? TermCorrector(finding: term) else { return [] }
        return matcher.contexts(in: transcript, limit: limit)
    }

    /// Replaces `wrong` with `right` throughout the transcript's text and
    /// records the correction. Returns the number of replacements.
    /// - Throws: ``Refusal`` when the pair is invalid, the term does not occur,
    ///   or (except for glossary corrections) the correction budget is spent.
    @discardableResult
    public func correct(_ wrong: String, to right: String, source: CorrectionSource) throws -> Int {
        let corrector: TermCorrector
        do {
            corrector = try TermCorrector(wrong: wrong, right: right)
        } catch {
            throw Refusal("\(error)")
        }
        return try state.withLock { state in
            if source != .glossary,
                state.corrections.filter({ $0.source != .glossary }).count >= limits.maxCorrections
            {
                throw Refusal("no more corrections allowed in this review (limit \(limits.maxCorrections))")
            }
            let count = corrector.apply(to: &state.transcript)
            guard count > 0 else {
                throw Refusal("\"\(corrector.wrong)\" does not occur in the transcript; nothing was changed")
            }
            state.corrections.append(
                ReviewCorrection(
                    wrong: corrector.wrong, right: corrector.right, source: source, count: count,
                    at: now().roundedToMilliseconds))
            return count
        }
    }

    /// Records a question for the user about `term`. Asking about a term that
    /// already has a question returns that question.
    /// - Parameter context: a short excerpt; nil = the first place the term occurs.
    /// - Throws: ``Refusal`` when the question budget is spent, the term does
    ///   not occur in the transcript, or the question is empty or too long.
    @discardableResult
    public func ask(about term: String, question: String, context: String? = nil) throws -> ReviewQuestion {
        let term = TermCorrector.normalized(term)
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.count <= TermCorrector.maximumLength else {
            throw Refusal("the term must have 1-\(TermCorrector.maximumLength) characters")
        }
        guard !text.isEmpty, text.count <= Self.maximumQuestionLength else {
            throw Refusal("the question must have 1-\(Self.maximumQuestionLength) characters")
        }
        let found = contexts(of: term, limit: 1)
        guard let first = found.first else { throw Refusal("\"\(term)\" does not occur in the transcript") }
        let excerpt = Transcript.oneLine(context ?? first)
        return try state.withLock { state in
            if let existing = state.questions.first(where: { TermGlossary.key($0.term) == TermGlossary.key(term) }) {
                return existing
            }
            guard state.questions.count < limits.maxQuestions else {
                throw Refusal(
                    "no more questions allowed in this review (limit \(limits.maxQuestions)); "
                        + "correct the term if you are sure, or leave it as it is")
            }
            let asked = ReviewQuestion(
                id: "q\(state.questions.count + 1)", term: term,
                context: excerpt.count > 240 ? String(excerpt.prefix(239)) + "…" : excerpt, text: text,
                askedAt: now().roundedToMilliseconds)
            state.questions.append(asked)
            return asked
        }
    }

    /// Searches the profile's knowledge base (read-only).
    /// - Throws: ``Refusal`` when there is no knowledge base or the search budget is spent.
    public func search(_ query: String, limit: Int = 5) async throws -> [BrainSearchHit] {
        guard let searcher else { throw Refusal("this profile has no knowledge base to search") }
        try state.withLock { state in
            guard state.searches < limits.maxSearches else {
                throw Refusal("no more searches allowed in this review (limit \(limits.maxSearches))")
            }
            state.searches += 1
        }
        return try await searcher.search(query, limit: min(max(limit, 1), limits.maxSearchHits))
    }
}

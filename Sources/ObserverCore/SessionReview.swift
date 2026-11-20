import Foundation

/// A question the review asks the user about a term it could not settle.
public struct ReviewQuestion: Codable, Sendable, Equatable, Identifiable {
    public enum State: String, Codable, Sendable {
        case open
        /// The user answered (``ReviewQuestion/answer`` holds the answer).
        case answered
        /// The user (or the agent on the user's word) set it aside without an answer.
        case dismissed
    }

    /// `q1`, `q2`, … in the order asked; unique within the session.
    public var id: String
    /// The term as it appears in the transcript.
    public var term: String
    /// A short excerpt of the transcript around the term.
    public var context: String
    /// The question, in the user's words of choice (the reviewer writes it).
    public var text: String
    public var state: State
    public var answer: String?
    public var askedAt: Date
    public var answeredAt: Date?

    public init(
        id: String, term: String, context: String, text: String, state: State = .open, answer: String? = nil,
        askedAt: Date, answeredAt: Date? = nil
    ) {
        self.id = id
        self.term = term
        self.context = context
        self.text = text
        self.state = state
        self.answer = answer
        self.askedAt = askedAt
        self.answeredAt = answeredAt
    }

    public var isOpen: Bool { state == .open }
}

/// One correction applied to the session: `wrong` was replaced by `right`.
public struct ReviewCorrection: Codable, Sendable, Equatable {
    public var wrong: String
    public var right: String
    public var source: CorrectionSource
    /// Replacements made in the transcript's text.
    public var count: Int
    /// Replacements made in `notes.json` (only when the session was already summarised).
    public var notesCount: Int
    /// The question this correction answers, if any.
    public var questionID: String?
    public var at: Date

    public init(
        wrong: String, right: String, source: CorrectionSource, count: Int, notesCount: Int = 0,
        questionID: String? = nil, at: Date
    ) {
        self.wrong = wrong
        self.right = right
        self.source = source
        self.count = count
        self.notesCount = notesCount
        self.questionID = questionID
        self.at = at
    }
}

/// Why a review with open questions no longer holds the session back.
public struct ReviewRelease: Codable, Sendable, Equatable {
    public enum Reason: String, Codable, Sendable {
        /// The user said "send it as it is".
        case sentAsIs
        /// The wait (`review.autoIngestHours`) ran out.
        case deadlinePassed
    }

    public var reason: Reason
    public var at: Date

    public init(reason: Reason, at: Date) {
        self.reason = reason
        self.at = at
    }
}

/// The contents of `review.json` in a meeting's session directory: what the
/// review of the transcript did and what it asks the user.
///
/// Written by the `reviewed` stage after the reviewer finishes, and by
/// ``ReviewActions`` when the user answers. Every correction applied to the
/// transcript is listed in ``corrections``; the transcript as transcribed is
/// kept in `transcript.transcribed.json` (``ReviewFiles``) so a review can
/// start over.
public struct SessionReview: Codable, Sendable, Equatable {
    public static let fileName = "review.json"
    public static let currentVersion = 1

    public var version: Int
    public var sessionID: SessionID
    /// The model that reviewed; nil when no reviewer ran (only the glossary was applied).
    public var model: String?
    public var reviewedAt: Date
    /// The reviewer's first message to the user: what it did and what it asks.
    public var message: String
    public var questions: [ReviewQuestion]
    public var corrections: [ReviewCorrection]
    /// Until when the session waits for answers; nil = it does not wait.
    public var deadline: Date?
    /// Set when the session went on although questions were open.
    public var release: ReviewRelease?

    public init(
        sessionID: SessionID, model: String?, reviewedAt: Date, message: String, questions: [ReviewQuestion] = [],
        corrections: [ReviewCorrection] = [], deadline: Date? = nil, release: ReviewRelease? = nil
    ) {
        version = Self.currentVersion
        self.sessionID = sessionID
        self.model = model
        self.reviewedAt = reviewedAt
        self.message = message
        self.questions = questions
        self.corrections = corrections
        self.deadline = deadline
        self.release = release
    }

    public var openQuestions: [ReviewQuestion] { questions.filter(\.isOpen) }

    public func question(_ id: String) -> ReviewQuestion? { questions.first { $0.id == id } }

    /// Whether the session is still held back waiting for answers at `now`:
    /// questions are open, the session was not released, `waits` (the current
    /// `review.autoIngestHours` is not 0) and the deadline has not passed.
    public func isWaiting(at now: Date, waits: Bool = true) -> Bool {
        guard waits, !openQuestions.isEmpty, release == nil, let deadline else { return false }
        return now < deadline
    }

    /// The digest kept in `meta.json`.
    public var summary: ReviewSummary {
        ReviewSummary(
            openQuestions: openQuestions.count, questions: questions.count, corrections: corrections.count,
            deadline: deadline, released: release?.reason)
    }

    public func encoded() throws -> Data { try SessionMeta.encoder.encode(self) }

    /// The review in `directory`, or nil when there is none.
    public static func load(from directory: URL) throws -> SessionReview? {
        let url = directory.appending(path: fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return try SessionMeta.decoder.decode(SessionReview.self, from: data)
    }

    /// Writes `review.json` atomically.
    public func write(to directory: URL) throws {
        try writeAtomically(try encoded(), to: directory.appending(path: Self.fileName))
    }
}

/// What a session list needs to know about a review, stored in `meta.json`
/// (``SessionMeta/review``) and updated with every write of `review.json`.
public struct ReviewSummary: Codable, Sendable, Equatable {
    public var openQuestions: Int
    public var questions: Int
    public var corrections: Int
    public var deadline: Date?
    public var released: ReviewRelease.Reason?

    public init(openQuestions: Int, questions: Int, corrections: Int, deadline: Date?, released: ReviewRelease.Reason?) {
        self.openQuestions = openQuestions
        self.questions = questions
        self.corrections = corrections
        self.deadline = deadline
        self.released = released
    }

    /// The review asks the user something: questions are open and the user did
    /// not say "send it as it is". True also after the deadline passed or with
    /// `autoIngestHours` 0, because answers still update the page.
    public var needsInput: Bool { openQuestions > 0 && released != .sentAsIs }

    /// Whether the session is held back at `now` (see ``SessionReview/isWaiting(at:waits:)``).
    public func isWaiting(at now: Date, waits: Bool = true) -> Bool {
        guard waits, openQuestions > 0, released == nil, let deadline else { return false }
        return now < deadline
    }
}

/// The review's files in a session directory.
public enum ReviewFiles {
    /// The transcript as transcribed, saved before the first correction.
    public static let transcribedFileName = "transcript.transcribed.json"
    /// The review chat's thread (written by ObserverAgent's `ReviewChat`); it
    /// belongs to one review and goes when the review goes.
    public static let chatFileName = "review-chat.json"

    /// Saves `transcript.json` as `transcript.transcribed.json` unless that
    /// copy exists already (it is made once, before the first correction).
    public static func keepTranscribed(in directory: URL) throws {
        let copy = directory.appending(path: transcribedFileName)
        guard !FileManager.default.fileExists(atPath: copy.path) else { return }
        try writeAtomically(try Transcript.load(from: directory).encoded(), to: copy)
    }

    /// The transcript as transcribed, or nil when no correction was ever made.
    public static func transcribed(in directory: URL) throws -> Transcript? {
        let url = directory.appending(path: transcribedFileName)
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(Transcript.self, from: data)
    }

    /// Undoes every correction: the segments' text comes back from
    /// `transcript.transcribed.json`, and `review.json` and the chat are removed. Speaker
    /// names given since transcription are kept when the segments still line
    /// up (same count and start times); otherwise the copy is restored whole.
    public static func startOver(in directory: URL) throws {
        if let original = try transcribed(in: directory) {
            var restored = original
            if let current = try? Transcript.load(from: directory), current.segments.count == original.segments.count,
                zip(current.segments, original.segments).allSatisfy({ $0.start == $1.start })
            {
                restored = current
                for index in restored.segments.indices { restored.segments[index].text = original.segments[index].text }
            }
            try restored.write(to: directory)
        }
        try removeIfPresent(directory.appending(path: SessionReview.fileName))
        try removeIfPresent(directory.appending(path: chatFileName))
    }

    /// Removes the review, its chat and the saved copy (a new transcription replaces them).
    public static func discard(in directory: URL) throws {
        try removeIfPresent(directory.appending(path: SessionReview.fileName))
        try removeIfPresent(directory.appending(path: chatFileName))
        try removeIfPresent(directory.appending(path: transcribedFileName))
    }

    private static func removeIfPresent(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}

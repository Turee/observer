import Foundation

/// What a ``ReviewActions`` call did.
public struct ReviewChange: Sendable, Equatable {
    /// The review after the change.
    public var review: SessionReview
    /// Replacements made in the transcript (corrections only).
    public var replacements: Int
    /// Replacements made in `notes.json` (corrections of a summarised session only).
    public var notesReplacements: Int
    /// The glossary entry added or updated (corrections only).
    public var glossaryEntry: GlossaryEntry?
    /// The glossary entry a correction undid and removed (see
    /// ``ReviewActions/correct(profile:session:wrong:right:source:question:addToGlossary:)``).
    public var glossaryRemoved: GlossaryEntry?
    /// Session files rewritten.
    public var updatedFiles: [String]
    /// After a line edit: the lines to show the agent, with their anchors as
    /// they are now (the changed transcript lines, or the whole summary).
    public var lines: [HashLine] = []
    /// After a summary edit: lines replaced, deleted and added.
    public var summaryEdits = NotesLines.Counts()
    /// True when this call set a stage back to pending: the review stopped
    /// waiting (`reviewed` was blocked), or the page must be sent again
    /// (`ingested` was done). Queue the session for processing
    /// (``Pipeline/process(profile:session:from:onEvent:)``) when true.
    public var needsProcessing: Bool

    public init(
        review: SessionReview, replacements: Int = 0, notesReplacements: Int = 0, glossaryEntry: GlossaryEntry? = nil,
        updatedFiles: [String] = [], needsProcessing: Bool
    ) {
        self.review = review
        self.replacements = replacements
        self.notesReplacements = notesReplacements
        self.glossaryEntry = glossaryEntry
        self.updatedFiles = updatedFiles
        self.needsProcessing = needsProcessing
    }
}

/// What the review chat and the UI do with a reviewed meeting: answer or
/// dismiss a question, save a correction, or release the session ("send it as
/// it is").
///
/// Every change holds the pipeline lock (like ``SpeakerNaming``), works in one
/// profile only, and keeps `review.json` and ``SessionMeta/review`` in step.
/// Afterwards:
/// - a session whose review was waiting (`reviewed` blocked) and no longer
///   waits (no open question left, or released) gets `reviewed` pending;
/// - a session whose page was already written (`ingested` done) and whose
///   transcript or notes changed gets `ingested` pending (and a re-rendered
///   `page.md`), so the next run updates the same gbrain page.
///
/// ``ReviewChange/needsProcessing`` says when either happened.
public struct ReviewActions: Sendable {
    public let paths: ObserverPaths
    public let config: ObserverConfig
    public var timeZone: TimeZone
    public var now: @Sendable () -> Date

    public init(
        paths: ObserverPaths, config: ObserverConfig, timeZone: TimeZone = .current,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.paths = paths
        self.config = config
        self.timeZone = timeZone
        self.now = now
    }

    /// The session's review, or nil when it has not been reviewed. Reads only (no lock).
    public func review(profile: ProfileID, session: SessionID) throws -> SessionReview? {
        let store = SessionStore(paths: paths)
        let meta = try store.load(profile: profile, id: session)
        guard let review = try SessionReview.load(from: store.directory(for: meta)) else { return nil }
        guard review.sessionID == meta.id else {
            throw ObserverError.isolationViolation("\(SessionReview.fileName) belongs to session \(review.sessionID)")
        }
        return review
    }

    /// The first message of a review that ``open(profile:session:)`` made.
    public static let openedMessage =
        "This meeting's transcript was not reviewed automatically. Ask me to look through it, or tell me what it "
        + "got wrong: I can correct terms and lines in the transcript and edit the summary. A meeting that is "
        + "already in gbrain gets its page updated."

    /// The empty review to talk about when a meeting has none: no reviewer
    /// ran, nothing was corrected or asked. Nil unless the session is a meeting
    /// with a transcript whose `reviewed` stage is done (it was processed
    /// before the review existed, the review was off, or no reviewer was
    /// configured). While the stage has not run, a review made here would stop
    /// the reviewer from running, so there is none. Reads only (no lock); the
    /// same session gives the same review until ``open(profile:session:)`` saves it.
    public func unreviewed(profile: ProfileID, session: SessionID) throws -> SessionReview? {
        let store = SessionStore(paths: paths)
        return Self.unreviewed(try store.load(profile: profile, id: session), directory: store.directory(profile: profile, id: session))
    }

    private static func unreviewed(_ meta: SessionMeta, directory: URL) -> SessionReview? {
        guard meta.kind == .meeting, meta.status.reviewed.state == .done,
            FileManager.default.fileExists(atPath: directory.appending(path: Transcript.fileName).path)
        else { return nil }
        return SessionReview(
            sessionID: meta.id, model: nil,
            reviewedAt: (meta.status.reviewed.timestamp ?? meta.startedAt).roundedToMilliseconds, message: openedMessage)
    }

    /// The session's review, for the chat to work on: the one on disk, or,
    /// for a meeting that went past the review without one, the empty review of
    /// ``unreviewed(profile:session:)``, which is saved now so answers and
    /// corrections have a `review.json` to go into. Throws
    /// ``ObserverError/notFound(_:)`` when the meeting cannot be talked about yet.
    public func open(profile: ProfileID, session: SessionID) async throws -> SessionReview {
        if let review = try review(profile: profile, session: session) { return review }
        return try await Pipeline.exclusively(paths: paths) {
            // Read again under the lock: a pipeline run may have reviewed it meanwhile.
            if let review = try review(profile: profile, session: session) { return review }
            let store = SessionStore(paths: paths)
            let meta = try store.load(profile: profile, id: session)
            guard let review = Self.unreviewed(meta, directory: store.directory(for: meta)) else {
                throw ObserverError.notFound("session \(session) has no review to talk about yet")
            }
            try ReviewFiles.save(review, meta: meta, paths: paths)
            return review
        }
    }

    /// The profile's glossary.
    public func glossary(profile: ProfileID) -> TermGlossary { TermGlossary(paths: paths, profile: profile) }

    /// Records the user's answer to question `id` (the question is then no
    /// longer open). The answer is kept as text; apply what it means with
    /// ``correct(profile:session:wrong:right:source:question:addToGlossary:)``.
    public func answer(profile: ProfileID, session: SessionID, question id: String, answer: String) async throws
        -> ReviewChange
    {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ObserverError.invalidValue("the answer is empty") }
        return try await change(profile: profile, session: session) { review, _, _ in
            try close(id, in: &review, as: .answered, answer: text)
            return ReviewChange(review: review, needsProcessing: false)
        }
    }

    /// Sets question `id` aside without an answer.
    public func dismiss(profile: ProfileID, session: SessionID, question id: String) async throws -> ReviewChange {
        try await change(profile: profile, session: session) { review, _, _ in
            try close(id, in: &review, as: .dismissed, answer: nil)
            return ReviewChange(review: review, needsProcessing: false)
        }
    }

    /// Replaces `wrong` with `right` in the transcript and, when the session
    /// is summarised, in `notes.json`/`summary.md`; records the correction in
    /// `review.json`; and (by default) adds it to the profile's glossary so
    /// later meetings are corrected too. With `question`, that question is
    /// answered with `right`.
    ///
    /// A correction that changes nothing (the term does not occur) is still
    /// recorded and added to the glossary; ``ReviewChange/replacements`` is 0.
    ///
    /// A correction that undoes an earlier one (its wrong form is the right
    /// form of a correction in this review or in the glossary) puts the heard
    /// form back in this session and is never added to the glossary: that
    /// would rewrite every right form in later meetings. The glossary entry it
    /// reverses exactly (`right → wrong` after `wrong → right`) is removed
    /// (``ReviewChange/glossaryRemoved``).
    ///
    /// The glossary is changed before any session file, so a glossary that
    /// cannot be read or written leaves the session as it was.
    public func correct(
        profile: ProfileID, session: SessionID, wrong: String, right: String, source: CorrectionSource = .user,
        question: String? = nil, addToGlossary: Bool = true
    ) async throws -> ReviewChange {
        let corrector = try TermCorrector(wrong: wrong, right: right)
        return try await change(profile: profile, session: session) { review, meta, directory in
            if let question { try close(question, in: &review, as: .answered, answer: corrector.right) }
            let glossary = glossary(profile: profile)
            let key = { (term: String) in TermCorrector.normalized(term).lowercased() }
            let entries = addToGlossary ? try glossary.entries() : (try? glossary.entries()) ?? []
            // A correction of a form an earlier correction wrote undoes it, in part at least.
            let undoes =
                entries.contains { key($0.right) == key(corrector.wrong) }
                || review.corrections.contains { key($0.right) == key(corrector.wrong) }
            var removed: GlossaryEntry?
            if let undone = entries.first(where: {
                key($0.wrong) == key(corrector.right) && key($0.right) == key(corrector.wrong)
            }) {
                try glossary.remove(undone.wrong)
                removed = undone
            }
            let entry =
                addToGlossary && !undoes
                ? try glossary.add(
                    wrong: corrector.wrong, right: corrector.right, source: source, session: meta.id, now: now())
                : nil
            var files: [String] = []
            var replacements = 0
            if var transcript = try? Transcript.load(from: directory) {
                replacements = corrector.apply(to: &transcript)
                if replacements > 0 {
                    try ReviewFiles.keepTranscribed(in: directory)
                    try transcript.write(to: directory)
                    files += [Transcript.fileName, Transcript.markdownFileName]
                }
            }
            var notesReplacements = 0
            if var notesFile = try? NotesFile.load(from: directory) {
                notesReplacements = corrector.apply(to: &notesFile.notes)
                if notesReplacements > 0 {
                    try notesFile.write(to: directory, userDisplayName: config.userDisplayName)
                    files += [NotesFile.fileName, NotesFile.summaryFileName]
                }
            }
            review.corrections.append(
                ReviewCorrection(
                    wrong: corrector.wrong, right: corrector.right, source: source, count: replacements,
                    notesCount: notesReplacements, questionID: question, at: now().roundedToMilliseconds))
            var change = ReviewChange(
                review: review, replacements: replacements, notesReplacements: notesReplacements, glossaryEntry: entry,
                updatedFiles: files, needsProcessing: false)
            change.glossaryRemoved = removed
            return change
        }
    }

    /// Replaces the text of transcript lines the agent names by anchor
    /// (``Transcript/apply(_:)``): all of them, or none when an anchor is stale.
    /// The summary is not touched. ``ReviewChange/replacements`` is the number
    /// of lines that changed and ``ReviewChange/lines`` those lines as they are now.
    public func editTranscript(profile: ProfileID, session: SessionID, edits: [LineEdit]) async throws -> ReviewChange {
        try await change(profile: profile, session: session) { review, _, directory in
            var transcript = try Transcript.load(from: directory)
            let changed = try transcript.apply(edits)
            var files: [String] = []
            if !changed.isEmpty {
                try ReviewFiles.keepTranscribed(in: directory)
                try transcript.write(to: directory)
                files = [Transcript.fileName, Transcript.markdownFileName]
            }
            let lines = transcript.hashLines()
            var change = ReviewChange(review: review, replacements: changed.count, updatedFiles: files, needsProcessing: false)
            change.lines = changed.map { lines[$0] }
            return change
        }
    }

    /// The meeting's summary as hash-anchored lines (``NotesLines``), or nil
    /// when it has not been summarised. Reads only (no lock).
    public func summaryLines(profile: ProfileID, session: SessionID) throws -> [HashLine]? {
        let store = SessionStore(paths: paths)
        let directory = store.directory(for: try store.load(profile: profile, id: session))
        guard FileManager.default.fileExists(atPath: directory.appending(path: NotesFile.fileName).path) else { return nil }
        return NotesLines.hashLines(try NotesFile.load(from: directory).notes)
    }

    /// Edits the summary's lines (``NotesLines/apply(_:to:)``): all edits, or
    /// none when an anchor is stale or a line does not parse. `notes.json` and
    /// `summary.md` are rewritten; the transcript is not touched.
    /// ``ReviewChange/lines`` is the whole summary afterwards.
    public func editSummary(profile: ProfileID, session: SessionID, edits: [LineEdit]) async throws -> ReviewChange {
        try await change(profile: profile, session: session) { review, _, directory in
            guard FileManager.default.fileExists(atPath: directory.appending(path: NotesFile.fileName).path) else {
                throw ObserverError.notFound("the meeting has no summary yet: it is written when the meeting is processed")
            }
            var file = try NotesFile.load(from: directory)
            let before = file.notes
            var notes = before
            let counts = try NotesLines.apply(edits, to: &notes)
            file.notes = notes.sanitized()
            var files: [String] = []
            if file.notes != before {
                try file.write(to: directory, userDisplayName: config.userDisplayName)
                files = [NotesFile.fileName, NotesFile.summaryFileName]
            }
            var change = ReviewChange(
                review: review, notesReplacements: files.isEmpty ? 0 : max(1, counts.total),
                updatedFiles: files, needsProcessing: false)
            change.lines = NotesLines.hashLines(file.notes)
            change.summaryEdits = counts
            return change
        }
    }

    /// "Send it as it is": the session stops waiting for answers. Open
    /// questions stay answerable.
    public func release(profile: ProfileID, session: SessionID) async throws -> ReviewChange {
        try await change(profile: profile, session: session) { review, _, _ in
            if review.release == nil { review.release = ReviewRelease(reason: .sentAsIs, at: now().roundedToMilliseconds) }
            return ReviewChange(review: review, needsProcessing: false)
        }
    }

    // MARK: Internals

    private func close(_ id: String, in review: inout SessionReview, as state: ReviewQuestion.State, answer: String?)
        throws
    {
        guard let index = review.questions.firstIndex(where: { $0.id == id }) else {
            let known = review.questions.map(\.id).joined(separator: ", ")
            throw ObserverError.notFound("the review has no question \(id) (questions: \(known.isEmpty ? "none" : known))")
        }
        review.questions[index].state = state
        review.questions[index].answer = answer
        review.questions[index].answeredAt = now().roundedToMilliseconds
    }

    /// Loads the review under the pipeline lock, applies `body`, saves the
    /// review and moves the stages on (see the type's documentation).
    private func change(
        profile: ProfileID, session: SessionID,
        _ body: @escaping @Sendable (inout SessionReview, SessionMeta, URL) throws -> ReviewChange
    ) async throws -> ReviewChange {
        try await Pipeline.exclusively(paths: paths) {
            let store = SessionStore(paths: paths)
            let meta = try store.load(profile: profile, id: session)
            guard meta.kind == .meeting else { throw ObserverError.invalidValue("session \(session) is not a meeting") }
            let directory = store.directory(for: meta)
            guard var review = try SessionReview.load(from: directory) else {
                throw ObserverError.notFound("session \(session) has not been reviewed (no \(SessionReview.fileName))")
            }
            guard review.sessionID == meta.id else {
                throw ObserverError.isolationViolation("\(SessionReview.fileName) belongs to session \(review.sessionID)")
            }
            var result = try body(&review, meta, directory)
            try review.write(to: directory)
            result.review = review

            let textChanged = result.replacements > 0 || result.notesReplacements > 0
            let stillWaiting = review.isWaiting(at: now(), waits: config.review.waitSeconds != nil)
            let current = try store.load(profile: profile, id: session)
            if textChanged, let slug = current.pageSlug,
                let transcript = try? Transcript.load(from: directory), let notes = try? NotesFile.load(from: directory)
            {
                let page = PageRenderer(userDisplayName: config.userDisplayName, timeZone: timeZone).meetingPage(
                    meta: current, notes: notes.notes, transcript: transcript, slug: slug)
                try writeAtomically(Data(page.markdown.utf8), to: directory.appending(path: Pipeline.pageFileName))
                result.updatedFiles.append(Pipeline.pageFileName)
            }
            _ = try store.update(profile: profile, id: session) { meta in
                meta.review = review.summary
                if meta.status.reviewed.state == .blocked, !stillWaiting {
                    meta.mark(.reviewed, .pending, error: "review answered: continue")
                    result.needsProcessing = true
                }
                if textChanged, meta.status.ingested.state == .done {
                    meta.mark(.ingested, .pending, error: "review corrections: update the page")
                    result.needsProcessing = true
                }
            }
            result.updatedFiles.insert(SessionReview.fileName, at: 0)
            return result
        }
    }
}

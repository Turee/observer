import Foundation

/// The `reviewed` stage: checks a meeting's transcript for misrecognised terms
/// before it is summarised.
///
/// 1. Disabled (`review.enabled` false), not a meeting, or an empty transcript:
///    done with a note.
/// 2. First run: the profile's glossary is applied, then the reviewer (if
///    any) works on the transcript through a ``ReviewWorkspace``. The corrected
///    transcript (after saving the transcript as transcribed once) and
///    `review.json` are written, and ``SessionMeta/review`` is updated. A
///    reviewer that throws fails the stage and nothing is written. Without a
///    reviewer only the glossary is applied.
/// 3. Then, and on every later run (the reviewer is never called again):
///    - no open questions: done;
///    - open questions, not released, `review.autoIngestHours` not 0 and the
///      deadline not passed: `blocked` with a message that says how many
///      answers it waits for and until when; the run ends normally;
///    - deadline passed: the review is released (`deadlinePassed`) and done;
///    - released by the user, or not waiting (0 hours): done, the questions
///      stay open and answerable.
struct ReviewStage {
    let pipeline: Pipeline

    func run(
        meta: SessionMeta, profile: Profile, directory: URL, report: @escaping @Sendable (Double?, String) -> Void
    ) async throws -> String? {
        let config = pipeline.config.review
        guard config.enabled else { return "review disabled" }
        guard meta.kind == .meeting else { return "not a meeting: nothing to review" }
        if var review = try SessionReview.load(from: directory) {
            return try settle(&review, meta: meta, directory: directory)
        }
        let transcript = try Transcript.load(from: directory)
        guard !transcript.segments.isEmpty else { return "empty transcript: nothing to review" }

        let glossary = try TermGlossary(paths: pipeline.paths, profile: meta.profileID).entries()
        let search: (any BrainSearching)? = try? pipeline.services.brain.searcher(for: profile)
        let workspace = ReviewWorkspace(
            transcript: transcript, limits: ReviewWorkspace.Limits(maxQuestions: config.maxQuestions), search: search,
            now: pipeline.now)
        for entry in glossary {
            // An entry whose term does not occur is simply not used.
            _ = try? workspace.correct(entry.wrong, to: entry.right, source: .glossary)
        }
        let fromGlossary = workspace.corrections.count
        if !glossary.isEmpty { report(nil, "glossary: \(fromGlossary) term(s) corrected") }

        let message: String
        let model: String?
        if let reviewer = pipeline.services.reviewer {
            report(nil, "reviewing \(transcript.wordCount) words with \(reviewer.modelName)")
            let request = ReviewRequest(
                meta: meta, directory: directory, profile: profile, glossary: glossary,
                userDisplayName: pipeline.config.userDisplayName, limits: workspace.limits)
            message = try await reviewer.review(request, in: workspace, progress: { report(nil, $0) }).message
            model = reviewer.modelName
        } else {
            guard fromGlossary > 0 else { return "no reviewer configured" }
            message = "Corrected \(fromGlossary) term(s) from the glossary."
            model = nil
        }

        let now = pipeline.now().roundedToMilliseconds
        let questions = workspace.questions
        var review = SessionReview(
            sessionID: meta.id, model: model, reviewedAt: now, message: message, questions: questions,
            corrections: workspace.corrections,
            deadline: questions.isEmpty ? nil : config.waitSeconds.map { now.addingTimeInterval($0) })
        if !review.corrections.isEmpty {
            try ReviewFiles.keepTranscribed(in: directory)
            try workspace.transcript.write(to: directory)
        }
        try ReviewFiles.save(review, meta: meta, paths: pipeline.paths)
        var note = try settle(&review, meta: meta, directory: directory)
        if model == nil { note = "no reviewer configured; " + note }
        return note
    }

    /// Decides whether the reviewed session goes on (returns the stage note) or
    /// waits (throws ``StageBlocked``). Records a passed deadline.
    private func settle(_ review: inout SessionReview, meta: SessionMeta, directory: URL) throws -> String {
        let corrected = "\(review.corrections.count) correction(s)"
        let open = review.openQuestions.count
        guard open > 0 else {
            let asked = review.questions.count
            return asked == 0 ? "\(corrected), no questions" : "\(corrected), \(asked) question(s) settled"
        }
        if let release = review.release {
            let why = release.reason == .sentAsIs ? "sent as it is" : "the wait ran out"
            return "\(corrected), \(open) question(s) left open (\(why))"
        }
        guard pipeline.config.review.waitSeconds != nil, let deadline = review.deadline else {
            return "\(corrected), \(open) question(s) open; answers will update the page"
        }
        let now = pipeline.now()
        if now < deadline {
            throw StageBlocked(
                message: "waiting for \(open) answer(s) until \(Self.clockText(deadline, timeZone: pipeline.timeZone)); "
                    + "answer in the review chat, or send it as it is (observer review \(meta.id) --send)")
        }
        review.release = ReviewRelease(reason: .deadlinePassed, at: now.roundedToMilliseconds)
        try ReviewFiles.save(review, meta: meta, paths: pipeline.paths)
        return "\(corrected), \(open) question(s) left open (the wait ran out)"
    }

    /// `2026-11-20 17:30` in `timeZone`.
    static func clockText(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

extension ReviewFiles {
    /// Writes `review.json` and its digest in `meta.json`.
    static func save(_ review: SessionReview, meta: SessionMeta, paths: ObserverPaths) throws {
        let store = SessionStore(paths: paths)
        try review.write(to: store.directory(for: meta))
        _ = try store.update(profile: meta.profileID, id: meta.id) { $0.review = review.summary }
    }
}

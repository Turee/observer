import ArgumentParser
import Foundation
import ObserverAgent
import ObserverCore
import ObserverLive

struct ReviewCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "review",
        abstract: "Show a meeting's transcript review: state, deadline, questions and corrections.",
        discussion: """
            After transcription a reviewer corrects misrecognised terms (from the profile's glossary and its memory engine) \
            and asks about the ones it cannot settle. While questions are open the session waits, until they are \
            answered, --send is given, or review.autoIngestHours pass. --send releases the session ("send it as it \
            is"); run `observer process <session>` afterwards (the app does this itself). Answers given later still \
            correct the transcript and update the page in the memory engine. `observer process <session> --from reviewed` undoes \
            every correction and reviews again. Talk with the reviewer about its questions with `observer chat \
            <session>`. --dry-run runs the reviewer again on the transcript as transcribed and prints what it would \
            do, without saving anything; its first line is `suspects=N corrections.glossary=N corrections.gbrain=N \
            corrections.agent=N questions=N seconds=S`.
            """)
    @Argument(help: "Session id, \"latest\" or a unique part of the id.") var session: String
    @Option(help: "Profile id (default: the active profile).") var profile: String?
    @Flag(help: "Send it as it is: stop waiting for answers.") var send = false
    @Flag(help: "Run the reviewer without saving anything and print what it would do.") var dryRun = false

    func validate() throws {
        if send && dryRun { throw ValidationError("give --send or --dry-run, not both") }
    }

    func run() async throws {
        let (_, config) = try loadConfig()
        let profile = try resolveProfile(profile, in: config)
        let paths = paths()
        let meta = try resolveSession(session, profile: profile.id, store: SessionStore(paths: paths))
        if dryRun {
            try await Self.dryRun(meta: meta, profile: profile, config: config, paths: paths)
            return
        }
        let actions = ReviewActions(paths: paths, config: config)
        var review: SessionReview
        do {
            if send {
                let change = try await actions.release(profile: profile.id, session: meta.id)
                review = change.review
                print("released: \(meta.id) no longer waits for answers")
                if change.needsProcessing { print("run `observer process \(meta.id)` to summarise and send it") }
            } else {
                guard let found = try actions.review(profile: profile.id, session: meta.id) else {
                    let state = meta.status.reviewed
                    print("\(meta.id): not reviewed (reviewed=\(state.state.rawValue)\(state.error.map { " — \($0)" } ?? ""))")
                    return
                }
                review = found
            }
        } catch {
            throw CLIError("\(error)")
        }
        let current = try SessionStore(paths: paths).load(profile: profile.id, id: meta.id)
        for line in Self.describe(review, status: current.status.reviewed, config: config) { print(line) }
    }

    /// The review as lines of text.
    static func describe(_ review: SessionReview, status: StageStatus, config: ObserverConfig, now: Date = Date())
        -> [String]
    {
        var lines = ["session   \(review.sessionID)"]
        var state = "reviewed=\(status.state.rawValue)"
        if review.isWaiting(at: now, waits: config.review.waitSeconds != nil) {
            state += ", waiting for \(review.openQuestions.count) answer(s)"
        } else if let release = review.release {
            state += release.reason == .sentAsIs ? ", sent as it is" : ", the wait ran out"
        }
        lines.append("state     \(state)")
        lines.append("reviewed  \(review.reviewedAt.formatted(.iso8601)) by \(review.model ?? "the glossary only")")
        if let deadline = review.deadline { lines.append("deadline  \(deadline.formatted(.iso8601))") }
        if !review.message.isEmpty {
            lines.append("message")
            lines += review.message.split(separator: "\n", omittingEmptySubsequences: false).map { "  \($0)" }
        }
        lines.append("questions \(review.questions.count) (\(review.openQuestions.count) open)")
        for question in review.questions {
            var line = "  \(question.id) [\(question.state.rawValue)] \(question.term): \(question.text)"
            if let answer = question.answer { line += " → \(answer)" }
            lines.append(line)
            lines.append("      \(question.context)")
        }
        lines.append("corrections \(review.corrections.count)")
        for correction in review.corrections {
            var line = "  \(correction.wrong) → \(correction.right) (\(correction.source.rawValue), \(correction.count) place(s)"
            if correction.notesCount > 0 { line += ", \(correction.notesCount) in the notes" }
            lines.append(line + ")")
        }
        return lines
    }

    /// Runs the reviewer on an in-memory copy of the transcript as transcribed
    /// (after the glossary) and prints the counts, then the details. Writes
    /// nothing; gbrain is only searched.
    static func dryRun(meta: SessionMeta, profile: Profile, config: ObserverConfig, paths: ObserverPaths) async throws {
        guard meta.kind == .meeting else { throw CLIError("\(meta.id) is not a meeting: nothing to review") }
        let directory = SessionStore(paths: paths).directory(for: meta)
        let transcript: Transcript
        do {
            transcript = try ReviewFiles.transcribed(in: directory) ?? Transcript.load(from: directory)
        } catch {
            throw CLIError("\(meta.id) has no transcript yet: \(error)")
        }
        let glossary = try TermGlossary(paths: paths, profile: profile.id).entries()
        let search: (any BrainSearching)? = try? brainBackend().searcher(for: profile)
        let workspace = ReviewWorkspace(
            transcript: transcript, limits: ReviewWorkspace.Limits(maxQuestions: config.review.maxQuestions),
            search: search)
        for entry in glossary { _ = try? workspace.correct(entry.wrong, to: entry.right, source: .glossary) }
        let reviewer = TranscriptReviewer.live(config: config)
        let request = ReviewRequest(
            meta: meta, directory: directory, profile: profile, glossary: glossary,
            userDisplayName: config.userDisplayName, limits: workspace.limits)
        let report: ReviewReport
        do {
            report = try await reviewer.run(request, in: workspace) { printError("[review] \($0)") }
        } catch {
            throw CLIError("the review failed: \(error)")
        }
        let corrections = workspace.corrections
        func count(_ source: CorrectionSource) -> Int { corrections.filter { $0.source == source }.count }
        print(
            "suspects=\(report.suspects.count) corrections.glossary=\(count(.glossary)) "
                + "corrections.gbrain=\(count(.gbrain)) corrections.agent=\(count(.agent)) "
                + "questions=\(workspace.questions.count) seconds=\(String(format: "%.1f", report.seconds))")
        print("dry run of \(meta.id) with \(reviewer.modelName): \(transcript.wordCount) words in \(report.parts) part(s)"
            + (report.skippedParts > 0 ? ", \(report.skippedParts) part(s) skipped (no usable answer)" : "")
            + (workspace.canSearch ? "" : ", no memory engine to search"))
        print("suspects \(report.suspects.count)")
        for suspect in report.suspects {
            var line = "  \(suspect.heard) (\(suspect.kind), \(suspect.occurrences) place(s))"
            if !suspect.likely.isEmpty { line += " guess \(suspect.likely)" }
            if suspect.known { line += " — a page title in the memory engine, left as it is" }
            print(line)
        }
        print("corrections \(corrections.count)")
        for correction in corrections {
            print("  \(correction.wrong) → \(correction.right) (\(correction.source.rawValue), \(correction.count) place(s))")
        }
        print("questions \(workspace.questions.count)")
        for question in workspace.questions {
            print("  \(question.id) \(question.term): \(question.text)")
            print("      \(question.context)")
        }
        print("message")
        for line in report.outcome.message.split(separator: "\n", omittingEmptySubsequences: false) { print("  \(line)") }
        print("nothing was saved")
    }
}

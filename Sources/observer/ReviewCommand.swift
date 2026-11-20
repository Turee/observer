import ArgumentParser
import Foundation
import ObserverCore

struct ReviewCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "review",
        abstract: "Show a meeting's transcript review: state, deadline, questions and corrections.",
        discussion: """
            After transcription a reviewer corrects misrecognised terms (from the profile's glossary and its gbrain) \
            and asks about the ones it cannot settle. While questions are open the session waits, until they are \
            answered, --send is given, or review.autoIngestHours pass. --send releases the session ("send it as it \
            is"); run `observer process <session>` afterwards (the app does this itself). Answers given later still \
            correct the transcript and update the gbrain page. `observer process <session> --from reviewed` undoes \
            every correction and reviews again.
            """)
    @Argument(help: "Session id, \"latest\" or a unique part of the id.") var session: String
    @Option(help: "Profile id (default: the active profile).") var profile: String?
    @Flag(help: "Send it as it is: stop waiting for answers.") var send = false

    func run() async throws {
        let (_, config) = try loadConfig()
        let profile = try resolveProfile(profile, in: config)
        let paths = paths()
        let meta = try resolveSession(session, profile: profile.id, store: SessionStore(paths: paths))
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
}

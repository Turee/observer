import Foundation
import ObserverAgent
import ObserverCore
import Observation

/// The review chat of one meeting in a session window: the thread, the reply
/// as it streams, a message that failed to send, and "send it as it is".
///
/// After every turn and release it refreshes the session list and the review
/// clock, and queues the session when the change lets it go on or its gbrain
/// page must be updated (``ReviewChatTurn/needsProcessing``). The chat itself
/// never runs the pipeline.
@MainActor
@Observable
public final class ReviewChatModel {
    /// Whether there is a chat to show.
    public enum Availability: Equatable, Sendable {
        case loading
        case ready
        /// No chat, and why (not a meeting, not reviewed yet, …).
        case unavailable(String)
    }

    /// The turn being written: the user's message and the reply so far.
    public struct Pending: Equatable, Sendable {
        public var text: String
        public var reply: String
        public var actions: [String]
    }

    /// A message whose turn failed; it can be sent again.
    public struct Failure: Equatable, Sendable {
        public var text: String
        public var message: String
    }

    public private(set) var availability: Availability = .loading
    public private(set) var messages: [ReviewChatMessage] = []
    public private(set) var review: SessionReview?
    public var draft = ""
    public private(set) var pending: Pending?
    public private(set) var failure: Failure?
    public private(set) var isReleasing = false
    public private(set) var isDeleting = false
    /// A problem that is not a failed message (loading, sending it as it is, deleting).
    public private(set) var error: String?

    public let profile: ProfileID
    public let session: SessionID
    @ObservationIgnored private let app: AppModel

    public init(app: AppModel, profile: ProfileID, session: SessionID) {
        self.app = app
        self.profile = profile
        self.session = session
    }

    public var isSending: Bool { pending != nil }

    public var canSend: Bool {
        availability == .ready && !isSending && !isDeleting
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether there is a conversation to delete: something was written after the review's first message.
    public var canDelete: Bool {
        availability == .ready && !isSending && !isDeleting && (messages.count > 1 || failure != nil)
    }

    /// True when the meeting has no automatic review: nothing was corrected or
    /// asked, and the user says what is wrong.
    public var isUnreviewed: Bool {
        guard let review else { return false }
        return review.model == nil && review.questions.isEmpty && review.corrections.isEmpty
    }

    /// Until when the meeting waits for answers; nil when it does not wait (any more).
    public var waitingUntil: Date? {
        guard let review, review.isWaiting(at: app.services.now(), waits: app.config.review.waitSeconds != nil) else {
            return nil
        }
        return review.deadline
    }

    /// Re-reads the thread. Skipped while a turn runs, so the reply being written stays.
    public func load() async {
        guard !isSending else { return }
        do {
            let thread = try await app.services.reviewChat.thread(profile: profile, session: session, config: app.config)
            guard !isSending else { return }
            messages = thread.messages
            review = thread.review
            availability = .ready
            error = nil
        } catch ObserverError.notFound {
            messages = []
            review = nil
            availability = .unavailable(unavailableReason())
        } catch {
            messages = []
            review = nil
            availability = .unavailable(unavailableReason(error))
        }
    }

    /// Sends the draft.
    public func send() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }
        draft = ""
        await run(text)
    }

    /// Sends the message whose turn failed again.
    public func retry() async {
        guard let failure, !isSending else { return }
        await run(failure.text)
    }

    /// Drops the failed message and puts its text back in the field.
    public func editFailed() {
        guard let failure else { return }
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft = failure.text }
        self.failure = nil
    }

    /// "Send it as it is": the meeting stops waiting and is summarised and sent now.
    public func sendAsItIs() async {
        guard !isReleasing else { return }
        isReleasing = true
        defer { isReleasing = false }
        do {
            let change = try await app.services.reviewChat.release(profile: profile, session: session, config: app.config)
            review = change.review
            error = nil
            if change.needsProcessing { app.queue.enqueue(ProcessingJob(profile: profile, session: session)) }
        } catch {
            self.error = "Could not send it as it is: \(ProcessingQueue.describe(error))"
        }
        app.reloadSessions()
        app.refreshReviewClock()
    }

    /// Deletes the conversation. Corrections, questions and answers stay; the
    /// thread starts again with the review's first message.
    public func deleteChat() async {
        guard canDelete else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            let thread = try await app.services.reviewChat.delete(profile: profile, session: session, config: app.config)
            messages = thread.messages
            review = thread.review
            failure = nil
            error = nil
        } catch {
            self.error = "Could not delete the chat: \(ProcessingQueue.describe(error))"
        }
    }

    // MARK: Internals

    private func run(_ text: String) async {
        failure = nil
        error = nil
        pending = Pending(text: text, reply: "", actions: [])
        let before = currentStatus()
        var turn: ReviewChatTurn?
        var problem: String?
        do {
            for try await event in app.services.reviewChat.send(text, profile: profile, session: session, config: app.config) {
                switch event {
                case .text(let reply): pending?.reply = reply
                case .action(let action): pending?.actions.append(action)
                case .finished(let finished): turn = finished
                }
            }
            if turn == nil { problem = "the reply ended before it was finished" }
        } catch {
            problem = ProcessingQueue.describe(error)
        }
        pending = nil
        if let turn {
            messages += [turn.message, turn.reply]
            review = turn.review
            if turn.needsProcessing { app.queue.enqueue(ProcessingJob(profile: profile, session: session)) }
        } else {
            failure = Failure(text: text, message: problem ?? "unknown error")
            // A change made before the failure stays in review.json: show it, and
            // queue the session if that change let it go on.
            await load()
            queueIfChanged(since: before)
        }
        app.reloadSessions()
        app.refreshReviewClock()
    }

    private func currentStatus() -> SessionStatus? {
        (try? SessionStore(paths: app.paths).load(profile: profile, id: session))?.status
    }

    /// Queues the session when a review change made during a failed turn set
    /// `reviewed` (from blocked) or `ingested` (from done) back to pending,
    /// as ``ReviewChatTurn/needsProcessing`` would have said.
    private func queueIfChanged(since before: SessionStatus?) {
        guard let before, let after = currentStatus() else { return }
        let released = before.reviewed.state == .blocked && after.reviewed.state == .pending
        let pageOutdated = before.ingested.state == .done && after.ingested.state == .pending
        guard released || pageOutdated else { return }
        app.queue.enqueue(ProcessingJob(profile: profile, session: session))
    }

    private func unavailableReason(_ error: (any Error)? = nil) -> String {
        let meta = try? SessionStore(paths: app.paths).load(profile: profile, id: session)
        if let meta, meta.kind != .meeting { return "Only meetings are reviewed: saved threads and notes have no review." }
        if let error { return "The review chat could not be opened: \(ProcessingQueue.describe(error))" }
        guard let meta else { return "This session could not be read." }
        switch meta.status.reviewed.state {
        case .done:
            return "This meeting has no transcript to talk about."
        case .failed:
            return "The review failed: \(meta.status.reviewed.error ?? "unknown error"). Retry processing to review it again."
        default:
            return "The review appears here after the meeting has been transcribed and reviewed."
        }
    }
}

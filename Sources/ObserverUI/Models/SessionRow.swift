import Foundation
import ObserverCore

/// One recent session as the panel lists it.
public struct SessionRow: Identifiable, Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case recording
        case queued(ahead: Int)
        case processing(stage: PipelineStage, fraction: Double?)
        case failed(stage: PipelineStage?, message: String)
        /// The transcript review asks the user something (``ReviewSummary/needsInput``).
        /// `deadline` is set while the meeting waits for the answers: it is
        /// summarised and sent to the memory engine then. nil = it no longer waits, and
        /// answers update the page.
        case needsInput(questions: Int, deadline: Date?)
        /// Transcribed and summarised, but the profile is not connected to its memory engine, so the page was not sent.
        case notConnected(message: String)
        /// Recorded but not processed, and not queued (for example, waiting for a retry).
        case waiting
        /// Being moved to the Trash (it may wait for a run on another session to finish).
        case deleting
        case done
    }

    public var id: SessionID
    public var profile: ProfileID
    public var kind: SessionKind
    public var title: String
    public var startedAt: Date
    /// Recording length; nil for text sessions.
    public var duration: TimeInterval?
    public var status: Status
    public var hasSummary: Bool
    public var hasTranscript: Bool
    /// The meeting has a review (`review.json`).
    public var hasReview: Bool
    /// The meeting has a review chat: it has a review, or it went past the
    /// review without one and has a transcript (see `ReviewActions.unreviewed`).
    public var hasChat: Bool
    /// The review chat has a saved conversation (`review-chat.json`) that can be deleted.
    public var hasConversation: Bool
    public var directory: URL
    /// A text session saved from an image (`source.png`): its `transcribed` stage reads the image.
    public var hasImage = false
    /// The name of the profile's memory engine (``BrainEngines/name(for:)``), for the status text.
    public var brainName = StageText.genericBrain

    /// Builds a row from a session's `meta.json` and the app's live state.
    /// - Parameters:
    ///   - notesTitle: the summary's title, used when the session has none.
    ///   - fileExists: whether a file of the session directory exists (injected for tests).
    ///   - now: the time, for whether a review still waits.
    ///   - reviewWaits: `review.autoIngestHours` is not 0 (``ReviewConfig/waitSeconds``).
    ///   - deleting: the session is being deleted.
    ///   - brainName: the name of the profile's memory engine.
    public static func make(
        meta: SessionMeta, directory: URL, recordingID: SessionID?, position: ProcessingQueue.Position?,
        failure: ProcessingQueue.Failure?, notesTitle: String?, now: Date = Date(), reviewWaits: Bool = true,
        deleting: Bool = false, brainName: String = StageText.genericBrain, fileExists: (String) -> Bool
    ) -> SessionRow {
        SessionRow(
            id: meta.id, profile: meta.profileID, kind: meta.kind,
            title: title(meta: meta, notesTitle: notesTitle), startedAt: meta.startedAt,
            duration: meta.kind.isText ? nil : duration(meta),
            status: status(
                meta: meta, recordingID: recordingID, position: position, failure: failure, now: now,
                reviewWaits: reviewWaits, deleting: deleting),
            hasSummary: fileExists(NotesFile.fileName),
            hasTranscript: fileExists(meta.kind.isText ? Pipeline.sourceFileName : Transcript.fileName),
            hasReview: meta.kind == .meeting && fileExists(SessionReview.fileName),
            hasChat: meta.kind == .meeting
                && (fileExists(SessionReview.fileName)
                    || (meta.status.reviewed.state == .done && fileExists(Transcript.fileName))),
            hasConversation: meta.kind == .meeting && fileExists(ReviewFiles.chatFileName),
            directory: directory,
            hasImage: meta.kind.isText && fileExists(SessionImage.fileName), brainName: brainName)
    }

    static func title(meta: SessionMeta, notesTitle: String?) -> String {
        let own = meta.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return own }
        if let notesTitle, !notesTitle.trimmingCharacters(in: .whitespaces).isEmpty { return notesTitle }
        switch meta.kind {
        case .meeting: return "Meeting at \(Formatting.time(meta.startedAt))"
        case .slackThread: return "Saved thread"
        case .note: return "Note"
        }
    }

    static func duration(_ meta: SessionMeta) -> TimeInterval? {
        if let longest = meta.tracks.map(\.durationSeconds).max(), longest > 0 { return longest }
        return meta.endedAt.map { $0.timeIntervalSince(meta.startedAt) }
    }

    static func status(
        meta: SessionMeta, recordingID: SessionID?, position: ProcessingQueue.Position?,
        failure: ProcessingQueue.Failure?, now: Date = Date(), reviewWaits: Bool = true, deleting: Bool = false
    ) -> Status {
        if meta.id == recordingID { return .recording }
        if deleting { return .deleting }
        switch position {
        case .running(let progress)?: return .processing(stage: progress.stage, fraction: progress.fraction)
        case .queued(let ahead)?: return .queued(ahead: ahead)
        case nil: break
        }
        if let failure { return .failed(stage: failure.stage, message: failure.message) }
        for stage in PipelineStage.allCases where meta.status[stage].state == .failed {
            return .failed(stage: stage, message: meta.status[stage].error ?? "unknown error")
        }
        // Only a session held back by its review, or otherwise finished, says so;
        // one with other unfinished work shows that (and its retry) instead.
        let allDone = Pipeline.stages.allSatisfy({ meta.status[$0].state == .done })
        if meta.kind == .meeting, let review = meta.review, review.needsInput,
            allDone || meta.status.reviewed.state == .blocked
        {
            let deadline = review.isWaiting(at: now, waits: reviewWaits) ? review.deadline : nil
            return .needsInput(questions: review.openQuestions, deadline: deadline)
        }
        if meta.status.ingested.state == .blocked {
            return .notConnected(message: meta.status.ingested.error ?? "not connected to its memory engine")
        }
        if allDone { return .done }
        return .waiting
    }

    /// Short English status for the row.
    public var statusText: String {
        switch status {
        case .recording: "Recording"
        case .queued(let ahead): ahead == 0 ? "Queued" : "Queued (\(ahead) ahead)"
        case .processing(let stage, let fraction):
            StageText.running(stage, image: hasImage, brain: brainName) + (fraction.map { " \(Int(($0 * 100).rounded())) %" } ?? "…")
        case .failed(let stage, _): StageText.failed(stage, image: hasImage, brain: brainName)
        case .needsInput(_, let deadline): deadline == nil ? "Questions open" : "Needs your answers"
        case .notConnected: "Not sent to \(brainName)"
        case .waiting: "Not processed yet"
        case .deleting: "Deleting…"
        case .done: "Done"
        }
    }

    /// The second line under the row's status, if any (the failure message is shown separately).
    public func statusDetail(now: Date) -> String? {
        switch status {
        case .needsInput(let questions, let deadline?):
            "\(Formatting.count(questions, "question")) about the transcript. Sent to \(brainName) \(Formatting.moment(deadline, now: now)) unless you answer first."
        case .needsInput(let questions, nil):
            "\(Formatting.count(questions, "question")) about the transcript still open; answers update the page in \(brainName)."
        case .notConnected: "Connect this profile to \(brainName) in Settings › Profiles, then retry."
        default: nil
        }
    }

    public var needsInput: Bool { if case .needsInput = status { true } else { false } }

    /// The tab a session window opens on: the review chat when the review asks something.
    public var defaultTab: SessionDetailModel.Tab { needsInput && hasReview ? .review : .summary }

    public var isFailed: Bool { if case .failed = status { true } else { false } }

    /// Whether the session can be deleted now: not while it is recorded or
    /// processed (a queued one is taken out of the queue), and not twice.
    public var canDelete: Bool {
        switch status {
        case .recording, .processing, .deleting: false
        default: true
        }
    }
    public var canRetry: Bool {
        switch status {
        // A recording that failed has nothing to process.
        case .failed(let stage, _): stage != .recorded
        case .waiting, .notConnected: true
        // Waiting for answers: a retry would only wait again. Answer or send it as it is instead.
        case .needsInput: false
        default: false
        }
    }
}

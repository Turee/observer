import Foundation
import ObserverCore
import Observation

/// One session to run through the pipeline.
public struct ProcessingJob: Hashable, Sendable {
    public var profile: ProfileID
    public var session: SessionID
    /// Re-run from this stage (nil = resume where the session left off).
    public var from: PipelineStage?

    public init(profile: ProfileID, session: SessionID, from: PipelineStage? = nil) {
        self.profile = profile
        self.session = session
        self.from = from
    }
}

/// Processes stopped recordings and saved threads one at a time, in the order
/// they were queued, in the background.
///
/// The model servers take one request at a time, so jobs never overlap. While
/// the queue is busy it holds an activity that keeps App Nap and idle sleep
/// away. A failure is remembered per session (with the stage and message) until
/// the session is queued again.
@MainActor
@Observable
public final class ProcessingQueue {
    /// The job being processed and its latest progress report.
    public struct Progress: Equatable, Sendable {
        public var job: ProcessingJob
        public var stage: PipelineStage
        public var fraction: Double?
        public var message: String
    }

    /// Why a session's last processing run failed.
    public struct Failure: Equatable, Sendable {
        public var stage: PipelineStage?
        public var message: String
    }

    /// Where a session stands in the queue.
    public enum Position: Equatable, Sendable {
        /// Waiting; `ahead` jobs come first (including the running one).
        case queued(ahead: Int)
        case running(Progress)
    }

    public private(set) var pending: [ProcessingJob] = []
    public private(set) var current: Progress?
    public private(set) var failures: [SessionID: Failure] = [:]
    /// Warnings reported while processing (for example, diarization fell back to the whole track).
    public private(set) var warnings: [SessionID: [String]] = [:]

    /// Called on the main actor whenever a session's processing state changes.
    @ObservationIgnored public var onChange: (@MainActor (SessionID) -> Void)?
    /// Called after a session was processed completely.
    @ObservationIgnored public var onFinished: (@MainActor (SessionMeta) -> Void)?
    /// Called after a session failed.
    @ObservationIgnored public var onFailed: (@MainActor (ProcessingJob, Failure) -> Void)?

    @ObservationIgnored private let processor: any SessionProcessing
    @ObservationIgnored private let activity: any ActivityService
    @ObservationIgnored private let config: @MainActor () -> ObserverConfig
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var token: ActivityToken?
    /// Sessions that are being deleted: they are not queued.
    @ObservationIgnored private var withdrawn: Set<SessionID> = []

    public init(
        processor: any SessionProcessing, activity: any ActivityService, config: @escaping @MainActor () -> ObserverConfig
    ) {
        self.processor = processor
        self.activity = activity
        self.config = config
    }

    public var isBusy: Bool { current != nil || !pending.isEmpty }

    /// Adds a job unless the same session is already waiting or running.
    public func enqueue(_ job: ProcessingJob) {
        guard !withdrawn.contains(job.session) else { return }
        guard current?.job.session != job.session, !pending.contains(where: { $0.session == job.session }) else { return }
        failures[job.session] = nil
        warnings[job.session] = nil
        pending.append(job)
        onChange?(job.session)
        startWorker()
    }

    public func position(of session: SessionID) -> Position? {
        if let current, current.job.session == session { return .running(current) }
        guard let index = pending.firstIndex(where: { $0.session == session }) else { return nil }
        return .queued(ahead: index + (current == nil ? 0 : 1))
    }

    /// Takes a session that is being deleted out of the queue: its waiting job
    /// is dropped, its failure and warnings are forgotten, and it is not queued
    /// again. A run in progress is not stopped: returns false, and nothing changes.
    @discardableResult
    public func withdraw(_ session: SessionID) -> Bool {
        guard current?.job.session != session else { return false }
        withdrawn.insert(session)
        pending.removeAll { $0.session == session }
        failures[session] = nil
        warnings[session] = nil
        onChange?(session)
        return true
    }

    /// Lets a withdrawn session be queued again (its deletion failed).
    public func readmit(_ session: SessionID) {
        withdrawn.remove(session)
    }

    /// Waits until every queued job has finished (used by tests and the headless checks).
    public func waitUntilIdle() async {
        // drain() clears `worker` as its last step, so this ends once nothing is queued.
        while let worker { await worker.value }
    }

    /// Shows a failure recorded in `meta.json` by an earlier run (used at launch).
    public func recordFailure(session: SessionID, _ failure: Failure) {
        failures[session] = failure
    }

    private func startWorker() {
        guard worker == nil else { return }
        token = activity.begin("Processing recorded meetings")
        worker = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while !pending.isEmpty {
            let job = pending.removeFirst()
            await run(job)
        }
        if let token { activity.end(token) }
        token = nil
        worker = nil
    }

    private func run(_ job: ProcessingJob) async {
        current = Progress(job: job, stage: job.from ?? .transcribed, fraction: nil, message: "Starting")
        onChange?(job.session)
        let (events, continuation) = AsyncStream.makeStream(of: PipelineEvent.self)
        let consumer = Task { [weak self] in
            for await event in events { self?.apply(event, job: job) }
        }
        do {
            let meta = try await processor.process(
                profile: job.profile, session: job.session, from: job.from, config: config()
            ) { continuation.yield($0) }
            continuation.finish()
            await consumer.value
            current = nil
            onChange?(job.session)
            onFinished?(meta)
        } catch {
            continuation.finish()
            await consumer.value
            let failure: Failure
            if let error = error as? PipelineError {
                failure = Failure(stage: error.stage, message: error.message)
            } else {
                failure = Failure(stage: current?.stage, message: Self.describe(error))
            }
            failures[job.session] = failure
            current = nil
            onChange?(job.session)
            onFailed?(job, failure)
        }
    }

    private func apply(_ event: PipelineEvent, job: ProcessingJob) {
        guard current?.job == job else { return }
        switch event.kind {
        case .started:
            current = Progress(job: job, stage: event.stage, fraction: 0, message: StageText.running(event.stage))
        case .progress:
            current?.stage = event.stage
            if let fraction = event.fraction { current?.fraction = fraction }
            current?.message = event.message
        case .warning:
            warnings[job.session, default: []].append(event.message)
        case .finished, .skipped, .failed, .blocked:
            break
        }
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? ObserverError { return error.description }
        if let error = error as? LocalizedError, let text = error.errorDescription { return text }
        return "\(error)"
    }
}

/// English names of the pipeline stages for the UI.
public enum StageText {
    /// What a profile's memory engine is called when its name is not at hand.
    public static let genericBrain = "the memory engine"

    /// "Transcribing"; "Reading the image" for the `transcribed` stage of a session saved from an image.
    /// `brain` is the name of the profile's memory engine (``BrainEngines/name(for:)``).
    public static func running(_ stage: PipelineStage, image: Bool = false, brain: String = genericBrain) -> String {
        switch stage {
        case .recorded: "Recording"
        case .transcribed: image ? "Reading the image" : "Transcribing"
        case .reviewed: "Reviewing the transcript"
        case .summarized: "Summarising"
        case .ingested: "Saving to \(brain)"
        }
    }

    /// "Transcription failed"; "Reading the image failed" for a session saved from an image.
    public static func failed(_ stage: PipelineStage?, image: Bool = false, brain: String = genericBrain) -> String {
        switch stage {
        case .recorded?: "Recording failed"
        case .transcribed?: image ? "Reading the image failed" : "Transcription failed"
        case .reviewed?: "Review failed"
        case .summarized?: "Summary failed"
        case .ingested?: "Saving to \(brain) failed"
        case nil: "Processing failed"
        }
    }
}

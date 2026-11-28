import Foundation
import ObserverCore
import Observation

/// What the menu bar icon shows, most important first.
public enum MenuBarState: String, Sendable {
    case recording, processing, attention, input, idle

    /// The SF Symbol for the state. Idle shows Observer's own glyph instead
    /// (`StateImage`); its symbol is the fallback.
    public var symbolName: String {
        switch self {
        case .idle: "waveform"
        case .recording: "record.circle.fill"
        case .processing: "arrow.triangle.2.circlepath"
        case .attention: "exclamationmark.triangle.fill"
        case .input: "questionmark.bubble"
        }
    }
}

/// A short message shown at the top of the panel.
public struct Notice: Equatable, Sendable {
    public enum Kind: Sendable { case info, warning, error }
    public enum Action: Equatable, Sendable { case openSystemAudioSettings, openLocalNetworkSettings }

    public var kind: Kind
    public var text: String
    public var action: Action?

    public init(kind: Kind, text: String, action: Action? = nil) {
        self.kind = kind
        self.text = text
        self.action = action
    }
}

/// The app's root state: configuration, the active profile, recording,
/// background processing, the recent sessions and the clipboard capture.
///
/// At launch (``launch()``) it repairs recordings a crash left unfinished in
/// every profile, queues sessions whose processing was interrupted or never
/// ran, and shows earlier failures with a retry. It writes `config.json` only
/// when the user changes something.
///
/// The review clock (``refreshReviewClock()``) queues meetings whose review
/// stopped waiting for answers (the deadline passed, or the wait was set to 0
/// hours) and keeps the list of meetings that need the user's answers. It runs
/// at launch, after every processing run and chat change, when the settings
/// change, at the next deadline (checked at least every
/// ``reviewClockInterval``) and after the Mac wakes.
@MainActor
@Observable
public final class AppModel {
    /// Failures older than this are not raised as "needs attention" at launch.
    public static let recentFailureWindow: TimeInterval = 7 * 24 * 3600
    public static let recentSessionLimit = 8
    /// The review clock looks again at least this often, so a deadline is not
    /// missed after sleep or a clock change.
    public static let reviewClockInterval: TimeInterval = 10 * 60

    /// A meeting whose review asks the user something (``ReviewSummary/needsInput``).
    public struct InputRequest: Equatable, Sendable {
        public var profile: ProfileID
        public var session: SessionID
        public var title: String
        public var questions: Int
        /// While the meeting waits: when it is sent anyway.
        public var deadline: Date?
    }

    /// What a session row asks the user to confirm, in the row itself.
    public struct RowRequest: Equatable, Sendable {
        public enum Action: Equatable, Sendable { case deleteSession, deleteChat }
        public var session: SessionID
        public var action: Action

        public init(session: SessionID, action: Action) {
            self.session = session
            self.action = action
        }
    }

    public let paths: ObserverPaths
    public private(set) var config: ObserverConfig
    /// Problems found while loading `config.json`; the app then runs on defaults.
    public private(set) var configProblem: String?
    public private(set) var preferences: AppPreferences
    public private(set) var sessions: [SessionRow] = []
    public private(set) var notice: Notice?
    /// Recent meetings, in every profile, whose review asks the user something.
    public private(set) var inputRequests: [InputRequest] = []
    /// The row that asks "delete this?" (one at a time); nil when none does.
    public var rowRequest: RowRequest?
    /// Sessions that are being deleted.
    public private(set) var deleting: Set<SessionID> = []
    /// Sessions deleted since launch; a window still open on one says so.
    public private(set) var deleted: Set<SessionID> = []

    public let recording: RecordingModel
    public let queue: ProcessingQueue
    public let clipboard: ClipboardModel
    @ObservationIgnored public let services: AppServices
    /// The memory engines profiles can use (the health checker's).
    public var engines: BrainEngines { services.health.brain }
    /// The chat and speech-to-text providers the configuration can name (the health checker's).
    public var providers: InferenceProviders { services.health.providers }
    @ObservationIgnored private let autoTick: Bool
    @ObservationIgnored private var reviewClock: Task<Void, Never>?
    /// When the clock last queued each session, so a run that waits again is
    /// not queued over and over.
    @ObservationIgnored private var clockQueued: [SessionID: Date] = [:]

    /// - Parameter autoTick: run timers (the recording's level meter and the
    ///   review clock); off in tests, which call ``refreshReviewClock()``.
    public init(paths: ObserverPaths, services: AppServices, autoTick: Bool = true) {
        self.paths = paths
        self.services = services
        self.autoTick = autoTick
        var problem: String?
        let brainKind = services.health.brain.defaultKind
        let chatKind = services.health.providers.chat.defaultKind
        let speechKind = services.health.providers.speech.defaultKind
        var config = ObserverConfig.defaults(paths: paths, brainKind: brainKind, chatKind: chatKind, speechKind: speechKind)
        do {
            config = try ConfigStore(paths: paths, brainKind: brainKind, chatKind: chatKind, speechKind: speechKind).load()
        } catch {
            problem = "config.json could not be read, so defaults are used: \(ProcessingQueue.describe(error))"
        }
        self.config = config
        configProblem = problem
        preferences = AppPreferences.load(paths: paths)
        var current: (@MainActor () -> ObserverConfig)?
        var active: (@MainActor () -> ProfileID)?
        queue = ProcessingQueue(processor: services.processor, activity: services.activity) { current?() ?? config }
        recording = RecordingModel(services: services, paths: paths, profile: { active?() ?? config.activeProfileID }, autoTick: autoTick)
        clipboard = ClipboardModel(
            services: services, paths: paths, profile: { active?() ?? config.activeProfileID },
            config: { current?() ?? config })
        current = { [unowned self] in self.config }
        active = { [unowned self] in self.config.activeProfileID }
        wire()
    }

    public var activeProfile: Profile? { config.activeProfile }

    public var menuBarState: MenuBarState {
        if recording.isBusy { return .recording }
        if queue.isBusy { return .processing }
        if needsAttention { return .attention }
        if !inputRequests.isEmpty { return .input }
        return .idle
    }

    public var needsAttention: Bool {
        !queue.failures.isEmpty || recording.microphoneDenied || recording.error != nil || configProblem != nil
            || notice?.kind == .error
    }

    /// Profiles can be switched only while nothing is being recorded.
    public var canSwitchProfile: Bool { !recording.isBusy }

    // MARK: Launch

    /// Recovers interrupted recordings and processing, then loads the session list.
    public func launch() {
        let store = SessionStore(paths: paths)
        var recovered = 0
        var problems: [String] = []
        for profile in config.profiles {
            do {
                recovered += try services.recorder.recoverInterrupted(profile: profile.id)
            } catch {
                problems.append("\(profile.name): \(ProcessingQueue.describe(error))")
            }
            let sessions = (try? store.list(profile: profile.id)) ?? []
            for meta in sessions where meta.status.recorded.state == .done {
                let states = Pipeline.stages.map { meta.status[$0].state }
                if let failed = Pipeline.stages.first(where: { meta.status[$0].state == .failed }) {
                    if services.now().timeIntervalSince(meta.startedAt) < Self.recentFailureWindow {
                        let message = meta.status[failed].error ?? "unknown error"
                        queue.recordFailure(session: meta.id, .init(stage: failed, message: message))
                        if let hint = FailureHint.notice(for: message) { notice = hint }
                    }
                } else if meta.status.ingested.state == .blocked, !engines.isConnected(profile),
                    Pipeline.stages.dropLast().allSatisfy({ meta.status[$0].state == .done })
                {
                    // Waiting for a connection: nothing to do until the profile is connected.
                    continue
                } else if meta.status.reviewed.state == .blocked, !reviewIsDue(meta) {
                    // Waiting for answers: the review clock queues it when the wait is over.
                    continue
                } else if states.contains(where: { $0 != .done }) {
                    queue.enqueue(ProcessingJob(profile: profile.id, session: meta.id))
                }
            }
        }
        if !problems.isEmpty {
            notice = Notice(kind: .error, text: "Recovery failed: \(problems.joined(separator: "; "))")
        } else if recovered > 0 {
            notice = Notice(
                kind: .info,
                text: "Recovered \(recovered) interrupted recording\(recovered == 1 ? "" : "s"); processing continues")
        }
        reloadSessions()
        refreshReviewClock()
    }

    // MARK: Review clock

    /// Queues every meeting (in every profile) whose review was waiting for
    /// answers and no longer waits, updates ``inputRequests``, and schedules the
    /// next look at the earliest deadline. Queuing goes through the processing
    /// queue, which never holds a session twice.
    public func refreshReviewClock() {
        let store = SessionStore(paths: paths)
        let now = services.now()
        let waits = config.review.waitSeconds != nil
        var requests: [InputRequest] = []
        var next: Date?
        for profile in config.profiles {
            for meta in (try? store.list(profile: profile.id)) ?? [] where meta.kind == .meeting {
                guard let review = meta.review else { continue }
                if meta.status.reviewed.state == .blocked {
                    if reviewIsDue(meta) {
                        let last = clockQueued[meta.id]
                        if last.map({ now.timeIntervalSince($0) >= 60 }) ?? true {
                            clockQueued[meta.id] = now
                            queue.enqueue(ProcessingJob(profile: profile.id, session: meta.id))
                        }
                    } else if let deadline = review.deadline {
                        next = min(next ?? deadline, deadline)
                    }
                }
                guard review.needsInput, now.timeIntervalSince(meta.startedAt) < Self.recentFailureWindow,
                    Pipeline.stages.allSatisfy({ meta.status[$0].state == .done }) || meta.status.reviewed.state == .blocked
                else { continue }
                requests.append(
                    InputRequest(
                        profile: profile.id, session: meta.id,
                        title: SessionRow.title(meta: meta, notesTitle: nil), questions: review.openQuestions,
                        deadline: review.isWaiting(at: now, waits: waits) ? review.deadline : nil))
            }
        }
        // Waiting ones first, soonest deadline first; then the newest.
        requests.sort { a, b in
            switch (a.deadline, b.deadline) {
            case (let x?, let y?): x < y
            case (.some, nil): true
            case (nil, .some): false
            case (nil, nil): a.session.rawValue > b.session.rawValue
            }
        }
        if requests != inputRequests { inputRequests = requests }
        scheduleReviewClock(next: next, now: now)
    }

    /// Whether a meeting held back by its review (`reviewed` blocked) may go on now.
    func reviewIsDue(_ meta: SessionMeta) -> Bool {
        guard config.review.enabled else { return true }
        // A blocked review without its digest is left alone: a run would review it again.
        guard let review = meta.review else { return false }
        return !review.isWaiting(at: services.now(), waits: config.review.waitSeconds != nil)
    }

    private func scheduleReviewClock(next: Date?, now: Date) {
        guard autoTick else { return }
        reviewClock?.cancel()
        var delay = Self.reviewClockInterval
        if let next { delay = min(delay, max(1, next.timeIntervalSince(now) + 1)) }
        reviewClock = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.refreshReviewClock()
        }
    }

    // MARK: Sessions

    /// What a profile's memory engine is called in the UI (``BrainEngines/name(for:)``).
    public func brainName(for profile: ProfileID) -> String {
        config.profile(profile).map(engines.name(for:)) ?? StageText.genericBrain
    }

    /// Re-reads the active profile's recent sessions from disk.
    public func reloadSessions() {
        let store = SessionStore(paths: paths)
        let profile = config.activeProfileID
        let now = services.now()
        let waits = config.review.waitSeconds != nil
        let metas = ((try? store.list(profile: profile)) ?? []).suffix(Self.recentSessionLimit).reversed()
        let brain = brainName(for: profile)
        sessions = metas.map { meta in
            let directory = store.directory(for: meta)
            return SessionRow.make(
                meta: meta, directory: directory, recordingID: recording.sessionID,
                position: queue.position(of: meta.id), failure: queue.failures[meta.id],
                notesTitle: (try? NotesFile.load(from: directory))?.notes.title, now: now, reviewWaits: waits,
                deleting: deleting.contains(meta.id), brainName: brain,
                fileExists: { FileManager.default.fileExists(atPath: directory.appending(path: $0).path) })
        }
    }

    /// Queues a session again; the pipeline resumes at the failed or unfinished stage.
    public func retry(_ row: SessionRow) {
        notice = nil
        queue.enqueue(ProcessingJob(profile: row.profile, session: row.id))
    }

    /// Queues every session of `profile` whose page was not sent because the
    /// profile was not connected (`ingested` blocked). Returns how many.
    @discardableResult
    public func retryBlockedIngestion(profile: ProfileID) -> Int {
        let sessions = (try? SessionStore(paths: paths).list(profile: profile)) ?? []
        let blocked = sessions.filter { $0.status.ingested.state == .blocked }
        for meta in blocked { queue.enqueue(ProcessingJob(profile: profile, session: meta.id)) }
        return blocked.count
    }

    public func showInFinder(_ row: SessionRow) { services.system.revealInFinder(row.directory) }

    /// Deletes a session: its folder goes to the Trash, and it leaves the queue
    /// and the list. Its gbrain page, voice prints and glossary terms stay
    /// (``SessionRemoval``). Refused while the session is recorded or processed.
    /// The row says "Deleting…" until a run on another session has finished.
    public func delete(_ row: SessionRow) async {
        if rowRequest?.session == row.id { rowRequest = nil }
        guard row.id != recording.sessionID, !deleting.contains(row.id) else { return }
        guard queue.withdraw(row.id) else {
            notice = Notice(kind: .warning, text: "“\(row.title)” is being processed. Delete it when that has finished.")
            return
        }
        deleting.insert(row.id)
        reloadSessions()
        do {
            try await SessionRemoval(paths: paths, discard: services.discard).remove(profile: row.profile, session: row.id)
            deleted.insert(row.id)
            clockQueued[row.id] = nil
        } catch ObserverError.notFound {
            // Already gone (deleted in the Finder or by the CLI).
            deleted.insert(row.id)
        } catch {
            queue.readmit(row.id)
            notice = Notice(kind: .error, text: "Could not delete “\(row.title)”: \(ProcessingQueue.describe(error))")
        }
        deleting.remove(row.id)
        reloadSessions()
        refreshReviewClock()
    }

    /// Deletes a meeting's review chat from its row; corrections and answers stay.
    public func deleteChat(_ row: SessionRow) async {
        if rowRequest?.session == row.id { rowRequest = nil }
        do {
            _ = try await services.reviewChat.delete(profile: row.profile, session: row.id, config: config)
        } catch {
            notice = Notice(kind: .error, text: "Could not delete the chat of “\(row.title)”: \(ProcessingQueue.describe(error))")
        }
        reloadSessions()
    }

    // MARK: Profiles and configuration

    /// Makes `id` the active profile and saves `config.json`. Refused while recording.
    public func switchProfile(to id: ProfileID) {
        guard canSwitchProfile, id != config.activeProfileID else { return }
        var updated = config
        do {
            try updated.useProfile(id)
            try save(updated)
        } catch {
            notice = Notice(kind: .error, text: "Could not switch profile: \(ProcessingQueue.describe(error))")
        }
    }

    /// Validates and saves a changed configuration (from the Settings window).
    public func save(_ updated: ObserverConfig) throws {
        let issues = updated.validate(paths: paths, engines: engines, providers: providers)
        guard issues.isEmpty else { throw ObserverError.invalidValue(issues.joined(separator: "; ")) }
        if updated.activeProfileID != config.activeProfileID, !canSwitchProfile {
            throw ObserverError.invalidValue("the active profile cannot change while recording")
        }
        try ConfigStore(paths: paths).save(updated)
        config = updated
        configProblem = nil
        reloadSessions()
        refreshReviewClock()
    }

    /// Switches "notify when processing finishes"; asks for notification permission when switched on.
    public func setNotifyWhenProcessed(_ enabled: Bool) async {
        if enabled, !(await services.notifications.requestAuthorization()) {
            notice = Notice(kind: .warning, text: "Notifications are not allowed for Observer in System Settings")
            return
        }
        updatePreferences { $0.notifyWhenProcessed = enabled }
    }

    public func dismissNotice() { notice = nil }

    public func perform(_ action: Notice.Action) {
        switch action {
        case .openSystemAudioSettings: services.system.openSystemAudioPrivacySettings()
        case .openLocalNetworkSettings: services.system.openLocalNetworkPrivacySettings()
        }
    }

    // MARK: Shutdown

    /// Stops a running recording so its files are complete. Processing is left
    /// as it is: an interrupted stage stays `running` and resumes at the next launch.
    public func shutdown() {
        recording.stop()
    }

    // MARK: Wiring

    private func wire() {
        recording.onStopped = { [unowned self] meta, suspect in
            queue.enqueue(ProcessingJob(profile: meta.profileID, session: meta.id))
            let observation: SystemAudioObservation = suspect ? .probablyNotPermitted : .permitted
            updatePreferences { $0.systemAudio = observation }
            if suspect {
                notice = Notice(
                    kind: .warning,
                    text: "The system audio track was silent. If others were speaking, allow Observer under Screen & System Audio Recording.",
                    action: .openSystemAudioSettings)
            }
            reloadSessions()
        }
        queue.onChange = { [unowned self] _ in reloadSessions() }
        queue.onFinished = { [unowned self] meta in
            refreshReviewClock()
            // A meeting waiting for answers is not processed yet; the panel shows that it needs input.
            guard preferences.notifyWhenProcessed, meta.status.reviewed.state != .blocked else { return }
            let title = meta.title.isEmpty ? ((try? NotesFile.load(from: SessionStore(paths: paths).directory(for: meta)))?.notes.title ?? "") : meta.title
            services.notifications.post(title: "Processed", body: title.isEmpty ? "A session is ready" : title)
        }
        queue.onFailed = { [unowned self] job, failure in
            refreshReviewClock()
            if let hint = FailureHint.notice(for: failure.message) { notice = hint }
            guard preferences.notifyWhenProcessed else { return }
            let image = sessions.first { $0.id == job.session }?.hasImage ?? false
            services.notifications.post(
                title: StageText.failed(failure.stage, image: image, brain: brainName(for: job.profile)), body: failure.message)
        }
        clipboard.onSaved = { [unowned self] meta in
            queue.enqueue(ProcessingJob(profile: meta.profileID, session: meta.id))
            reloadSessions()
        }
    }

    private func updatePreferences(_ change: (inout AppPreferences) -> Void) {
        var updated = preferences
        change(&updated)
        guard updated != preferences else { return }
        preferences = updated
        do {
            try updated.save(paths: paths)
        } catch {
            notice = Notice(kind: .error, text: "Could not save preferences: \(ProcessingQueue.describe(error))")
        }
    }
}

/// Turns known failure messages into an explanation with a way to fix them.
public enum FailureHint {
    /// macOS answers a connection that Local Network privacy blocks with
    /// "The Internet connection appears to be offline" (NSURLErrorNotConnectedToInternet).
    public static func isLocalNetworkBlock(_ message: String) -> Bool {
        message.contains("appears to be offline") || message.contains("Local network prohibited")
    }

    public static func notice(for message: String) -> Notice? {
        guard isLocalNetworkBlock(message) else { return nil }
        return Notice(
            kind: .error,
            text: "macOS blocked Observer from reaching an endpoint on the local network. Allow Observer under Privacy & Security › Local Network, then retry.",
            action: .openLocalNetworkSettings)
    }
}

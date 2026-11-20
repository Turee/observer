import Foundation
import ObserverCore
import Observation

/// What the menu bar icon shows, most important first.
public enum MenuBarState: String, Sendable {
    case recording, processing, attention, idle

    /// The SF Symbol for the state.
    public var symbolName: String {
        switch self {
        case .idle: "waveform"
        case .recording: "record.circle.fill"
        case .processing: "arrow.triangle.2.circlepath"
        case .attention: "exclamationmark.triangle.fill"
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
@MainActor
@Observable
public final class AppModel {
    /// Failures older than this are not raised as "needs attention" at launch.
    public static let recentFailureWindow: TimeInterval = 7 * 24 * 3600
    public static let recentSessionLimit = 8

    public let paths: ObserverPaths
    public private(set) var config: ObserverConfig
    /// Problems found while loading `config.json`; the app then runs on defaults.
    public private(set) var configProblem: String?
    public private(set) var preferences: AppPreferences
    public private(set) var sessions: [SessionRow] = []
    public private(set) var notice: Notice?

    public let recording: RecordingModel
    public let queue: ProcessingQueue
    public let clipboard: ClipboardModel
    @ObservationIgnored public let services: AppServices

    public init(paths: ObserverPaths, services: AppServices, autoTick: Bool = true) {
        self.paths = paths
        self.services = services
        var problem: String?
        var config = ObserverConfig.defaults(paths: paths)
        do {
            config = try ConfigStore(paths: paths).load()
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
        clipboard = ClipboardModel(services: services, paths: paths, profile: { active?() ?? config.activeProfileID })
        current = { [unowned self] in self.config }
        active = { [unowned self] in self.config.activeProfileID }
        wire()
    }

    public var activeProfile: Profile? { config.activeProfile }

    public var menuBarState: MenuBarState {
        if recording.isBusy { return .recording }
        if queue.isBusy { return .processing }
        if needsAttention { return .attention }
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
                } else if meta.status.ingested.state == .blocked, !profile.isConnected,
                    Pipeline.stages.dropLast().allSatisfy({ meta.status[$0].state == .done })
                {
                    // Waiting for a gbrain server: nothing to do until the profile is connected.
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
    }

    // MARK: Sessions

    /// Re-reads the active profile's recent sessions from disk.
    public func reloadSessions() {
        let store = SessionStore(paths: paths)
        let profile = config.activeProfileID
        let metas = ((try? store.list(profile: profile)) ?? []).suffix(Self.recentSessionLimit).reversed()
        sessions = metas.map { meta in
            let directory = store.directory(for: meta)
            return SessionRow.make(
                meta: meta, directory: directory, recordingID: recording.sessionID,
                position: queue.position(of: meta.id), failure: queue.failures[meta.id],
                notesTitle: (try? NotesFile.load(from: directory))?.notes.title,
                fileExists: { FileManager.default.fileExists(atPath: directory.appending(path: $0).path) })
        }
    }

    /// Queues a session again; the pipeline resumes at the failed or unfinished stage.
    public func retry(_ row: SessionRow) {
        notice = nil
        queue.enqueue(ProcessingJob(profile: row.profile, session: row.id))
    }

    /// Queues every session of `profile` whose page was not sent because the
    /// profile had no gbrain server (`ingested` blocked). Returns how many.
    @discardableResult
    public func retryBlockedIngestion(profile: ProfileID) -> Int {
        let sessions = (try? SessionStore(paths: paths).list(profile: profile)) ?? []
        let blocked = sessions.filter { $0.status.ingested.state == .blocked }
        for meta in blocked { queue.enqueue(ProcessingJob(profile: profile, session: meta.id)) }
        return blocked.count
    }

    public func showInFinder(_ row: SessionRow) { services.system.revealInFinder(row.directory) }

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
        let issues = updated.validate(paths: paths)
        guard issues.isEmpty else { throw ObserverError.invalidValue(issues.joined(separator: "; ")) }
        if updated.activeProfileID != config.activeProfileID, !canSwitchProfile {
            throw ObserverError.invalidValue("the active profile cannot change while recording")
        }
        try ConfigStore(paths: paths).save(updated)
        config = updated
        configProblem = nil
        reloadSessions()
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
            guard preferences.notifyWhenProcessed else { return }
            let title = meta.title.isEmpty ? ((try? NotesFile.load(from: SessionStore(paths: paths).directory(for: meta)))?.notes.title ?? "") : meta.title
            services.notifications.post(title: "Processed", body: title.isEmpty ? "A session is ready" : title)
        }
        queue.onFailed = { [unowned self] _, failure in
            if let hint = FailureHint.notice(for: failure.message) { notice = hint }
            guard preferences.notifyWhenProcessed else { return }
            services.notifications.post(title: StageText.failed(failure.stage), body: failure.message)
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

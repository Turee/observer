import AppKit
import Foundation
import ObserverAgent
import ObserverCapture
import ObserverCore
import ObserverDiarization
import ObserverLive
import ServiceManagement
import Synchronization
import AVFAudio
import UserNotifications

extension AppServices {
    /// The production services for the data under `paths`.
    public static func live(paths: ObserverPaths) -> AppServices {
        AppServices(
            recorder: LiveRecorder(paths: paths), microphone: LiveMicrophone(),
            processor: LiveSessionProcessor(paths: paths), speakerNaming: LiveSpeakerNaming(paths: paths),
            reviewChat: LiveReviewChat(paths: paths), clipPlayer: LiveClipPlayer(),
            clipboard: LiveClipboard(), system: LiveSystemActions(), activity: LiveActivity(),
            loginItem: LiveLoginItem(), notifications: LiveNotifications(), health: .live)
    }
}

extension HealthChecker {
    /// Checks against the real endpoints, gbrain servers and model store.
    public static var live: HealthChecker {
        HealthChecker(
            transport: URLSessionTransport(),
            brain: LiveBrain.backend(),
            diarizationModels: { config, paths in
                let store = DiarizationModelStore(directory: config.diarization.resolvedModelDirectory(paths: paths))
                return (store.isInstalled, store.repositoryURL.path)
            },
            prompts: { try PromptLibrary.load().directory.path })
    }
}

/// Records through `SessionRecording`, the same path as the `--self-test --store` check.
@MainActor
final class LiveRecorder: RecorderService {
    let paths: ObserverPaths

    init(paths: ObserverPaths) { self.paths = paths }

    func start(profile: ProfileID, title: String, captureMicrophone: Bool) throws -> any RecordingHandle {
        let recording = try SessionRecording.start(
            store: SessionStore(paths: paths), profile: profile, kind: .meeting, title: title,
            options: .init(captureMicrophone: captureMicrophone, captureSystemAudio: true))
        return LiveRecordingHandle(recording: recording)
    }

    func recoverInterrupted(profile: ProfileID) throws -> Int {
        try CaptureRecovery.recoverInterruptedSessions(store: SessionStore(paths: paths), profile: profile).count
    }
}

@MainActor
final class LiveRecordingHandle: RecordingHandle {
    private let recording: SessionRecording
    let sessionID: SessionID
    let profileID: ProfileID
    let startedAt: Date

    init(recording: SessionRecording) {
        self.recording = recording
        sessionID = recording.meta.id
        profileID = recording.meta.profileID
        startedAt = recording.meta.startedAt
    }

    func levels() -> RecordingLevels {
        let levels = recording.recorder.levels()
        let system = recording.recorder.stats()[.system]
        var zeroSeconds: Double?
        if let system, system.allZero {
            zeroSeconds = Double(system.frames - system.paddedFrames) / 16_000
        }
        return RecordingLevels(
            micPeak: Double(levels[.mic]?.peak ?? 0), systemPeak: Double(levels[.system]?.peak ?? 0),
            systemAllZeroSeconds: zeroSeconds)
    }

    func stop() throws -> (meta: SessionMeta, systemAudioSuspect: Bool) {
        let (meta, summary) = try recording.stop()
        return (meta, summary.systemAudioHint == .probablyNotPermitted)
    }
}

@MainActor
final class LiveMicrophone: MicrophoneAccess {
    var status: MicrophoneStatus {
        switch MicrophonePermission.status {
        case .granted: .granted
        case .denied: .denied
        case .notDetermined: .notDetermined
        }
    }

    func request() async -> Bool { await MicrophonePermission.request() }
}

/// Runs ``Pipeline`` with diarization and the transcript reviewer. The services (and so the loaded
/// diarization models) are reused while the configuration stays the same.
final class LiveSessionProcessor: SessionProcessing {
    private let paths: ObserverPaths
    private let cache = Mutex<(config: ObserverConfig, services: PipelineServices)?>(nil)

    init(paths: ObserverPaths) { self.paths = paths }

    func process(
        profile: ProfileID, session: SessionID, from: PipelineStage?, config: ObserverConfig,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> SessionMeta {
        let services = cache.withLock { cached -> PipelineServices in
            if let cached, cached.config == config { return cached.services }
            let services = PipelineServices.liveWithDiarization(config: config, paths: paths).withReviewer(config: config)
            cached = (config, services)
            return services
        }
        return try await Pipeline(paths: paths, config: config, services: services)
            .process(profile: profile, session: session, from: from, onEvent: onEvent)
    }
}

struct LiveSpeakerNaming: SpeakerNamingService {
    let paths: ObserverPaths

    func speakers(profile: ProfileID, session: SessionID, config: ObserverConfig) throws -> [SessionSpeaker] {
        try SpeakerNaming(paths: paths, config: config).speakers(profile: profile, session: session)
    }

    func name(profile: ProfileID, session: SessionID, index: Int, as name: String, config: ObserverConfig) async throws
        -> SpeakerNamingResult
    {
        try await SpeakerNaming(paths: paths, config: config).name(profile: profile, session: session, index: index, as: name)
    }
}

/// The review chat on the configured chat model. The chat (and so its
/// one-turn-at-a-time gate) is reused while the configuration stays the same;
/// "send it as it is" goes straight to ``ReviewActions`` under the pipeline lock.
final class LiveReviewChat: ReviewChatService {
    private let paths: ObserverPaths
    private let cache = Mutex<(config: ObserverConfig, chat: any ReviewChatting)?>(nil)

    init(paths: ObserverPaths) { self.paths = paths }

    private func chat(_ config: ObserverConfig) -> any ReviewChatting {
        cache.withLock { cached in
            if let cached, cached.config == config { return cached.chat }
            let chat: any ReviewChatting = ReviewChat.live(paths: paths, config: config)
            cached = (config, chat)
            return chat
        }
    }

    func thread(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChatThread {
        try await chat(config).thread(profile: profile, session: session)
    }

    func send(_ text: String, profile: ProfileID, session: SessionID, config: ObserverConfig)
        -> AsyncThrowingStream<ReviewChatEvent, any Error>
    {
        chat(config).send(text, profile: profile, session: session)
    }

    func release(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChange {
        try await ReviewActions(paths: paths, config: config).release(profile: profile, session: session)
    }

    func delete(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChatThread {
        try await chat(config).delete(profile: profile, session: session)
    }
}

/// Plays clips with AVAudioPlayer on the default output device.
@MainActor
final class LiveClipPlayer: ClipPlayerService {
    private var player: AVAudioPlayer?
    private var timer: Task<Void, Never>?
    private var onFinish: (@MainActor () -> Void)?

    func play(url: URL, start: Double, end: Double, onFinish: @escaping @MainActor () -> Void) throws {
        stop()
        let player = try AVAudioPlayer(contentsOf: url)
        let from = max(0, min(start, player.duration))
        let length = max(0, min(end, player.duration) - from)
        guard length > 0 else { throw ObserverError.invalidValue("the recording has no audio at that position") }
        player.currentTime = from
        guard player.play() else { throw ObserverError.invalidValue("the audio could not be played") }
        self.player = player
        self.onFinish = onFinish
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(length))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        player?.stop()
        player = nil
        let finished = onFinish
        onFinish = nil
        finished?()
    }
}

/// The general pasteboard. Only the list of types is inspected unless the user
/// has set Observer to "always allow" pasting, so opening the panel never shows
/// macOS's pasteboard-access alert; the text or image itself is read when the user saves it.
@MainActor
final class LiveClipboard: ClipboardService {
    private let pasteboard: NSPasteboard
    private var cached: (changeCount: Int, contents: ClipboardContents)?

    /// - Parameter pasteboard: the general pasteboard; tests pass a private one.
    init(pasteboard: NSPasteboard = .general) { self.pasteboard = pasteboard }

    func peek() -> ClipboardContents {
        if let cached, cached.changeCount == pasteboard.changeCount { return cached.contents }
        let contents: ClipboardContents
        if !(pasteboard.types ?? []).contains(.string) {
            contents = .empty
        } else if pasteboard.accessBehavior == .alwaysAllow, let text = pasteboard.string(forType: .string) {
            contents = ClipboardModel.measure(text)
        } else {
            contents = .textNotInspected
        }
        cached = (pasteboard.changeCount, contents)
        return contents
    }

    func readText() -> String? { pasteboard.string(forType: .string) }

    func peekImage() -> ClipboardImage {
        let types = pasteboard.types ?? []
        if types.contains(.fileURL) { return .file }
        return types.contains { SessionImage.isImageType($0.rawValue) } ? .image : .none
    }

    func readImage() -> Data? {
        let types = pasteboard.types ?? []
        if types.contains(.fileURL) {
            // Finder also puts the file's icon on the pasteboard as an image:
            // a copied file is saved only when the file itself is an image.
            guard let value = pasteboard.string(forType: .fileURL), let url = URL(string: value), url.isFileURL,
                SessionImage.size(of: url) != nil
            else { return nil }
            return FileManager.default.contents(atPath: url.path)
        }
        for type in types where SessionImage.isImageType(type.rawValue) {
            if let data = pasteboard.data(forType: type), SessionImage.size(of: data) != nil { return data }
        }
        return nil
    }
}

@MainActor
final class LiveSystemActions: SystemActions {
    func open(_ url: URL) { NSWorkspace.shared.open(url) }
    func revealInFinder(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    func openMicrophonePrivacySettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    func openSystemAudioPrivacySettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    func openLocalNetworkPrivacySettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
    }

    private func openSettings(_ link: String) {
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }
}

@MainActor
final class LiveActivity: ActivityService {
    private var activities: [ActivityToken: any NSObjectProtocol] = [:]

    func begin(_ reason: String) -> ActivityToken {
        let token = ActivityToken()
        // userInitiated: no App Nap and no idle system sleep while it lasts.
        activities[token] = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: reason)
        return token
    }

    func end(_ token: ActivityToken) {
        if let activity = activities.removeValue(forKey: token) { ProcessInfo.processInfo.endActivity(activity) }
    }
}

/// `SMAppService.mainApp`: registers only when the user switches it on.
@MainActor
final class LiveLoginItem: LoginItemService {
    var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    func setEnabled(_ enabled: Bool) throws {
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}

/// Asks for notification permission only from ``requestAuthorization()``,
/// which the app calls when the user switches notifications on.
@MainActor
final class LiveNotifications: NotificationService {
    func requestAuthorization() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) ?? false
    }

    func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

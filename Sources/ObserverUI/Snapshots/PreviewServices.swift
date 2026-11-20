import Foundation
import ObserverCore

/// Stand-in services for the snapshot renderer: nothing touches audio, the
/// network, the clipboard, notifications or login items.
@MainActor
enum PreviewServices {
    static func make(paths: ObserverPaths, now: Date, levels: RecordingLevels = RecordingLevels()) -> AppServices {
        AppServices(
            recorder: PreviewRecorder(paths: paths, now: now, levels: levels), microphone: PreviewMicrophone(),
            processor: PreviewProcessor(), speakerNaming: PreviewSpeakerNaming(), clipPlayer: PreviewClipPlayer(),
            clipboard: PreviewClipboard(),
            system: PreviewSystem(), activity: PreviewActivity(), loginItem: PreviewLoginItem(),
            notifications: PreviewNotifications(),
            health: HealthChecker(
                transport: URLSessionTransport(),
                gbrainConnection: { SampleData.connection(for: $0) },
                diarizationModels: { _, _ in (false, "") }, prompts: { "" }),
            now: { now })
    }
}

@MainActor
final class PreviewRecorder: RecorderService {
    let paths: ObserverPaths
    let now: Date
    let levels: RecordingLevels

    init(paths: ObserverPaths, now: Date, levels: RecordingLevels) {
        self.paths = paths
        self.now = now
        self.levels = levels
    }

    func start(profile: ProfileID, title: String, captureMicrophone: Bool) throws -> any RecordingHandle {
        let started = now.addingTimeInterval(-247)
        var meta = try SessionStore(paths: paths).create(profile: profile, kind: .meeting, title: title, startedAt: started)
        meta.mark(.recorded, .running)
        try SessionStore(paths: paths).update(meta)
        return PreviewRecordingHandle(meta: meta, levels: levels)
    }

    func recoverInterrupted(profile: ProfileID) throws -> Int { 0 }
}

@MainActor
final class PreviewRecordingHandle: RecordingHandle {
    let meta: SessionMeta
    let fixedLevels: RecordingLevels
    var sessionID: SessionID { meta.id }
    var profileID: ProfileID { meta.profileID }
    var startedAt: Date { meta.startedAt }

    init(meta: SessionMeta, levels: RecordingLevels) {
        self.meta = meta
        fixedLevels = levels
    }

    func levels() -> RecordingLevels { fixedLevels }
    func stop() throws -> (meta: SessionMeta, systemAudioSuspect: Bool) { (meta, false) }
}

@MainActor
final class PreviewMicrophone: MicrophoneAccess {
    var status: MicrophoneStatus = .granted
    func request() async -> Bool { status == .granted }
}

/// Reports a stage in progress and then never finishes (the snapshot is taken meanwhile).
struct PreviewProcessor: SessionProcessing {
    func process(
        profile: ProfileID, session: SessionID, from: PipelineStage?, config: ObserverConfig,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> SessionMeta {
        onEvent(PipelineEvent(sessionID: session, stage: .transcribed, kind: .started, message: "started"))
        onEvent(
            PipelineEvent(
                sessionID: session, stage: .transcribed, kind: .progress, fraction: 0.42,
                message: "system track: range 3 of 7"))
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}

struct PreviewSpeakerNaming: SpeakerNamingService {
    func speakers(profile: ProfileID, session: SessionID, config: ObserverConfig) throws -> [SessionSpeaker] {
        SampleData.speakers
    }

    func name(profile: ProfileID, session: SessionID, index: Int, as name: String, config: ObserverConfig) async throws
        -> SpeakerNamingResult
    {
        throw ObserverError.invalidValue("not available in snapshots")
    }
}

@MainActor
final class PreviewClipPlayer: ClipPlayerService {
    func play(url: URL, start: Double, end: Double, onFinish: @escaping @MainActor () -> Void) throws {}
    func stop() {}
}

@MainActor
final class PreviewClipboard: ClipboardService {
    func peek() -> ClipboardContents { .text(characters: 1_843, words: 287) }
    func readText() -> String? { nil }
}

@MainActor
final class PreviewSystem: SystemActions {
    func open(_ url: URL) {}
    func revealInFinder(_ url: URL) {}
    func openMicrophonePrivacySettings() {}
    func openSystemAudioPrivacySettings() {}
    func openLocalNetworkPrivacySettings() {}
}

@MainActor
final class PreviewActivity: ActivityService {
    func begin(_ reason: String) -> ActivityToken { ActivityToken() }
    func end(_ token: ActivityToken) {}
}

@MainActor
final class PreviewLoginItem: LoginItemService {
    var isEnabled = false
    func setEnabled(_ enabled: Bool) throws { isEnabled = enabled }
}

@MainActor
final class PreviewNotifications: NotificationService {
    func requestAuthorization() async -> Bool { false }
    func post(title: String, body: String) {}
}

import Foundation
import ObserverAgent
import ObserverCore

/// Stand-in services for the snapshot renderer: nothing touches audio, the
/// network, the clipboard, notifications or login items.
@MainActor
enum PreviewServices {
    static func make(
        paths: ObserverPaths, now: Date, levels: RecordingLevels = RecordingLevels(),
        chat: PreviewReviewChat.Mode = .streams, clipboard: PreviewClipboard = PreviewClipboard()
    ) -> AppServices {
        AppServices(
            recorder: PreviewRecorder(paths: paths, now: now, levels: levels), microphone: PreviewMicrophone(),
            processor: PreviewProcessor(), speakerNaming: PreviewSpeakerNaming(),
            reviewChat: PreviewReviewChat(paths: paths, mode: chat), clipPlayer: PreviewClipPlayer(),
            clipboard: clipboard,
            system: PreviewSystem(), activity: PreviewActivity(), loginItem: PreviewLoginItem(),
            notifications: PreviewNotifications(),
            health: HealthChecker(
                brain: BrainEngines([PreviewBrain()]), providers: PreviewProviders.providers,
                diarizationModels: { _, _ in (false, "") }, prompts: { "" }),
            discard: SessionRemoval.erase, now: { now })
    }
}

/// A memory engine described as gbrain describes itself, that nothing is
/// written to or searched in; its connection checks are the sample results.
struct PreviewBrain: BrainEngine {
    var kind: String { "gbrain" }
    var name: String { "gbrain" }
    var settings: [ConnectionSetting] {
        [
            ConnectionSetting(key: SampleData.urlKey, label: "gbrain server", placeholder: "http://127.0.0.1:7433"),
            ConnectionSetting(
                key: "credentialsFile", label: "Credentials file", placeholder: "file from gbrain mcp grant --credentials-out",
                help: "Create the credential on the brain's host with gbrain mcp grant (see the README).", isFilePath: true),
        ]
    }

    func ingestor(for profile: Profile) throws -> any BrainIngesting {
        throw BrainNotConnected(profile: profile.id, message: SampleData.notConnected(profile.id))
    }

    func searcher(for profile: Profile) throws -> any BrainSearching {
        throw BrainNotConnected(profile: profile.id, message: SampleData.notConnected(profile.id))
    }

    func check(_ profile: Profile, timeout: TimeInterval) async -> BrainConnectionCheck {
        SampleData.connection(for: profile)
    }
}

/// Inference providers described as the OpenAI-compatible ones describe
/// themselves; nothing is sent anywhere, and every check answers.
enum PreviewProviders {
    static let providers = InferenceProviders(
        chat: ProviderRegistry(
            role: .chat,
            [
                PreviewProvider(
                    models: [SampleData.chatModel, "example-small-model", "example-vision-model"],
                    settings: [
                        ConnectionSetting(
                            key: "baseURL", label: "Base URL", placeholder: "http://127.0.0.1:11434/v1",
                            help: "An OpenAI-compatible chat endpoint.", isRequired: false),
                        ConnectionSetting(
                            key: "model", label: "Model", placeholder: "not set", isRequired: false, isModel: true),
                        ConnectionSetting(
                            key: "apiKeyFile", label: "Key file", placeholder: "none",
                            help: "Observer reads the key from the key file each time it calls the endpoint; the key itself is "
                                + "never shown or stored. Leave it empty for a server that needs no key.",
                            isFilePath: true, isRequired: false),
                    ])
            ]),
        speech: ProviderRegistry(
            role: .speech,
            [
                PreviewProvider(
                    models: ["example-transcription-model"],
                    settings: [
                        ConnectionSetting(
                            key: "baseURL", label: "Base URL", placeholder: "http://127.0.0.1:8178/v1",
                            help: "An OpenAI-compatible transcription endpoint that understands Finnish.", isRequired: false),
                        ConnectionSetting(
                            key: "model", label: "Model", placeholder: "not set", isRequired: false, isModel: true),
                        ConnectionSetting(key: "language", label: "Language", placeholder: "fi", isRequired: false),
                        ConnectionSetting(
                            key: "apiKeyFile", label: "Key file", placeholder: "none", help: "A key file is optional.",
                            isFilePath: true, isRequired: false),
                    ])
            ]))
}

/// One provider of ``PreviewProviders``.
struct PreviewProvider: InferenceProvider {
    let models: [String]
    let settings: [ConnectionSetting]

    var kind: String { ProviderConnection.legacyKind }
    var name: String { "OpenAI-compatible endpoint" }

    func modelName(_ connection: ProviderConnection) -> String { connection["model"] ?? "(no model set)" }

    func models(_ connection: ProviderConnection, timeout: TimeInterval) async throws -> [String]? { models }

    func check(_ connection: ProviderConnection, timeout: TimeInterval) async -> ProviderCheck {
        ProviderCheck(ok: true, summary: "\(connection["baseURL"] ?? "the endpoint") answered HTTP 200 in 4 ms")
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

/// The sample review chat: the review on disk with a sample conversation. A
/// message either starts a reply that never finishes (the snapshot is taken
/// while it streams) or fails as if the chat model were unreachable.
struct PreviewReviewChat: ReviewChatService {
    enum Mode: Sendable { case streams, fails }

    let paths: ObserverPaths
    let mode: Mode

    func thread(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChatThread {
        let actions = ReviewActions(paths: paths, config: config)
        if let review = try actions.review(profile: profile, session: session) {
            return ReviewChatThread(sessionID: session, messages: SampleData.chat(review: review), review: review)
        }
        guard let review = try actions.unreviewed(profile: profile, session: session) else {
            throw ObserverError.notFound("session \(session) has not been reviewed yet")
        }
        let first = ReviewChatMessage(id: "first", role: .assistant, text: review.message, at: review.reviewedAt)
        return ReviewChatThread(sessionID: session, messages: [first], review: review)
    }

    func send(_ text: String, profile: ProfileID, session: SessionID, config: ObserverConfig)
        -> AsyncThrowingStream<ReviewChatEvent, any Error>
    {
        let mode = mode
        return AsyncThrowingStream { continuation in
            let task = Task {
                switch mode {
                case .streams:
                    continuation.yield(.action("Corrected \"pilfoorge\" to \"Billforge\": 4 place(s) in the transcript; added to the glossary"))
                    continuation.yield(.text("Thanks. I corrected “pilfoorge” to “Billforge” in 4 places and added it to your glossary, so"))
                    try? await Task.sleep(for: .seconds(3600))
                    continuation.finish(throwing: CancellationError())
                case .fails:
                    continuation.finish(
                        throwing: ObserverError.io(
                            "http://127.0.0.1:11434/v1/chat/completions: The request timed out."))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func release(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChange {
        throw ObserverError.invalidValue("not available in snapshots")
    }

    func delete(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChatThread {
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
    var text: ClipboardContents
    var image: Data?

    init(text: ClipboardContents = .text(characters: 1_843, words: 287), image: Data? = nil) {
        self.text = text
        self.image = image
    }

    func peek() -> ClipboardContents { text }
    func readText() -> String? { nil }
    func peekImage() -> ClipboardImage { image == nil ? .none : .image }
    func readImage() -> Data? { image }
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

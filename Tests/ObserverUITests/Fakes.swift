import Foundation
import ObserverAgent
import ObserverCore
import Synchronization

@testable import ObserverUI

/// A scratch OBSERVER_HOME with a config of the given profiles (first one active).
func makeHome(profiles: [String] = ["work"]) throws -> ObserverPaths {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "observer-ui-tests-\(UUID().uuidString)")
    let paths = ObserverPaths(root: root)
    let ids = try profiles.map { try ProfileID($0) }
    let config = ObserverConfig(
        activeProfileID: ids[0],
        profiles: ids.map { Profile(id: $0, name: $0.rawValue.capitalized) })
    try ConfigStore(paths: paths).save(config)
    return paths
}

@MainActor
final class FakeRecorder: RecorderService {
    let paths: ObserverPaths
    var starts: [(profile: ProfileID, title: String, captureMicrophone: Bool)] = []
    var recovered = 0
    var levels = RecordingLevels()
    var handle: FakeHandle?

    init(paths: ObserverPaths) { self.paths = paths }

    func start(profile: ProfileID, title: String, captureMicrophone: Bool) throws -> any RecordingHandle {
        starts.append((profile, title, captureMicrophone))
        var meta = try SessionStore(paths: paths).create(profile: profile, kind: .meeting, title: title)
        meta.mark(.recorded, .running)
        try SessionStore(paths: paths).update(meta)
        let handle = FakeHandle(paths: paths, meta: meta, recorder: self)
        self.handle = handle
        return handle
    }

    func recoverInterrupted(profile: ProfileID) throws -> Int { recovered }
}

@MainActor
final class FakeHandle: RecordingHandle {
    let paths: ObserverPaths
    var meta: SessionMeta
    weak var recorder: FakeRecorder?
    var stopped = 0
    var suspect = false

    init(paths: ObserverPaths, meta: SessionMeta, recorder: FakeRecorder) {
        self.paths = paths
        self.meta = meta
        self.recorder = recorder
    }

    var sessionID: SessionID { meta.id }
    var profileID: ProfileID { meta.profileID }
    var startedAt: Date { meta.startedAt }
    func levels() -> RecordingLevels { recorder?.levels ?? RecordingLevels() }

    func stop() throws -> (meta: SessionMeta, systemAudioSuspect: Bool) {
        stopped += 1
        meta.mark(.recorded, .done)
        try SessionStore(paths: paths).update(meta)
        return (meta, suspect)
    }
}

@MainActor
final class FakeMicrophone: MicrophoneAccess {
    var status: MicrophoneStatus
    var answer: Bool
    var requests = 0

    init(status: MicrophoneStatus = .granted, answer: Bool = true) {
        self.status = status
        self.answer = answer
    }

    func request() async -> Bool {
        requests += 1
        status = answer ? .granted : .denied
        return answer
    }
}

/// Records pipeline calls; fails sessions listed in `failing`; tracks concurrency.
final class FakeProcessor: SessionProcessing {
    struct State {
        var calls: [ProcessingJob] = []
        var inFlight = 0
        var maxInFlight = 0
        var failing: Set<SessionID> = []
        /// Sessions whose review waits again: the run ends with `reviewed` blocked.
        var waiting: Set<SessionID> = []
    }

    let state = Mutex(State())
    let paths: ObserverPaths

    init(paths: ObserverPaths) { self.paths = paths }

    var calls: [ProcessingJob] { state.withLock { $0.calls } }
    var maxInFlight: Int { state.withLock { $0.maxInFlight } }
    func fail(_ session: SessionID) { _ = state.withLock { $0.failing.insert(session) } }
    func keepWaiting(_ session: SessionID) { _ = state.withLock { $0.waiting.insert(session) } }

    func process(
        profile: ProfileID, session: SessionID, from: PipelineStage?, config: ObserverConfig,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> SessionMeta {
        let (failing, waiting) = state.withLock { state -> (Bool, Bool) in
            state.calls.append(ProcessingJob(profile: profile, session: session, from: from))
            state.inFlight += 1
            state.maxInFlight = max(state.maxInFlight, state.inFlight)
            return (state.failing.contains(session), state.waiting.contains(session))
        }
        defer { state.withLock { $0.inFlight -= 1 } }
        onEvent(PipelineEvent(sessionID: session, stage: .transcribed, kind: .started, message: "started"))
        onEvent(PipelineEvent(sessionID: session, stage: .transcribed, kind: .progress, fraction: 0.5, message: "half"))
        onEvent(PipelineEvent(sessionID: session, stage: .transcribed, kind: .warning, message: "diarization fell back"))
        try await Task.sleep(for: .milliseconds(20))
        if failing {
            throw PipelineError(stage: .summarized, sessionID: session, message: "HTTP 500: boom")
        }
        return try SessionStore(paths: paths).update(profile: profile, id: session) { meta in
            if waiting {
                meta.mark(.transcribed, .done)
                meta.mark(.reviewed, .blocked, error: "waiting for answers")
                return
            }
            for stage in Pipeline.stages { meta.mark(stage, .done) }
        }
    }
}

final class FakeSpeakerNaming: SpeakerNamingService {
    let named = Mutex<[(Int, String)]>([])

    func speakers(profile: ProfileID, session: SessionID, config: ObserverConfig) throws -> [SessionSpeaker] {
        [
            SessionSpeaker(
                index: 0, label: "Puhuja 1", labelSource: .generic, speechSeconds: 40, segmentCount: 3,
                sampleQuote: "Hei kaikki", match: nil, bestScore: nil, enrolledPrintID: nil,
                clips: [SpeakerClip(track: .system, start: 3, end: 9), SpeakerClip(track: .system, start: 20, end: 32)])
        ]
    }

    func name(profile: ProfileID, session: SessionID, index: Int, as name: String, config: ObserverConfig) async throws
        -> SpeakerNamingResult
    {
        named.withLock { $0.append((index, name)) }
        let speaker = SessionSpeaker(
            index: index, label: name, labelSource: .user, speechSeconds: 40, segmentCount: 3, sampleQuote: nil,
            match: nil, bestScore: nil, enrolledPrintID: nil)
        return SpeakerNamingResult(
            speaker: speaker, previousLabel: "Puhuja 1",
            voicePrint: .skipped("fake"),
            relabelledSegments: 3, updatedFiles: [], ingestionPending: true)
    }
}

/// The review chat on the real review files, without a model. A turn records
/// the user's text as the answer to every open question (through
/// ``ReviewActions``, under the pipeline lock), streams a reply, and finishes;
/// it can be made to fail before or after that change.
final class FakeReviewChat: ReviewChatService {
    enum Failure: Sendable { case none, beforeChange, afterChange }

    struct State {
        var config: ObserverConfig?
        var messages: [SessionID: [ReviewChatMessage]] = [:]
        var sent: [String] = []
        var failure = Failure.none
        var releases = 0
        var deletes = 0
    }

    let paths: ObserverPaths
    let state = Mutex(State())
    let now: @Sendable () -> Date

    init(paths: ObserverPaths, now: @escaping @Sendable () -> Date = { Date() }) {
        self.paths = paths
        self.now = now
    }

    var sent: [String] { state.withLock { $0.sent } }
    var releases: Int { state.withLock { $0.releases } }
    var deletes: Int { state.withLock { $0.deletes } }
    func failNext(_ failure: Failure) { state.withLock { $0.failure = failure } }

    private func actions(_ config: ObserverConfig) -> ReviewActions { ReviewActions(paths: paths, config: config, now: now) }

    func thread(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChatThread {
        guard
            let review = try actions(config).review(profile: profile, session: session)
                ?? actions(config).unreviewed(profile: profile, session: session)
        else {
            throw ObserverError.notFound("session \(session) has not been reviewed yet")
        }
        let messages = state.withLock { state in
            state.messages[session] ?? [ReviewChatMessage(id: "first", role: .assistant, text: review.message, at: review.reviewedAt)]
        }
        return ReviewChatThread(sessionID: session, messages: messages, review: review)
    }

    func send(_ text: String, profile: ProfileID, session: SessionID, config: ObserverConfig)
        -> AsyncThrowingStream<ReviewChatEvent, any Error>
    {
        let failure = state.withLock { state -> Failure in
            state.sent.append(text)
            defer { state.failure = .none }
            return state.failure
        }
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    if failure == .beforeChange { throw ObserverError.io("the chat model is not reachable") }
                    let base = try await self.thread(profile: profile, session: session, config: config)
                    var needsProcessing = false
                    var done: [String] = []
                    for question in base.review.openQuestions {
                        let change = try await self.actions(config).answer(
                            profile: profile, session: session, question: question.id, answer: text)
                        needsProcessing = needsProcessing || change.needsProcessing
                        done.append("Answered \(question.id): \(text)")
                        continuation.yield(.action(done.last ?? ""))
                    }
                    if failure == .afterChange { throw ObserverError.io("the chat model stopped answering") }
                    continuation.yield(.text("Thanks"))
                    continuation.yield(.text("Thanks, noted."))
                    let message = ReviewChatMessage(role: .user, text: text, at: self.now())
                    let reply = ReviewChatMessage(role: .assistant, text: "Thanks, noted.", actions: done, at: self.now())
                    self.state.withLock { $0.messages[session] = base.messages + [message, reply] }
                    let review = try self.actions(config).review(profile: profile, session: session) ?? base.review
                    continuation.yield(
                        .finished(ReviewChatTurn(message: message, reply: reply, review: review, needsProcessing: needsProcessing)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    func release(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChange {
        state.withLock { $0.releases += 1 }
        return try await actions(config).release(profile: profile, session: session)
    }

    func delete(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChatThread {
        state.withLock { state in
            state.deletes += 1
            state.messages[session] = nil
        }
        return try await thread(profile: profile, session: session, config: config)
    }
}

/// A clock the test moves by hand, shared by the app model and the fake chat.
final class FakeClock: Sendable {
    private let time: Mutex<Date>
    init(_ now: Date = Date()) { time = Mutex(now) }

    var now: Date {
        get { time.withLock { $0 } }
        set { time.withLock { $0 = newValue } }
    }
}

@MainActor
final class FakeClipPlayer: ClipPlayerService {
    struct Played: Equatable {
        var file: String
        var start: Double
        var end: Double
    }
    var played: [Played] = []
    var stops = 0
    var failing = false
    private var onFinish: (@MainActor () -> Void)?

    func play(url: URL, start: Double, end: Double, onFinish: @escaping @MainActor () -> Void) throws {
        stop()
        if failing { throw ObserverError.invalidValue("no audio device") }
        played.append(Played(file: url.lastPathComponent, start: start, end: end))
        self.onFinish = onFinish
    }

    func stop() {
        stops += 1
        let finished = onFinish
        onFinish = nil
        finished?()
    }

    /// The clip reached its end.
    func finish() { stop() }
}

@MainActor
final class FakeClipboard: ClipboardService {
    var text: String?
    /// Image bytes on the clipboard.
    var image: Data?
    /// A file was copied (its bytes, if any, are ``image``).
    var fileCopied = false
    /// How often the image was read (peeking must not read it).
    var imageReads = 0
    func peek() -> ClipboardContents { text.map(ClipboardModel.measure) ?? .empty }
    func readText() -> String? { text }
    func peekImage() -> ClipboardImage { fileCopied ? .file : image == nil ? .none : .image }
    func readImage() -> Data? {
        imageReads += 1
        return image
    }
}

@MainActor
final class FakeSystem: SystemActions {
    var opened: [String] = []
    func open(_ url: URL) { opened.append(url.path) }
    func revealInFinder(_ url: URL) { opened.append("reveal \(url.path)") }
    func openMicrophonePrivacySettings() { opened.append("microphone settings") }
    func openSystemAudioPrivacySettings() { opened.append("system audio settings") }
    func openLocalNetworkPrivacySettings() { opened.append("local network settings") }
}

@MainActor
final class FakeActivity: ActivityService {
    var active: Set<ActivityToken> = []
    var begun = 0
    func begin(_ reason: String) -> ActivityToken {
        begun += 1
        let token = ActivityToken()
        active.insert(token)
        return token
    }
    func end(_ token: ActivityToken) { active.remove(token) }
}

@MainActor
final class FakeLoginItem: LoginItemService {
    var isEnabled = false
    var calls: [Bool] = []
    func setEnabled(_ enabled: Bool) throws {
        calls.append(enabled)
        isEnabled = enabled
    }
}

@MainActor
final class FakeNotifications: NotificationService {
    var authorizationRequests = 0
    var allow = true
    var posted: [String] = []
    func requestAuthorization() async -> Bool {
        authorizationRequests += 1
        return allow
    }
    func post(title: String, body: String) { posted.append("\(title): \(body)") }
}

/// An inference provider registered as `openai-compatible` (the kind a fresh
/// configuration has), with that provider's settings and no network: a base
/// URL must be http(s), the default model is `fake-model`, and its check fails
/// for a base URL containing "down" and answers for any other.
struct FakeProvider: InferenceProvider {
    let settings: [ConnectionSetting]

    var kind: String { ProviderConnection.legacyKind }
    var name: String { "OpenAI-compatible endpoint" }

    func normalize(_ value: String, for setting: ConnectionSetting) throws -> String {
        guard setting.key == "baseURL" else { return value }
        guard let url = URL(string: value), ["http", "https"].contains(url.scheme ?? ""), url.host() != nil else {
            throw ObserverError.invalidValue("not an http(s) URL: \(value)")
        }
        return value
    }

    func modelName(_ connection: ProviderConnection) -> String { connection["model"] ?? "fake-model" }

    func check(_ connection: ProviderConnection, timeout: TimeInterval) async -> ProviderCheck {
        let url = connection["baseURL"] ?? "http://127.0.0.1:11434/v1"
        return url.contains("down")
            ? ProviderCheck(ok: false, summary: "\(url) is not reachable")
            : ProviderCheck(ok: true, summary: "\(url) answered HTTP 200 in 1 ms")
    }

    /// Two models named after the host; a base URL with "down" in it fails, one with "nolist" cannot list.
    func models(_ connection: ProviderConnection, timeout: TimeInterval) async throws -> [String]? {
        let url = connection["baseURL"] ?? "http://127.0.0.1:11434/v1"
        if url.contains("down") { throw ProviderUnavailable(message: "\(url) is not reachable") }
        if url.contains("nolist") { return nil }
        let host = URL(string: url)?.host() ?? "x"
        return ["\(host)-a", "\(host)-b"]
    }

    /// The chat and speech providers, as the OpenAI-compatible ones describe their settings.
    static let providers: InferenceProviders = {
        func settings(_ keys: [String]) -> [ConnectionSetting] {
            keys.map {
                ConnectionSetting(key: $0, label: $0, isFilePath: $0 == "apiKeyFile", isRequired: false, isModel: $0 == "model")
            }
        }
        return InferenceProviders(
            chat: ProviderRegistry(role: .chat, [FakeProvider(settings: settings(["baseURL", "model", "apiKeyFile"]))]),
            speech: ProviderRegistry(
                role: .speech, [FakeProvider(settings: settings(["baseURL", "model", "language", "apiKeyFile"]))]))
    }()
}

/// All fakes for one test, with the AppModel built on them.
@MainActor
struct Harness {
    let paths: ObserverPaths
    let recorder: FakeRecorder
    let microphone: FakeMicrophone
    let processor: FakeProcessor
    let naming: FakeSpeakerNaming
    let reviewChat: FakeReviewChat
    let clock: FakeClock
    let clipPlayer: FakeClipPlayer
    let clipboard: FakeClipboard
    let system: FakeSystem
    let activity: FakeActivity
    let loginItem: FakeLoginItem
    let notifications: FakeNotifications
    let services: AppServices

    init(paths: ObserverPaths, microphone: FakeMicrophone = FakeMicrophone()) {
        self.paths = paths
        recorder = FakeRecorder(paths: paths)
        self.microphone = microphone
        processor = FakeProcessor(paths: paths)
        naming = FakeSpeakerNaming()
        let clock = FakeClock()
        self.clock = clock
        reviewChat = FakeReviewChat(paths: paths, now: { clock.now })
        clipPlayer = FakeClipPlayer()
        clipboard = FakeClipboard()
        system = FakeSystem()
        activity = FakeActivity()
        loginItem = FakeLoginItem()
        notifications = FakeNotifications()
        services = AppServices(
            recorder: recorder, microphone: microphone, processor: processor, speakerNaming: naming, reviewChat: reviewChat,
            clipPlayer: clipPlayer, clipboard: clipboard, system: system, activity: activity, loginItem: loginItem,
            notifications: notifications,
            health: HealthChecker(
                brain: BrainEngines([FakeBrainBackend()]), providers: FakeProvider.providers,
                diarizationModels: { _, _ in (true, "/models") },
                prompts: { "/prompts" }),
            discard: SessionRemoval.erase, now: { clock.now })
    }

    func app() -> AppModel { AppModel(paths: paths, services: services, autoTick: false) }

}

/// A memory engine registered as `gbrain` (the kind profiles get by default),
/// with gbrain's two settings, `url` and `credentialsFile`, and no network:
/// nothing is written or searched, a URL loses a trailing `/mcp`, and in
/// connection checks a profile whose server URL contains "broken" fails, any
/// other configured one is connected.
struct FakeBrainBackend: BrainEngine {
    var kind: String { "gbrain" }
    var name: String { "gbrain" }
    var settings: [ConnectionSetting] {
        [
            ConnectionSetting(key: "url", label: "gbrain server", placeholder: "http://127.0.0.1:7433"),
            ConnectionSetting(key: "credentialsFile", label: "Credentials file", isFilePath: true),
        ]
    }

    func normalize(_ value: String, for setting: ConnectionSetting) throws -> String {
        setting.key == "url" && value.hasSuffix("/mcp") ? String(value.dropLast(4)) : value
    }

    func ingestor(for profile: Profile) throws -> any BrainIngesting {
        throw BrainNotConnected(profile: profile.id, message: "not connected")
    }

    func searcher(for profile: Profile) throws -> any BrainSearching {
        throw BrainNotConnected(profile: profile.id, message: "not connected")
    }

    func check(_ profile: Profile, timeout: TimeInterval) async -> BrainConnectionCheck {
        guard let url = profile.brain["url"] else {
            return BrainConnectionCheck(
                profile: profile.id, server: nil, outcome: .notConfigured, summary: "Not connected to a gbrain server")
        }
        if url.contains("broken") {
            let message = "gbrain server \(url) is not reachable"
            return BrainConnectionCheck(profile: profile.id, server: url, outcome: .failed(message), summary: message)
        }
        return BrainConnectionCheck(
            profile: profile.id, server: url, outcome: .connected, summary: "Connected to \(url) as observer (read, write)")
    }
}

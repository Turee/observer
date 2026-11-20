import Foundation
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
    }

    let state = Mutex(State())
    let paths: ObserverPaths

    init(paths: ObserverPaths) { self.paths = paths }

    var calls: [ProcessingJob] { state.withLock { $0.calls } }
    var maxInFlight: Int { state.withLock { $0.maxInFlight } }
    func fail(_ session: SessionID) { _ = state.withLock { $0.failing.insert(session) } }

    func process(
        profile: ProfileID, session: SessionID, from: PipelineStage?, config: ObserverConfig,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> SessionMeta {
        let failing = state.withLock { state -> Bool in
            state.calls.append(ProcessingJob(profile: profile, session: session, from: from))
            state.inFlight += 1
            state.maxInFlight = max(state.maxInFlight, state.inFlight)
            return state.failing.contains(session)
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
    func peek() -> ClipboardContents { text.map(ClipboardModel.measure) ?? .empty }
    func readText() -> String? { text }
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

/// HTTP stub answering every request with one status, recording the requests.
final class StubTransport: HTTPTransport {
    let status: Int
    let error: URLError?
    let requests = Mutex<[URLRequest]>([])

    init(status: Int = 200, error: URLError? = nil) {
        self.status = status
        self.error = error
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.withLock { $0.append(request) }
        if let error { throw error }
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { throw URLError(.badURL) }
        return (Data("{}".utf8), response)
    }

    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        try await send(request)
    }
}

/// All fakes for one test, with the AppModel built on them.
@MainActor
struct Harness {
    let paths: ObserverPaths
    let recorder: FakeRecorder
    let microphone: FakeMicrophone
    let processor: FakeProcessor
    let naming: FakeSpeakerNaming
    let clipPlayer: FakeClipPlayer
    let clipboard: FakeClipboard
    let system: FakeSystem
    let activity: FakeActivity
    let loginItem: FakeLoginItem
    let notifications: FakeNotifications
    let services: AppServices

    init(paths: ObserverPaths, microphone: FakeMicrophone = FakeMicrophone(), transport: StubTransport = StubTransport()) {
        self.paths = paths
        recorder = FakeRecorder(paths: paths)
        self.microphone = microphone
        processor = FakeProcessor(paths: paths)
        naming = FakeSpeakerNaming()
        clipPlayer = FakeClipPlayer()
        clipboard = FakeClipboard()
        system = FakeSystem()
        activity = FakeActivity()
        loginItem = FakeLoginItem()
        notifications = FakeNotifications()
        services = AppServices(
            recorder: recorder, microphone: microphone, processor: processor, speakerNaming: naming,
            clipPlayer: clipPlayer, clipboard: clipboard, system: system, activity: activity, loginItem: loginItem,
            notifications: notifications,
            health: HealthChecker(
                transport: transport, gbrainConnection: Harness.fakeConnection, diarizationModels: { _, _ in (true, "/models") },
                prompts: { "/prompts" }))
    }

    func app() -> AppModel { AppModel(paths: paths, services: services, autoTick: false) }

    /// Connection checks without a network: a profile whose server URL contains
    /// "broken" fails, any other configured one is connected.
    static let fakeConnection: @Sendable (Profile) async -> GbrainConnectionCheck = { profile in
        guard let url = profile.gbrainURL else {
            return GbrainConnectionCheck(profile: profile.id, server: nil, outcome: .notConfigured)
        }
        if url.contains("broken") {
            return GbrainConnectionCheck(profile: profile.id, server: url, outcome: .failed("gbrain server \(url) is not reachable"))
        }
        return GbrainConnectionCheck(
            profile: profile.id, server: url, outcome: .connected,
            identity: GbrainIdentity(clientID: "gbrain_cl_test", clientName: "observer", scopes: ["read", "write"]))
    }
}

import AVFoundation
import Foundation
import Synchronization
import Testing

@testable import ObserverCore

/// Records requests and answers them with canned responses.
final class StubTransport: HTTPTransport {
    struct Recorded: @unchecked Sendable {
        var request: URLRequest
        var body: Data
    }

    private struct State: @unchecked Sendable {
        var responses: [(Int, Data)]
        var recorded: [Recorded] = []
    }

    private let state: Mutex<State>

    init(responses: [(Int, Data)]) { state = Mutex(State(responses: responses)) }

    var recorded: [Recorded] { state.withLock { $0.recorded } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try answer(request, body: request.httpBody ?? Data())
    }

    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        try answer(request, body: try Data(contentsOf: file))
    }

    private func answer(_ request: URLRequest, body: Data) throws -> (Data, HTTPURLResponse) {
        let (status, data) = state.withLock { state -> (Int, Data) in
            state.recorded.append(Recorded(request: request, body: body))
            return state.responses.isEmpty ? (500, Data("no response".utf8)) : state.responses.removeFirst()
        }
        let url = request.url ?? URL(fileURLWithPath: "/")
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
            throw ObserverError.io("cannot build response")
        }
        return (data, response)
    }
}

/// Speech-to-text fake: answers from a closure, counts calls and the largest number in flight.
final class FakeSTT: SpeechTranscribing {
    private struct State {
        var calls: [(file: String, duration: Double)] = []
        var inFlight = 0
        var maxInFlight = 0
        var failing = false
        var delay: Duration = .zero
    }

    private let state = Mutex(State())
    let answer: @Sendable (URL, Double) -> [STTSegment]

    init(answer: @escaping @Sendable (URL, Double) -> [STTSegment]) { self.answer = answer }

    var calls: [(file: String, duration: Double)] { state.withLock { $0.calls } }
    var maxInFlight: Int { state.withLock { $0.maxInFlight } }
    var failing: Bool {
        get { state.withLock { $0.failing } }
        set { state.withLock { $0.failing = newValue } }
    }
    var delay: Duration {
        get { state.withLock { $0.delay } }
        set { state.withLock { $0.delay = newValue } }
    }

    func transcribe(file: URL, durationSeconds: Double) async throws -> [STTSegment] {
        let (fail, wait) = state.withLock { state in
            state.calls.append((file.lastPathComponent, durationSeconds))
            state.inFlight += 1
            state.maxInFlight = max(state.maxInFlight, state.inFlight)
            return (state.failing, state.delay)
        }
        defer { state.withLock { $0.inFlight -= 1 } }
        if wait > .zero { try await Task.sleep(for: wait) }
        if fail { throw URLError(.cannotConnectToHost) }
        return answer(file, durationSeconds)
    }
}

/// Chat fake: returns queued responses (or a default notes JSON) and records requests.
final class FakeChat: ChatCompleting {
    private struct State: @unchecked Sendable {
        var queue: [ChatResponse]
        var requests: [ChatRequest] = []
    }

    private let state: Mutex<State>
    var modelName: String { "fake-model" }

    init(queue: [ChatResponse] = []) { state = Mutex(State(queue: queue)) }

    var requests: [ChatRequest] { state.withLock { $0.requests } }
    var callCount: Int { state.withLock { $0.requests.count } }

    func enqueue(_ response: ChatResponse) { state.withLock { $0.queue.append(response) } }

    func complete(_ request: ChatRequest) async throws -> ChatResponse {
        state.withLock { state in
            state.requests.append(request)
            if !state.queue.isEmpty { return state.queue.removeFirst() }
            return ChatResponse(
                content: FakeChat.notesJSON(title: "Testikokous"), finishReason: "stop", promptTokens: 10, completionTokens: 5)
        }
    }

    static func notesJSON(title: String, owner: String? = "Minä") -> String {
        let ownerValue = owner.map { "\"\($0)\"" } ?? "null"
        return """
            {"title":"\(title)","summary":"Sovittiin julkaisusta.","decisions":[{"decision":"Julkaistaan tiistaina.","rationale":null}],\
            "action_items":[{"task":"Testata versio.","owner":\(ownerValue),"due_text":"tiistaina","due_date":"2026-11-24"}],\
            "open_questions":[],"people":[{"name":"Matti","role":null},{"name":"Muut","role":null}],"projects":["Observer"]}
            """
    }
}

/// Brain fake: records pages.
final class FakeBrain: BrainIngesting {
    private let state = Mutex<[BrainPage]>([])

    var pages: [BrainPage] { state.withLock { $0 } }

    func ingest(_ page: BrainPage, progress: @Sendable (String) -> Void) async throws -> IngestReport {
        let noop = state.withLock { pages in
            defer { pages.append(page) }
            return pages.last == page
        }
        return IngestReport(
            slug: page.slug, profileID: ObserverConfig.defaultProfileID,
            status: noop ? "skipped" : "created_or_updated", noop: noop, revision: nil, wallSeconds: 0)
    }
}

/// A knowledge base backend made of closures. By default a profile is not
/// connected: the ingestor and the searcher throw ``BrainNotConnected`` and the
/// check says `notConfigured`.
struct FakeBrainBackend: BrainBackend {
    var name = "fake"
    var makeIngestor: @Sendable (Profile) throws -> any BrainIngesting = { throw FakeBrainBackend.notConnected($0) }
    var makeSearcher: @Sendable (Profile) throws -> any BrainSearching = { throw FakeBrainBackend.notConnected($0) }
    var runCheck: @Sendable (Profile, TimeInterval) async -> BrainConnectionCheck = { profile, _ in
        BrainConnectionCheck(profile: profile.id, server: nil, outcome: .notConfigured, summary: "not configured")
    }

    /// Every profile writes to `ingestor` (when given) and searches `searcher` (when given).
    init(ingestor: (any BrainIngesting)? = nil, searcher: (any BrainSearching)? = nil) {
        if let ingestor { makeIngestor = { _ in ingestor } }
        if let searcher { makeSearcher = { _ in searcher } }
    }

    static func notConnected(_ profile: Profile) -> BrainNotConnected {
        BrainNotConnected(profile: profile.id, message: "profile \(profile.id) is not connected")
    }

    func ingestor(for profile: Profile) throws -> any BrainIngesting { try makeIngestor(profile) }
    func searcher(for profile: Profile) throws -> any BrainSearching { try makeSearcher(profile) }
    func check(_ profile: Profile, timeout: TimeInterval) async -> BrainConnectionCheck {
        await runCheck(profile, timeout)
    }
}

enum TestAudio {
    /// Writes a 16 kHz mono 16-bit WAV of `seconds` (a quiet sine).
    static func writeWAV(_ url: URL, seconds: Double, sampleRate: Int = 16_000) throws {
        let writer = try PCM16WAVFile(url: url, sampleRate: sampleRate)
        let samples = (0..<Int(seconds * Double(sampleRate))).map { Float(sin(Double($0) * 0.05) * 0.2) }
        try samples.withUnsafeBufferPointer { try writer.append($0) }
        try writer.finish()
    }

    /// Writes a 48 kHz stereo Float32 WAV, like the capture fixtures.
    static func writeStereo48k(_ url: URL, seconds: Double) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * 48_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0..<2 {
            let data = try #require(buffer.floatChannelData?[channel])
            for index in 0..<Int(frames) { data[index] = Float(sin(Double(index) * 0.02) * 0.3) }
        }
        try file.write(from: buffer)
    }
}

/// A temporary key file holding a fake key.
func makeKeyFile(in root: TempRoot, key: String = "test-key-123") throws -> String {
    let url = root.url.appending(path: "key-\(key).txt")
    try Data("\(key)\n".utf8).write(to: url)
    return url.path
}

/// A pipeline with fakes around a fresh root and default config.
struct PipelineFixture {
    let root = TempRoot()
    let stt: FakeSTT
    let chat = FakeChat()
    let brain = FakeBrain()
    var config: ObserverConfig
    var store: SessionStore { SessionStore(paths: root.paths) }

    init(stt: FakeSTT) {
        self.stt = stt
        config = ObserverConfig.defaults(paths: root.paths)
        config.userDisplayName = "Ture"
    }

    func pipeline(
        reviewer: (any TranscriptReviewing)? = nil, search: (any BrainSearching)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws -> Pipeline {
        let prompts = try PromptLibrary.load()
        let brain = brain
        return Pipeline(
            paths: root.paths, config: config,
            services: PipelineServices(
                stt: stt, chat: chat, prompts: { prompts }, brain: FakeBrainBackend(ingestor: brain, searcher: search),
                reviewer: reviewer),
            timeZone: TimeZone(identifier: "Europe/Helsinki") ?? .current, now: now)
    }

    /// A recorded meeting with two 10-second tracks, started 2026-11-18 13:06 Helsinki (a Wednesday).
    func meeting() throws -> SessionMeta {
        let start = Date(timeIntervalSince1970: 1_795_000_000)
        var meta = try store.create(profile: config.activeProfileID, kind: .meeting, title: "", startedAt: start)
        let directory = store.directory(for: meta)
        for (role, offset) in [(TrackRole.mic, 0.25), (TrackRole.system, 0.5)] {
            try TestAudio.writeWAV(directory.appending(path: role.fileName), seconds: 10)
            meta.setTrack(TrackInfo(role: role, file: role.fileName, sampleRate: 16_000, channels: 1, startOffsetSeconds: offset, frames: 160_000))
        }
        meta.mark(.recorded, .done)
        try store.update(meta)
        return meta
    }
}

/// Collects pipeline events.
final class EventLog: Sendable {
    private let events = Mutex<[PipelineEvent]>([])
    func append(_ event: PipelineEvent) { events.withLock { $0.append(event) } }
    var all: [PipelineEvent] { events.withLock { $0 } }
}

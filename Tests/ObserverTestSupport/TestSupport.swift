// Fakes and fixtures shared by the test targets. Declarations are `package`:
// visible to every target in this package, never to a client of it.

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Synchronization
import Testing

import ObserverCore

/// A throwaway root under $TMPDIR, removed when the test ends.
package final class TempRoot {
    /// The root directory.
    package let url: URL
    /// Observer's paths under the root.
    package var paths: ObserverPaths { ObserverPaths(root: url) }

    /// Creates a fresh root.
    package init() {
        url = FileManager.default.temporaryDirectory.appending(path: "observer-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// Records requests and answers them with canned responses.
package final class StubTransport: HTTPTransport {
    /// One request as sent, with its body.
    package struct Recorded: @unchecked Sendable {
        /// The request.
        package var request: URLRequest
        /// Its body (the uploaded file for an upload).
        package var body: Data
    }

    private struct State: @unchecked Sendable {
        var responses: [(Int, Data)]
        var recorded: [Recorded] = []
    }

    private let state: Mutex<State>

    /// Answers requests with `responses` (status, body) in order, then with HTTP 500.
    package init(responses: [(Int, Data)]) { state = Mutex(State(responses: responses)) }

    /// The requests sent so far.
    package var recorded: [Recorded] { state.withLock { $0.recorded } }

    /// Records `request` and answers with the next response.
    package func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try answer(request, body: request.httpBody ?? Data())
    }

    /// Records `request` with the file as its body and answers with the next response.
    package func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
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
package final class FakeSTT: SpeechTranscribing {
    private struct State {
        var calls: [(file: String, duration: Double)] = []
        var inFlight = 0
        var maxInFlight = 0
        var failing = false
        var delay: Duration = .zero
    }

    private let state = Mutex(State())
    /// The segments for a file and its duration.
    package let answer: @Sendable (URL, Double) -> [STTSegment]

    /// A transcriber answering with `answer`.
    package init(answer: @escaping @Sendable (URL, Double) -> [STTSegment]) { self.answer = answer }

    /// The file names and durations transcribed, in order.
    package var calls: [(file: String, duration: Double)] { state.withLock { $0.calls } }
    /// The most calls that ran at once.
    package var maxInFlight: Int { state.withLock { $0.maxInFlight } }
    /// When true, every call fails as if the server were unreachable.
    package var failing: Bool {
        get { state.withLock { $0.failing } }
        set { state.withLock { $0.failing = newValue } }
    }
    /// How long each call takes.
    package var delay: Duration {
        get { state.withLock { $0.delay } }
        set { state.withLock { $0.delay = newValue } }
    }

    /// Records the call and answers with ``answer``.
    package func transcribe(file: URL, durationSeconds: Double) async throws -> [STTSegment] {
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
package final class FakeChat: ChatCompleting {
    private struct State: @unchecked Sendable {
        var queue: [ChatResponse]
        var requests: [ChatRequest] = []
    }

    private let state: Mutex<State>
    /// Always `fake-model`.
    package var modelName: String { "fake-model" }

    /// A chat answering with `queue` first.
    package init(queue: [ChatResponse] = []) { state = Mutex(State(queue: queue)) }

    /// The requests received, in order.
    package var requests: [ChatRequest] { state.withLock { $0.requests } }
    /// How many requests were received.
    package var callCount: Int { state.withLock { $0.requests.count } }

    /// Queues an answer.
    package func enqueue(_ response: ChatResponse) { state.withLock { $0.queue.append(response) } }

    /// Records the request and answers with the next queued response, or with notes titled "Testikokous".
    package func complete(_ request: ChatRequest) async throws -> ChatResponse {
        state.withLock { state in
            state.requests.append(request)
            if !state.queue.isEmpty { return state.queue.removeFirst() }
            return ChatResponse(
                content: FakeChat.notesJSON(title: "Testikokous"), finishReason: "stop", promptTokens: 10, completionTokens: 5)
        }
    }

    /// Notes JSON as the summary prompt asks for, with `title` and an action item owned by `owner`.
    package static func notesJSON(title: String, owner: String? = "Minä") -> String {
        let ownerValue = owner.map { "\"\($0)\"" } ?? "null"
        return """
            {"title":"\(title)","summary":"Sovittiin julkaisusta.","decisions":[{"decision":"Julkaistaan tiistaina.","rationale":null}],\
            "action_items":[{"task":"Testata versio.","owner":\(ownerValue),"due_text":"tiistaina","due_date":"2026-11-24"}],\
            "open_questions":[],"people":[{"name":"Matti","role":null},{"name":"Muut","role":null}],"projects":["Observer"]}
            """
    }
}

/// Brain fake: records pages.
package final class FakeBrain: BrainIngesting {
    private let state = Mutex<[BrainPage]>([])

    /// The pages written, in order.
    package var pages: [BrainPage] { state.withLock { $0 } }

    /// Records the page; a repeat of the last page is a no-op.
    package func ingest(_ page: BrainPage, progress: @Sendable (String) -> Void) async throws -> IngestReport {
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
package struct FakeBrainBackend: BrainBackend {
    /// `fake`.
    package func name(for profile: Profile) -> String { "fake" }
    /// The ingestor for a profile.
    package var makeIngestor: @Sendable (Profile) throws -> any BrainIngesting = { throw FakeBrainBackend.notConnected($0) }
    /// The searcher for a profile.
    package var makeSearcher: @Sendable (Profile) throws -> any BrainSearching = { throw FakeBrainBackend.notConnected($0) }
    /// The connection check.
    package var runCheck: @Sendable (Profile, TimeInterval) async -> BrainConnectionCheck = { profile, _ in
        BrainConnectionCheck(profile: profile.id, server: nil, outcome: .notConfigured, summary: "not configured")
    }

    /// Every profile writes to `ingestor` (when given) and searches `searcher` (when given).
    package init(ingestor: (any BrainIngesting)? = nil, searcher: (any BrainSearching)? = nil) {
        if let ingestor { makeIngestor = { _ in ingestor } }
        if let searcher { makeSearcher = { _ in searcher } }
    }

    /// The fake's ``BrainNotConnected``.
    package static func notConnected(_ profile: Profile) -> BrainNotConnected {
        BrainNotConnected(profile: profile.id, message: "profile \(profile.id) is not connected")
    }

    /// ``makeIngestor``.
    package func ingestor(for profile: Profile) throws -> any BrainIngesting { try makeIngestor(profile) }
    /// ``makeSearcher``.
    package func searcher(for profile: Profile) throws -> any BrainSearching { try makeSearcher(profile) }
    /// ``runCheck``.
    package func check(_ profile: Profile, timeout: TimeInterval) async -> BrainConnectionCheck {
        await runCheck(profile, timeout)
    }
}

/// A memory engine for registry tests, backed by a ``FakeBrainBackend``. Its
/// settings are a required `url` (a trailing `/` is dropped, a value
/// containing "bad" is refused, and two profiles may not share one; alias
/// `address`), a required `token`, and an optional `note`.
package struct FakeBrainEngine: BrainEngine {
    package var kind: String
    package var name: String
    /// Where the backend calls go.
    package var backend: FakeBrainBackend

    package init(kind: String = "fake", name: String? = nil, backend: FakeBrainBackend = FakeBrainBackend()) {
        self.kind = kind
        self.name = name ?? kind
        self.backend = backend
    }

    package var settings: [ConnectionSetting] {
        [
            ConnectionSetting(key: "url", label: "Server", placeholder: "http://fake", aliases: ["address"]),
            ConnectionSetting(key: "token", label: "Token file", isFilePath: true),
            ConnectionSetting(key: "note", label: "Note", isRequired: false),
        ]
    }

    package func normalize(_ value: String, for setting: ConnectionSetting) throws -> String {
        guard setting.key == "url" else { return value }
        if value.contains("bad") { throw ObserverError.invalidValue("bad url \(value)") }
        return value.hasSuffix("/") ? String(value.dropLast()) : value
    }

    package func issues(_ profiles: [Profile]) -> [String] {
        var seen: [String: ProfileID] = [:]
        var issues: [String] = []
        for profile in profiles {
            guard let url = profile.brain["url"] else { continue }
            if let other = seen[url] { issues.append("profiles \(other) and \(profile.id) share \(url)") }
            seen[url] = profile.id
        }
        return issues
    }

    package func ingestor(for profile: Profile) throws -> any BrainIngesting { try backend.ingestor(for: profile) }
    package func searcher(for profile: Profile) throws -> any BrainSearching { try backend.searcher(for: profile) }
    package func check(_ profile: Profile, timeout: TimeInterval) async -> BrainConnectionCheck {
        await backend.check(profile, timeout: timeout)
    }
}

extension BrainEngines {
    /// A registry of one ``FakeBrainEngine`` registered as `gbrain`, the kind
    /// profiles get by default, for tests that only need profiles to save.
    package static var fake: BrainEngines { BrainEngines([FakeBrainEngine(kind: BrainConnection.legacyKind)]) }
}

/// An inference provider for registry and configuration tests, with no
/// network. Its settings are an optional `url` (a trailing `/` is dropped, a
/// value containing "bad" is refused; alias `address`), an optional `model`
/// (default `fake-model`) and, when ``needsToken`` is true, a required `token`
/// file. Its check fails for a `url` containing "down". As a speech provider
/// its transcriber answers with one segment whose text is the provider's kind.
package struct FakeInferenceProvider: SpeechProvider {
    package var kind: String
    package var name: String
    /// Whether the `token` setting is offered, and required.
    package var needsToken: Bool

    package init(kind: String = "fake", name: String? = nil, needsToken: Bool = false) {
        self.kind = kind
        self.name = name ?? kind
        self.needsToken = needsToken
    }

    package var settings: [ConnectionSetting] {
        [
            ConnectionSetting(
                key: "url", label: "Server", placeholder: "http://fake", help: "A fake server.", isRequired: false,
                aliases: ["address"]),
            ConnectionSetting(key: "model", label: "Model", placeholder: "fake-model", isRequired: false),
        ] + (needsToken ? [ConnectionSetting(key: "token", label: "Token file", isFilePath: true)] : [])
    }

    package func normalize(_ value: String, for setting: ConnectionSetting) throws -> String {
        guard setting.key == "url" else { return value }
        if value.contains("bad") { throw ObserverError.invalidValue("bad url \(value)") }
        return value.hasSuffix("/") ? String(value.dropLast()) : value
    }

    package func modelName(_ connection: ProviderConnection) -> String { connection["model"] ?? "fake-model" }

    package func check(_ connection: ProviderConnection, timeout: TimeInterval) async -> ProviderCheck {
        let url = connection["url"] ?? "http://fake"
        return url.contains("down")
            ? ProviderCheck(ok: false, summary: "\(url) is not reachable")
            : ProviderCheck(ok: true, summary: "\(url) answered", notices: ["\(kind) checked"])
    }

    package func transcriber(_ connection: ProviderConnection) throws -> any SpeechTranscribing {
        if needsToken, connection["token"] == nil { throw ObserverError.invalidValue("\(kind) needs a token") }
        let kind = kind
        return FakeSTT { _, duration in [STTSegment(start: 0, end: duration, text: kind)] }
    }
}

extension InferenceProviders {
    /// A ``FakeInferenceProvider`` registered as the chat and the speech
    /// provider under ``ProviderConnection/legacyKind``, the kind a fresh
    /// configuration has, for tests that only need a configuration to save.
    package static var fake: InferenceProviders {
        let provider = FakeInferenceProvider(kind: ProviderConnection.legacyKind)
        return InferenceProviders(
            chat: ProviderRegistry(role: .chat, [provider]), speech: ProviderRegistry(role: .speech, [provider]))
    }
}

/// Audio files for tests.
package enum TestAudio {
    /// Writes a 16 kHz mono 16-bit WAV of `seconds` (a quiet sine).
    package static func writeWAV(_ url: URL, seconds: Double, sampleRate: Int = 16_000) throws {
        let writer = try PCM16WAVFile(url: url, sampleRate: sampleRate)
        let samples = (0..<Int(seconds * Double(sampleRate))).map { Float(sin(Double($0) * 0.05) * 0.2) }
        try samples.withUnsafeBufferPointer { try writer.append($0) }
        try writer.finish()
    }

    /// Writes a 48 kHz stereo Float32 WAV, like the capture fixtures.
    package static func writeStereo48k(_ url: URL, seconds: Double) throws {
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
package func makeKeyFile(in root: TempRoot, key: String = "test-key-123") throws -> String {
    let url = root.url.appending(path: "key-\(key).txt")
    try Data("\(key)\n".utf8).write(to: url)
    return url.path
}

/// A pipeline with fakes around a fresh root and default config.
package struct PipelineFixture {
    /// The fixture's root.
    package let root = TempRoot()
    /// The transcriber.
    package let stt: FakeSTT
    /// The chat model.
    package let chat = FakeChat()
    /// The knowledge base pages are written to.
    package let brain = FakeBrain()
    /// The configuration (defaults, user "Ture").
    package var config: ObserverConfig
    /// The session store under the root.
    package var store: SessionStore { SessionStore(paths: root.paths) }

    /// A fixture transcribing with `stt`.
    package init(stt: FakeSTT) {
        self.stt = stt
        config = ObserverConfig.defaults(paths: root.paths)
        config.userDisplayName = "Ture"
    }

    /// A pipeline on the fakes, with `reviewer`, `search`, `textRecognizer`
    /// and `imageReader` when given.
    package func pipeline(
        reviewer: (any TranscriptReviewing)? = nil, search: (any BrainSearching)? = nil,
        textRecognizer: (any TextRecognizing)? = nil, imageReader: (any ImageReading)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws -> Pipeline {
        let prompts = try PromptLibrary.load()
        let brain = brain
        return Pipeline(
            paths: root.paths, config: config,
            services: PipelineServices(
                stt: stt, chat: chat, prompts: { prompts }, brain: FakeBrainBackend(ingestor: brain, searcher: search),
                reviewer: reviewer, textRecognizer: textRecognizer, imageReader: imageReader),
            timeZone: TimeZone(identifier: "Europe/Helsinki") ?? .current, now: now)
    }

    /// Speech for ``FakeSTT``: one line on the microphone track, one on the system track.
    package static func speech(_ file: URL, _ duration: Double) -> [STTSegment] {
        file.lastPathComponent == "mic.wav"
            ? [STTSegment(start: 1, end: 3, text: "Minä testaan version maanantaina.")]
            : [STTSegment(start: 4, end: 6, text: "Hyvä, julkaistaan tiistaina.")]
    }

    /// A recorded meeting with two 10-second tracks, started 2026-11-18 13:06 Helsinki (a Wednesday).
    package func meeting() throws -> SessionMeta {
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
package final class EventLog: Sendable {
    private let events = Mutex<[PipelineEvent]>([])
    /// Creates an empty log.
    package init() {}
    /// Records an event.
    package func append(_ event: PipelineEvent) { events.withLock { $0.append(event) } }
    /// The events so far, in order.
    package var all: [PipelineEvent] { events.withLock { $0 } }
}

/// Text recognition fake: answers with fixed lines (or fails) and records the calls.
package final class FakeTextRecognizer: TextRecognizing {
    private struct State {
        var lines: [RecognizedLine]
        var failing = false
        var calls: [(image: URL, languages: [String])] = []
    }

    private let state: Mutex<State>
    /// "Fake OCR".
    package var engineName: String { "Fake OCR" }

    /// A recogniser that finds `lines` (one recognised line each).
    package init(lines: [String] = []) { state = Mutex(State(lines: lines.map { RecognizedLine(text: $0) })) }

    /// The images and languages asked for, in order.
    package var calls: [(image: URL, languages: [String])] { state.withLock { $0.calls } }
    /// When true, every call fails.
    package var failing: Bool {
        get { state.withLock { $0.failing } }
        set { state.withLock { $0.failing = newValue } }
    }

    /// Records the call and answers with the lines.
    package func recognizeText(in image: URL, languages: [String]) async throws -> RecognizedText {
        let (lines, fail) = state.withLock { state in
            state.calls.append((image, languages))
            return (state.lines, state.failing)
        }
        if fail { throw ObserverError.io("the recogniser broke") }
        return RecognizedText(lines: lines)
    }
}

/// Image reader fake: answers with a fixed record (or fails) and records the requests.
package final class FakeImageReader: ImageReading {
    private struct State: @unchecked Sendable {
        var answer: String
        var error: (any Error)?
        var requests: [ImageReadingRequest] = []
    }

    private let state: Mutex<State>
    /// "fake-vision-model".
    package var modelName: String { "fake-vision-model" }

    /// A reader answering with `answer`.
    package init(answer: String = "Matti: moi") { state = Mutex(State(answer: answer)) }

    /// The requests received, in order.
    package var requests: [ImageReadingRequest] { state.withLock { $0.requests } }
    /// When set, every call throws it.
    package var error: (any Error)? {
        get { state.withLock { $0.error } }
        set { state.withLock { $0.error = newValue } }
    }
    /// The record's text.
    package var answer: String {
        get { state.withLock { $0.answer } }
        set { state.withLock { $0.answer = newValue } }
    }

    /// Records the request and answers with ``answer``.
    package func read(_ request: ImageReadingRequest) async throws -> ImageRecord {
        let (answer, error) = state.withLock { state in
            state.requests.append(request)
            return (state.answer, state.error)
        }
        if let error { throw error }
        return ImageRecord(text: answer, model: modelName, promptTokens: 100, completionTokens: 20, wallSeconds: 0.5)
    }
}

/// Images for tests.
package enum TestImages {
    /// A `width`×`height` image of white with a dark bar, encoded as `type`
    /// (PNG by default) with the EXIF `orientation` (1 = upright).
    package static func data(width: Int = 40, height: Int = 20, type: UTType = .png, orientation: Int = 1) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 2, y: 2, width: max(1, width / 2), height: max(1, height / 4)))
        let image = try #require(context.makeImage())
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }
}

extension PipelineFixture {
    /// A slackThread saved from an image (40×20 PNG), started 2026-11-18 13:06 Helsinki, with `note` when given.
    package func imageSession(note: String? = nil) throws -> SessionMeta {
        try SessionImport.captureImage(
            store: store, profile: config.activeProfileID, kind: .slackThread, title: "", data: try TestImages.data(),
            note: note, startedAt: Date(timeIntervalSince1970: 1_795_000_000))
    }
}

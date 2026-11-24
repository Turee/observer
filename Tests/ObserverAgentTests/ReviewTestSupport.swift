import Foundation
import FoundationModels
import ObserverCore
import ObserverOpenAI
import ObserverOpenAITestSupport
import ObserverTestSupport
import Synchronization
import Testing

@testable import ObserverAgent

/// Server-sent events for scripted model answers, JSON-escaped properly.
enum Script {
    static func event(_ delta: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": delta]]])
        return "data: " + String(decoding: data, as: UTF8.self)
    }

    /// An answer of plain text, streamed in two pieces.
    static func text(_ text: String) -> ScriptedTransport.Reply {
        let middle = text.index(text.startIndex, offsetBy: text.count / 2)
        return .init(lines: [
            event(["content": String(text[..<middle])]), event(["content": String(text[middle...])]), "data: [DONE]",
        ])
    }

    /// A structured answer: `object` as JSON text.
    static func json(_ object: Any) -> ScriptedTransport.Reply {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return .init(lines: [event(["content": String(decoding: data, as: UTF8.self)]), "data: [DONE]"])
    }

    /// An answer that calls tools: `(name, arguments)` in order.
    static func calls(_ calls: [(String, [String: Any])]) -> ScriptedTransport.Reply {
        var lines: [String] = []
        for (index, call) in calls.enumerated() {
            let arguments = String(
                decoding: try! JSONSerialization.data(withJSONObject: call.1, options: [.sortedKeys]), as: UTF8.self)
            lines.append(
                event([
                    "tool_calls": [
                        [
                            "index": index, "id": "call_\(UUID().uuidString.prefix(8))", "type": "function",
                            "function": ["name": call.0, "arguments": ""],
                        ]
                    ]
                ]))
            lines.append(event(["tool_calls": [["index": index, "function": ["arguments": arguments]]]]))
        }
        lines.append(#"data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":5}}"#)
        lines.append("data: [DONE]")
        return .init(lines: lines)
    }
}

extension ScriptedTransport {
    /// The chat messages of request `index`.
    func messages(_ index: Int) throws -> [[String: Any]] {
        try #require(try body(index)["messages"] as? [[String: Any]])
    }

    /// The names of the tools offered in request `index`.
    func toolNames(_ index: Int) throws -> Set<String> {
        let tools = try body(index)["tools"] as? [[String: Any]] ?? []
        return Set(tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
    }

    /// The text of every tool output sent back in request `index`.
    func toolOutputs(_ index: Int) throws -> [String] {
        try messages(index).filter { $0["role"] as? String == "tool" }.compactMap { $0["content"] as? String }
    }
}

/// A knowledge base that answers from fixed pages, records queries, and
/// would record any write (it also conforms to BrainIngesting, so a test can
/// show that nothing ever writes through it).
final class RecordingBrain: BrainSearching, BrainIngesting {
    private let state = Mutex<(queries: [String], writes: Int)>(([], 0))
    let pages: [BrainSearchHit]

    init(pages: [BrainSearchHit]) { self.pages = pages }

    var queries: [String] { state.withLock { $0.queries } }
    var writes: Int { state.withLock { $0.writes } }

    func search(_ query: String, limit: Int) async throws -> [BrainSearchHit] {
        state.withLock { $0.queries.append(query) }
        let words = query.lowercased().split(separator: " ")
        return Array(
            pages.filter { page in words.contains { page.title.lowercased().contains($0) } }.prefix(limit))
    }

    func ingest(_ page: BrainPage, progress: @Sendable (String) -> Void) async throws -> IngestReport {
        state.withLock { $0.writes += 1 }
        throw ObserverError.invalidValue("writing is not allowed in this test")
    }
}

/// A temporary data root, removed at the end.
final class TemporaryRoot {
    let url: URL
    var paths: ObserverPaths { ObserverPaths(root: url) }

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "observer-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func keyFile() throws -> String {
        let file = url.appending(path: "key")
        try Data("test-key-123\n".utf8).write(to: file)
        return file.path
    }
}

/// The prompts from the package's resource bundle.
func bundledPrompts() throws -> ReviewPrompts { try ReviewPrompts.load() }

let testSessionID = try! SessionID("20261118-130600-meeting-test0001")

/// A transcript of `[speaker, text]` lines, the first speaker on the microphone.
func makeTranscript(_ lines: [(String, String)], session: SessionID = testSessionID) -> ObserverCore.Transcript {
    ObserverCore.Transcript(
        sessionID: session,
        segments: lines.enumerated().map { index, line in
            TranscriptSegment(
                start: Double(index * 10), end: Double(index * 10 + 8), speaker: line.0,
                track: line.0 == "Ture" ? .mic : .system, text: line.1)
        })
}

/// A knowledge base backend that searches `searcher` (when given) for every
/// profile; anything else throws ``BrainNotConnected``.
struct FakeBrainBackend: BrainBackend {
    func name(for profile: Profile) -> String { "fake" }
    var searcher: (any BrainSearching)?

    init(searcher: (any BrainSearching)? = nil) { self.searcher = searcher }

    func ingestor(for profile: Profile) throws -> any BrainIngesting {
        throw BrainNotConnected(profile: profile.id, message: "the review never writes")
    }

    func searcher(for profile: Profile) throws -> any BrainSearching {
        guard let searcher else { throw BrainNotConnected(profile: profile.id, message: "no search") }
        return searcher
    }

    func check(_ profile: Profile, timeout: TimeInterval) async -> BrainConnectionCheck {
        BrainConnectionCheck(profile: profile.id, server: nil, outcome: .notConfigured, summary: "not configured")
    }
}

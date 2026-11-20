import Foundation
import FoundationModels
import ObserverCore
import Synchronization
import Testing

@testable import ObserverAgent

/// Replies to each request with the next scripted response and records what was sent.
final class ScriptedTransport: ChatStreamTransport {
    struct Reply {
        var status = 200
        var lines: [String]
    }

    private let state: Mutex<(replies: [Reply], requests: [URLRequest])>
    /// How long each reply takes to start.
    let delay: Duration

    init(_ replies: [Reply], delay: Duration = .zero) {
        state = Mutex((replies, []))
        self.delay = delay
    }

    var requests: [URLRequest] { state.withLock { $0.requests } }

    /// The JSON body of request `index`.
    func body(_ index: Int) throws -> [String: Any] {
        let data = try #require(requests[index].httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func open(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, any Error>) {
        let reply = state.withLock { state -> Reply in
            state.requests.append(request)
            return state.replies.isEmpty ? Reply(status: 500, lines: ["no reply scripted"]) : state.replies.removeFirst()
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil))
        return (
            response,
            AsyncThrowingStream { continuation in
                for line in reply.lines { continuation.yield(line) }
                continuation.finish()
            }
        )
    }
}

/// One server-sent event with a content fragment.
func textEvent(_ text: String) -> String {
    #"data: {"choices":[{"delta":{"content":"\#(text)"}}]}"#
}

struct LookupTool: Tool {
    let name = "lookup"
    let description = "Looks up how a term is spelled."
    static let terms = Mutex<[String]>([])

    @Generable struct Arguments {
        var term: String
    }

    func call(arguments: Arguments) async throws -> String {
        Self.terms.withLock { $0.append(arguments.term) }
        return "Kubernetes"
    }
}

@Generable struct Verdict {
    var ready: Bool
    var question: String
}

@Suite(.serialized) struct GatewayLanguageModelTests {
    let directory: URL
    let config: LLMConfig

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "observer-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keyFile = directory.appending(path: "key")
        try Data("test-key-123\n".utf8).write(to: keyFile)
        config = LLMConfig(baseURL: "http://gateway.test/v1", model: "test-model", apiKeyFile: keyFile.path)
    }

    func model(_ transport: ScriptedTransport, thinking: Bool = false) -> GatewayLanguageModel {
        GatewayLanguageModel(config: config, thinking: thinking, transport: transport)
    }

    @Test func runsAToolLoop() async throws {
        LookupTool.terms.withLock { $0 = [] }
        let transport = ScriptedTransport([
            .init(lines: [
                #"data: {"choices":[{"delta":{"role":"assistant","content":""}}]}"#,
                #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"lookup","arguments":""}}]}}]}"#,
                "",
                #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"term\":"}}]}}]}"#,
                #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"kuperneetes\"}"}}]}}]}"#,
                #"data: {"choices":[],"usage":{"prompt_tokens":40,"completion_tokens":9}}"#,
                "data: [DONE]",
            ]),
            .init(lines: [
                ": keep-alive", textEvent("Se on "), textEvent("Kubernetes."),
                #"data: {"choices":[],"usage":{"prompt_tokens":60,"completion_tokens":5}}"#, "data: [DONE]",
            ]),
        ])
        let session = LanguageModelSession(
            model: model(transport), tools: [LookupTool()], instructions: "Korjaa termit.")
        let response = try await session.respond(to: "Mikä on kuperneetes?")

        #expect(response.content == "Se on Kubernetes.")
        #expect(LookupTool.terms.withLock { $0 } == ["kuperneetes"])
        #expect(transport.requests.count == 2)

        let request = transport.requests[0]
        #expect(request.url?.absoluteString == "http://gateway.test/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key-123")
        let first = try transport.body(0)
        #expect(first["model"] as? String == "test-model")
        #expect(first["stream"] as? Bool == true)
        #expect((first["chat_template_kwargs"] as? [String: Bool]) == ["enable_thinking": false])
        #expect(first["temperature"] as? Double == 0.2)
        #expect(first["top_p"] as? Double == 0.8)
        #expect(first["tool_choice"] as? String == "auto")
        let tools = try #require(first["tools"] as? [[String: Any]])
        let function = try #require(tools.first?["function"] as? [String: Any])
        #expect(function["name"] as? String == "lookup")
        let parameters = try #require(function["parameters"] as? [String: Any])
        #expect((parameters["properties"] as? [String: Any])?["term"] != nil)
        let firstMessages = try #require(first["messages"] as? [[String: Any]])
        #expect(firstMessages.map { $0["role"] as? String } == ["system", "user"])
        #expect(firstMessages[1]["content"] as? String == "Mikä on kuperneetes?")

        // The second request carries the call and its result back to the model.
        let second = try #require(try transport.body(1)["messages"] as? [[String: Any]])
        #expect(second.map { $0["role"] as? String } == ["system", "user", "assistant", "tool"])
        let call = try #require((second[2]["tool_calls"] as? [[String: Any]])?.first)
        #expect(call["id"] as? String == "call_1")
        let arguments = try #require((call["function"] as? [String: Any])?["arguments"] as? String)
        let decoded = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: String]
        #expect(decoded == ["term": "kuperneetes"])
        #expect(second[3]["tool_call_id"] as? String == "call_1")
        #expect(second[3]["content"] as? String == "Kubernetes")

        // A turn that only called a tool leaves no empty answer in the transcript.
        let responses = session.transcript.filter { if case .response = $0 { true } else { false } }
        #expect(responses.count == 1)
    }

    @Test func asksForStructuredOutput() async throws {
        let transport = ScriptedTransport([
            .init(lines: [textEvent(#"{\"ready\": false,"#), textEvent(#" \"question\": \"Kuka on Puhuja 2?\"}"#), "data: [DONE]"])
        ])
        let session = LanguageModelSession(model: model(transport))
        let verdict = try await session.respond(to: "Arvioi litterointi.", generating: Verdict.self).content
        #expect(verdict.ready == false)
        #expect(verdict.question == "Kuka on Puhuja 2?")

        let body = try transport.body(0)
        #expect(body["tools"] == nil)
        #expect(body["tool_choice"] == nil)
        let format = try #require(body["response_format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
        let schema = try #require(format["json_schema"] as? [String: Any])
        #expect(schema["strict"] as? Bool == true)
        #expect(schema["schema"] is [String: Any])
    }

    @Test func forwardsThinkingOnlyWhenAsked() async throws {
        let lines = [
            #"data: {"choices":[{"delta":{"reasoning_content":"Mietin."}}]}"#, textEvent("Valmis."), "data: [DONE]",
        ]
        let quiet = ScriptedTransport([.init(lines: lines)])
        let quietSession = LanguageModelSession(model: model(quiet))
        #expect(try await quietSession.respond(to: "Hei").content == "Valmis.")
        #expect(!quietSession.transcript.contains { if case .reasoning = $0 { true } else { false } })

        let thinking = ScriptedTransport([.init(lines: lines)])
        let thinkingSession = LanguageModelSession(model: model(thinking, thinking: true))
        #expect(try await thinkingSession.respond(to: "Hei").content == "Valmis.")
        #expect((try thinking.body(0)["chat_template_kwargs"] as? [String: Bool]) == ["enable_thinking": true])
        #expect(thinkingSession.transcript.contains { if case .reasoning = $0 { true } else { false } })
    }

    @Test func reportsHTTPAndStreamErrors() async throws {
        let refused = ScriptedTransport([.init(status: 401, lines: [#"{"error":"bad key"}"#])])
        await #expect(throws: ModelClientError.http(status: 401, body: #"{"error":"bad key"}"#)) {
            _ = try await LanguageModelSession(model: model(refused)).respond(to: "Hei")
        }
        let failed = ScriptedTransport([
            .init(lines: [textEvent("Al"), #"data: {"error":{"message":"out of memory"}}"#])
        ])
        await #expect(throws: ModelClientError.invalidResponse("the chat model failed: out of memory")) {
            _ = try await LanguageModelSession(model: model(failed)).respond(to: "Hei")
        }
        let garbled = ScriptedTransport([.init(lines: ["data: {not json"])])
        await #expect(throws: ModelClientError.self) {
            _ = try await LanguageModelSession(model: model(garbled)).respond(to: "Hei")
        }
    }

    @Test func aMissingKeyFileNamesOnlyThePath() async throws {
        var config = config
        config.apiKeyFile = directory.appending(path: "missing").path
        let transport = ScriptedTransport([])
        let session = LanguageModelSession(model: GatewayLanguageModel(config: config, transport: transport))
        await #expect(throws: ModelClientError.self) { _ = try await session.respond(to: "Hei") }
        #expect(transport.requests.isEmpty)
    }
}

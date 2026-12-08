import Foundation
import ObserverCore
import ObserverTestSupport
import Testing

@testable import ObserverOpenAI

@Suite struct ChatClientTests {
    @Test func requestUsesTheVerifiedShape() async throws {
        let root = TempRoot()
        let reply = #"{"choices":[{"message":{"content":"{}"},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":3}}"#
        let transport = StubTransport(responses: [(200, Data(reply.utf8))])
        let config = ChatEndpoint(baseURL: "http://gateway.test/v1", model: "test-model", apiKeyFile: try makeKeyFile(in: root))
        let client = ChatClient(config: config, transport: transport)
        let schema = Data(#"{"type":"object","properties":{}}"#.utf8)
        let response = try await client.complete(ChatRequest(messages: [.system("s"), .user("u")], schema: schema))
        #expect(response == ChatResponse(content: "{}", finishReason: "stop", promptTokens: 12, completionTokens: 3, wallSeconds: response.wallSeconds))
        let sent = try #require(transport.recorded.first)
        #expect(sent.request.url?.absoluteString == "http://gateway.test/v1/chat/completions")
        #expect(sent.request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key-123")
        let body = try #require(try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(body["model"] as? String == "test-model")
        #expect(body["temperature"] as? Double == 0.2)
        #expect(body["top_p"] as? Double == 0.8)
        #expect(body["max_tokens"] as? Int == 8192)
        #expect((body["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool == false)
        let format = try #require(body["response_format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
        let jsonSchema = try #require(format["json_schema"] as? [String: Any])
        #expect(jsonSchema["strict"] as? Bool == true)
        #expect((jsonSchema["schema"] as? [String: Any])?["type"] as? String == "object")
        #expect((body["messages"] as? [[String: String]])?.map { $0["role"] ?? "" } == ["system", "user"])
    }

    @Test func missingKeyFileFailsWithoutLeakingAnything() async throws {
        let client = ChatClient(
            config: ChatEndpoint(model: "m", apiKeyFile: "/nonexistent/key"), transport: StubTransport(responses: []))
        await #expect(throws: ModelClientError.keyFile("key file /nonexistent/key is not readable")) {
            try await client.complete(ChatRequest(messages: [], schema: Data("{}".utf8)))
        }
    }
}

import Foundation
import FoundationModels
import ObserverCore
import ObserverOpenAITestSupport
import ObserverTestSupport
import Testing

@testable import ObserverOpenAI

/// A transport that is always offline.
private struct OfflineTransport: HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.notConnectedToInternet)
    }
}

@Suite struct OpenAIProvidersTests {
    let completion = Data(#"{"choices":[{"message":{"content":"{}"},"finish_reason":"stop"}]}"#.utf8)

    func connection(_ settings: [String: String]) -> ProviderConnection {
        ProviderConnection(kind: "openai-compatible", settings: settings)
    }

    /// A local server needs no key: without a key file no request carries an Authorization header.
    @Test func theChatProviderNeedsNoKeyFile() async throws {
        let root = TempRoot()
        let transport = StubTransport(responses: [(200, completion), (200, completion), (200, Data())])
        let provider = OpenAIChatProvider(transport: transport)
        let connection = connection(["baseURL": "http://gateway.test/v1", "model": "local-model"])
        _ = try await provider.chat(connection).complete(ChatRequest(messages: [.user("u")], schema: Data("{}".utf8)))
        let image = root.url.appending(path: "source.png")
        try TestImages.data().write(to: image)
        _ = try await provider.imageReader(connection).read(
            ImageReadingRequest(image: image, recognizedText: "moi", note: nil, prompts: try PromptLibrary.load()))
        #expect(await provider.check(connection, timeout: 1).notices == ["no key file: requests carry no key"])
        #expect(transport.recorded.count == 3)
        for sent in transport.recorded {
            #expect(sent.request.value(forHTTPHeaderField: "Authorization") == nil)
        }
        #expect(transport.recorded.map { $0.request.url?.absoluteString ?? "" } == [
            "http://gateway.test/v1/chat/completions", "http://gateway.test/v1/chat/completions", "http://gateway.test/v1/models",
        ])

        let stream = ScriptedTransport([.init(lines: [#"data: {"choices":[{"delta":{"content":"Hei"}}]}"#, "data: [DONE]"])])
        let model = GatewayLanguageModel(config: try ChatEndpoint(connection), transport: stream)
        _ = try await LanguageModelSession(model: model).respond(to: "Hei")
        #expect(stream.requests.first?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    /// A configuration from before providers were named sends what it sent before, key included.
    @Test func anOldConfigurationSendsTheSameRequest() async throws {
        let root = TempRoot()
        let keyFile = try makeKeyFile(in: root)
        let json = #"{"llm": {"baseURL": "http://gateway.test/v1", "model": "test-model", "apiKeyFile": "\#(keyFile)"}}"#
        let config = try JSONDecoder().decode(ObserverConfig.self, from: Data(json.utf8))
        #expect(try ChatEndpoint(config.llm) == ChatEndpoint(baseURL: "http://gateway.test/v1", model: "test-model", apiKeyFile: keyFile))
        let transport = StubTransport(responses: [(200, completion)])
        let request = ChatRequest(messages: [.system("s"), .user("u")], schema: Data(#"{"type":"object"}"#.utf8))
        _ = try await OpenAIChatProvider(transport: transport).chat(config.llm).complete(request)
        let sent = try #require(transport.recorded.first)
        #expect(sent.request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key-123")
        #expect(sent.body == (try ChatClient.requestBody(request, model: "test-model")))

        // A key file that is not readable fails as before.
        let missing = connection(["model": "m", "apiKeyFile": "/nonexistent/key"])
        await #expect(throws: ModelClientError.keyFile("key file /nonexistent/key is not readable")) {
            _ = try await OpenAIChatProvider(transport: StubTransport(responses: [])).chat(missing).complete(request)
        }
    }

    @Test func theCheckAsksForTheModelsWithoutShowingTheKey() async throws {
        let root = TempRoot()
        let transport = StubTransport(responses: [(200, Data()), (401, Data())])
        let provider = OpenAIChatProvider(transport: transport)
        let keyFile = root.url.appending(path: "chat.key")
        try Data("sk-secret-value\n".utf8).write(to: keyFile)
        let keyed = connection(["baseURL": "http://gateway.test/v1", "model": "m", "apiKeyFile": keyFile.path])
        let check = await provider.check(keyed, timeout: 1)
        #expect(check.ok)
        #expect(check.summary.hasPrefix("http://gateway.test/v1 answered HTTP 200 in "))
        #expect(!check.summary.contains("sk-secret") && !check.notices.joined().contains("sk-secret"))
        #expect(check.notices == ["key file \(keyFile.path) is readable"])
        let sent = try #require(transport.recorded.first)
        #expect(sent.request.url?.absoluteString == "http://gateway.test/v1/models")
        #expect(sent.request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-secret-value")
        #expect(await !provider.check(keyed, timeout: 1).ok)  // HTTP 401

        let missing = await provider.check(connection(["model": "m", "apiKeyFile": "/nonexistent/key"]), timeout: 1)
        #expect(!missing.ok && missing.summary.contains("not readable"))
        let offline = await OpenAISpeechProvider(transport: OfflineTransport()).check(connection(["model": "m"]), timeout: 1)
        #expect(!offline.ok)
        #expect(offline.summary.hasPrefix("http://127.0.0.1:8178/v1 is not reachable"))
        #expect(offline.summary.contains("Local Network"))
    }

    /// The settings are optional to save, the base URL and the language take
    /// defaults, the model has none, and a base URL must be http(s).
    @Test func theSettingsDescribeTheEndpoint() async throws {
        let chat = ProviderRegistry(role: .chat, [OpenAIChatProvider()])
        let speech = ProviderRegistry(role: .speech, [OpenAISpeechProvider()])
        let fresh = ProviderConnection()
        #expect(chat.settableKeys(for: fresh) == ["llm.provider", "llm.baseURL", "llm.model", "llm.apiKeyFile"])
        #expect(speech.settableKeys(for: fresh) == ["stt.provider", "stt.baseURL", "stt.model", "stt.language", "stt.apiKeyFile"])
        #expect(chat.issues(fresh).isEmpty && speech.issues(fresh).isEmpty)
        #expect(chat.modelName(for: fresh) == "(no model set)")
        #expect(throws: ProviderUnavailable(message: OpenAISettings.modelNotSet(.chat))) { try ChatEndpoint(fresh) }
        #expect(throws: ProviderUnavailable(message: OpenAISettings.modelNotSet(.speech))) { try SpeechEndpoint(fresh) }
        #expect(throws: ProviderUnavailable.self) { try OpenAIChatProvider().chat(fresh) }
        #expect(throws: ProviderUnavailable.self) { try OpenAISpeechProvider().transcriber(fresh) }
        let unchecked = await OpenAIChatProvider(transport: StubTransport(responses: [])).check(fresh, timeout: 1)
        #expect(unchecked == ProviderCheck(ok: false, summary: OpenAISettings.modelNotSet(.chat)))
        #expect(OpenAISettings.modelNotSet(.chat).hasPrefix("llm.model is not set: run observer config set llm.model MODEL"))
        var connection = fresh
        try speech.set(key: "model", value: "m", on: &connection)
        #expect(try SpeechEndpoint(connection) == SpeechEndpoint(model: "m"))
        #expect(try ChatEndpoint(connection).apiKeyFile == nil)
        #expect(throws: ObserverError.invalidValue("stt.baseURL: not an http(s) URL: not a url")) {
            try speech.set(key: "baseURL", value: "not a url", on: &connection)
        }
        try speech.set(key: "language", value: "sv", on: &connection)
        try speech.set(key: "apiKeyFile", value: "~/keys/stt", on: &connection)
        #expect(try SpeechEndpoint(connection) == SpeechEndpoint(model: "m", language: "sv", apiKeyFile: "~/keys/stt"))
        connection["baseURL"] = "ftp://speech.example"
        #expect(speech.issues(connection) == ["stt.baseURL: not an http(s) URL: ftp://speech.example"])
    }

    @Test func theSpeechProviderTranscribesOnTheEndpoint() async throws {
        let root = TempRoot()
        let audio = root.url.appending(path: "a.wav")
        try TestAudio.writeWAV(audio, seconds: 0.1)
        let transport = StubTransport(responses: [(200, Data(#"{"text":"moi"}"#.utf8))])
        let transcriber = try OpenAISpeechProvider(transport: transport)
            .transcriber(connection(["baseURL": "http://speech.test/v1", "model": "m", "language": "sv"]))
        #expect(try await transcriber.transcribe(file: audio, durationSeconds: 0.1).map(\.text) == ["moi"])
        let sent = try #require(transport.recorded.first)
        #expect(sent.request.url?.absoluteString == "http://speech.test/v1/audio/transcriptions")
        #expect(String(decoding: sent.body, as: UTF8.self).contains("name=\"language\"\r\n\r\nsv\r\n"))
    }
}

import Foundation
import ObserverCore
import ObserverTestSupport
import Testing

@testable import ObserverOpenAI

@Suite struct ChatImageReaderTests {
    private func request(image: URL) throws -> ImageReadingRequest {
        ImageReadingRequest(image: image, recognizedText: "Matti 10:42\nmoi", note: "Mökki", prompts: try PromptLibrary.load())
    }

    @Test func requestCarriesThePromptAndTheImageAsADataURL() async throws {
        let root = TempRoot()
        let image = root.url.appending(path: "source.png")
        let png = try TestImages.data()
        try png.write(to: image)
        let reply = #"{"choices":[{"message":{"content":"[10:42] Matti: moi"},"finish_reason":"stop"}],"usage":{"prompt_tokens":812,"completion_tokens":9}}"#
        let transport = StubTransport(responses: [(200, Data(reply.utf8))])
        let config = ChatEndpoint(baseURL: "http://gateway.test/v1", model: "vision-test", apiKeyFile: try makeKeyFile(in: root))
        let reader = ChatImageReader(config: config, transport: transport)
        let request = try request(image: image)
        let record = try await reader.read(request)
        #expect(record.text == "[10:42] Matti: moi")
        #expect(record.model == "vision-test")
        #expect(record.promptTokens == 812 && record.completionTokens == 9)
        #expect(reader.modelName == "vision-test")

        let sent = try #require(transport.recorded.first)
        #expect(transport.recorded.count == 1)
        #expect(sent.request.url?.absoluteString == "http://gateway.test/v1/chat/completions")
        #expect(sent.request.httpMethod == "POST")
        #expect(sent.request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key-123")
        let body = try #require(try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(body["model"] as? String == "vision-test")
        #expect(body["temperature"] as? Double == 0.2)
        #expect(body["top_p"] as? Double == 0.8)
        #expect(body["stream"] as? Bool == false)
        #expect((body["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool == false)
        #expect(body["response_format"] == nil)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        #expect(messages[0]["role"] as? String == "system")
        #expect(messages[0]["content"] as? String == request.instructions)
        #expect(messages[1]["role"] as? String == "user")
        let parts = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(parts.map { $0["type"] as? String } == ["text", "image_url"])
        #expect(parts[0]["text"] as? String == request.prompt)
        let url = try #require((parts[1]["image_url"] as? [String: Any])?["url"] as? String)
        #expect(url == "data:image/png;base64," + png.base64EncodedString())
        // The file's path never leaves the machine.
        #expect(!String(decoding: sent.body, as: UTF8.self).contains(root.url.path))
    }

    @Test func aLargeImageIsScaledDownAsJPEG() throws {
        let root = TempRoot()
        let image = root.url.appending(path: "big.png")
        try TestImages.data(width: 400, height: 200).write(to: image)
        let encoded = try ChatImageReader.encodedImage(at: image, maxPixels: 20_000, minShortSide: 50)
        #expect(encoded.mediaType == "image/jpeg")
        #expect(encoded.width == 200 && encoded.height == 100)
        #expect(encoded.dataURL.hasPrefix("data:image/jpeg;base64,"))

        let small = try ChatImageReader.encodedImage(at: image, maxPixels: 400 * 200)
        #expect(small.mediaType == "image/png" && small.width == 400)

        let tiff = root.url.appending(path: "x.tiff")
        try TestImages.data(width: 30, height: 10, type: .tiff).write(to: tiff)
        let converted = try ChatImageReader.encodedImage(at: tiff, maxPixels: 1_000_000)
        #expect(converted.mediaType == "image/png" && converted.width == 30)
    }

    @Test func aTallImageKeepsItsWidthLegible() throws {
        let root = TempRoot()
        let image = root.url.appending(path: "tall.png")
        try TestImages.data(width: 100, height: 2_000).write(to: image)
        // The area budget alone would send it 31 pixels wide.
        let encoded = try ChatImageReader.encodedImage(at: image, maxPixels: 20_000, minShortSide: 50)
        #expect(encoded.mediaType == "image/jpeg")
        #expect(encoded.width == 50 && encoded.height == 1_000)
        // A short side already below the minimum is never enlarged.
        let narrow = try ChatImageReader.encodedImage(at: image, maxPixels: 20_000, minShortSide: 400)
        #expect(narrow.width == 100 && narrow.height == 2_000)
    }

    @Test func aModelWithoutImageSupportFailsWithTheServersReason() async throws {
        let root = TempRoot()
        let image = root.url.appending(path: "source.png")
        try TestImages.data().write(to: image)
        let transport = StubTransport(responses: [(400, Data(#"{"error":"image input is not supported"}"#.utf8))])
        let reader = ChatImageReader(
            config: ChatEndpoint(baseURL: "http://gateway.test/v1", model: "text-only", apiKeyFile: try makeKeyFile(in: root)),
            transport: transport)
        await #expect(throws: ModelClientError.http(status: 400, body: #"{"error":"image input is not supported"}"#)) {
            try await reader.read(try request(image: image))
        }

        let cut = #"{"choices":[{"message":{"content":"[10:42] Ma"},"finish_reason":"length"}]}"#
        let truncating = ChatImageReader(
            config: ChatEndpoint(baseURL: "http://gateway.test/v1", model: "m", apiKeyFile: try makeKeyFile(in: root)),
            transport: StubTransport(responses: [(200, Data(cut.utf8))]), maxTokens: 10)
        await #expect(throws: ModelClientError.invalidResponse("the record was cut off at 10 tokens")) {
            try await truncating.read(try request(image: image))
        }
    }

    @Test func missingKeyFileSendsNothing() async throws {
        let root = TempRoot()
        let image = root.url.appending(path: "source.png")
        try TestImages.data().write(to: image)
        let transport = StubTransport(responses: [])
        let reader = ChatImageReader(config: ChatEndpoint(model: "m", apiKeyFile: "/nonexistent/key"), transport: transport)
        await #expect(throws: ModelClientError.keyFile("key file /nonexistent/key is not readable")) {
            try await reader.read(try request(image: image))
        }
        #expect(transport.recorded.isEmpty)
    }
}

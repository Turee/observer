import Foundation
import ObserverCore
import ObserverTestSupport
import Testing

@testable import ObserverOpenAI

@Suite struct STTClientTests {
    @Test func parsesVerboseJSONSegments() throws {
        let body = Data(
            #"{"text":"a b","segments":[{"id":0,"start":2.87,"end":12.3,"text":" Hei, tämä on testi. "},{"id":1,"start":13,"end":14,"text":"  "}]}"#
                .utf8)
        let segments = try STTClient.parseResponse(body, durationSeconds: 20)
        #expect(segments == [STTSegment(start: 2.87, end: 12.3, text: "Hei, tämä on testi.")])
    }

    @Test func textOnlyResponseSpansTheAudio() throws {
        #expect(try STTClient.parseResponse(Data(#"{"text":"Moi kaikki"}"#.utf8), durationSeconds: 7.5) == [
            STTSegment(start: 0, end: 7.5, text: "Moi kaikki")
        ])
        #expect(try STTClient.parseResponse(Data("Moi kaikki\n".utf8), durationSeconds: 3) == [
            STTSegment(start: 0, end: 3, text: "Moi kaikki")
        ])
        #expect(try STTClient.parseResponse(Data(#"{"text":"","segments":[]}"#.utf8), durationSeconds: 3).isEmpty)
        #expect(try STTClient.parseResponse(Data(#"{"text":"  "}"#.utf8), durationSeconds: 3).isEmpty)
        #expect(throws: ModelClientError.self) { try STTClient.parseResponse(Data("{broken".utf8), durationSeconds: 3) }
    }

    @Test func timeoutScalesWithAudioLength() {
        #expect(STTClient.timeout(forDuration: 0) == 300)
        #expect(STTClient.timeout(forDuration: 3600) == 840)  // 9 min/h plus 5 min of queueing
        #expect(STTClient.timeout(forDuration: 3 * 3600) > STTClient.timeout(forDuration: 3600))
    }

    @Test func sendsMultipartRequestWithOptionalKey() async throws {
        let root = TempRoot()
        let audio = root.url.appending(path: "a.wav")
        try TestAudio.writeWAV(audio, seconds: 0.5)
        let transport = StubTransport(responses: [(200, Data(#"{"text":"x","segments":[{"start":0,"end":0.4,"text":"x"}]}"#.utf8))])
        let config = SpeechEndpoint(baseURL: "http://127.0.0.1:9/v1", model: "m", language: "fi", apiKeyFile: try makeKeyFile(in: root))
        let client = STTClient(config: config, transport: transport, temporaryDirectory: root.url)
        let segments = try await client.transcribe(file: audio, durationSeconds: 0.5)
        #expect(segments.count == 1)
        let sent = try #require(transport.recorded.first)
        #expect(sent.request.url?.absoluteString == "http://127.0.0.1:9/v1/audio/transcriptions")
        #expect(sent.request.httpMethod == "POST")
        #expect(sent.request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key-123")
        #expect(sent.request.timeoutInterval == STTClient.timeout(forDuration: 0.5))
        let text = String(decoding: sent.body, as: UTF8.self)
        for field in ["name=\"model\"\r\n\r\nm\r\n", "name=\"language\"\r\n\r\nfi\r\n", "name=\"temperature\"\r\n\r\n0\r\n",
            "name=\"response_format\"\r\n\r\nverbose_json\r\n", "filename=\"a.wav\""]
        {
            #expect(text.contains(field))
        }
        #expect(sent.body.count > 16_000)  // the audio itself is in the body
        // The temporary multipart file is removed.
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path).filter { $0.hasSuffix(".multipart") }.isEmpty)

        let noKey = StubTransport(responses: [(200, Data(#"{"text":""}"#.utf8))])
        _ = try await STTClient(config: SpeechEndpoint(baseURL: "http://127.0.0.1:9/v1", model: "m"), transport: noKey, temporaryDirectory: root.url)
            .transcribe(file: audio, durationSeconds: 0.5)
        #expect(noKey.recorded.first?.request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func httpErrorsAreReported() async throws {
        let root = TempRoot()
        let audio = root.url.appending(path: "a.wav")
        try TestAudio.writeWAV(audio, seconds: 0.1)
        let client = STTClient(
            config: SpeechEndpoint(model: "m"), transport: StubTransport(responses: [(503, Data("busy".utf8))]), temporaryDirectory: root.url)
        await #expect(throws: ModelClientError.http(status: 503, body: "busy")) {
            try await client.transcribe(file: audio, durationSeconds: 0.1)
        }
    }
}

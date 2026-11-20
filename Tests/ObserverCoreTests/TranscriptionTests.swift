import Foundation
import Testing

@testable import ObserverCore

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
        let config = STTConfig(baseURL: "http://127.0.0.1:9/v1", model: "m", language: "fi", apiKeyFile: try makeKeyFile(in: root))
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
        _ = try await STTClient(config: STTConfig(baseURL: "http://127.0.0.1:9/v1"), transport: noKey, temporaryDirectory: root.url)
            .transcribe(file: audio, durationSeconds: 0.5)
        #expect(noKey.recorded.first?.request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func httpErrorsAreReported() async throws {
        let root = TempRoot()
        let audio = root.url.appending(path: "a.wav")
        try TestAudio.writeWAV(audio, seconds: 0.1)
        let client = STTClient(
            config: STTConfig(), transport: StubTransport(responses: [(503, Data("busy".utf8))]), temporaryDirectory: root.url)
        await #expect(throws: ModelClientError.http(status: 503, body: "busy")) {
            try await client.transcribe(file: audio, durationSeconds: 0.1)
        }
    }
}

@Suite struct EchoSuppressionTests {
    func seg(_ start: Double, _ end: Double, _ track: TrackRole, _ text: String) -> TranscriptSegment {
        TranscriptSegment(start: start, end: end, speaker: track == .mic ? "Ture" : "Muut", track: track, text: text)
    }

    /// The probe-fi fixture: speakers on, the microphone is pure echo (real recogniser output of both tracks).
    @Test func probeFixtureEchoIsRemoved() {
        let system = [seg(2.68, 12.14, .system, "Hei, tämä on Observerin äänitesti. Palaverissa sovittiin, että uusi versio julkaistaan ensi viikon tiistaina, ja Matti hoitaa testauksen.")]
        let mic = [seg(2.87, 12.3, .mic, "Hei, tämä on Observerin äänitesti. Palaverissa sovittiin, että uusi versio julkaistaan ensi viikon tiistaina ja Matti hoitaa testauksen.")]
        let (kept, dropped) = EchoSuppressor().apply(mic: mic, system: system)
        #expect(kept.isEmpty)
        #expect(dropped.count == 1)
        #expect(dropped.first?.reason == .echo)
        #expect((dropped.first?.matchFraction ?? 0) > 0.95)
    }

    @Test func toleratesRecognitionDifferencesInEcho() {
        let system = [seg(0, 8, .system, "Pankin testiympäristö on ollut alhaalla koko viikon, joten julkaisu siirtyy.")]
        let mic = [seg(0.3, 8.2, .mic, "pankin testiympäristö on ollu alhaalla koko viikon joten julkasu siirtyy")]
        #expect(EchoSuppressor().apply(mic: mic, system: system).kept.isEmpty)
    }

    @Test func keepsDifferentSpeechThatOverlaps() {
        let system = [seg(0, 8, .system, "Pankin testiympäristö on ollut alhaalla koko viikon.")]
        let mic = [seg(1, 6, .mic, "Minä voin soittaa pankkiin huomenna ja kysyä aikataulua.")]
        let (kept, dropped) = EchoSuppressor().apply(mic: mic, system: system)
        #expect(kept == mic)
        #expect(dropped.isEmpty)
    }

    @Test func keepsSpeechOutsideTheWindow() {
        let system = [seg(0, 5, .system, "Hyvää huomenta kaikille.")]
        let mic = [seg(20, 22, .mic, "Hyvää huomenta kaikille.")]
        #expect(EchoSuppressor().apply(mic: mic, system: system).kept == mic)
    }

    @Test func trimsEchoFromAMixedSegment() {
        let system = [seg(0, 6, .system, "Julkaisu siirtyy ensi viikon tiistaille koska testaus on kesken.")]
        let mic = [seg(0.2, 12, .mic, "Julkaisu siirtyy ensi viikon tiistaille koska testaus on kesken. Hyvä, minä kerron asiakkaalle iltapäivällä uudesta aikataulusta.")]
        let (kept, dropped) = EchoSuppressor().apply(mic: mic, system: system)
        #expect(kept.count == 1)
        #expect(kept.first?.text == "Hyvä, minä kerron asiakkaalle iltapäivällä uudesta aikataulusta.")
        #expect(dropped.first?.reason == .partialEcho)
        #expect(dropped.first?.keptText == kept.first?.text)
    }

    /// Echo in the middle of a long user segment (the recogniser merged across short pauses):
    /// less than half the words are echo, but the echoed sentence is still cut out.
    @Test func cutsEchoRunsOutOfLongUserSegments() {
        let system = [seg(10, 16, .system, "Huomenta, asiakasportaalin kirjautuminen on nyt valmis, mutta maksusivun testit kaatuvat vielä satunnaisesti.")]
        let mic = [seg(0, 22, .mic, "Huomenta Satu, aloitetaan viikkopalaveri, käydään ensin läpi asiakasportaalin tilanne ja sitten ensi viikon julkaisu. Huomenta, asiakasportaalin kirjautuminen on nyt valmis, mutta maksusivun testit kaatuvat vielä satunnaisesti. Mistä ne kaatumiset johtuvat, onko kyse testiympäristöstä vai itse koodista?")]
        let (kept, dropped) = EchoSuppressor().apply(mic: mic, system: system)
        #expect(kept.first?.text == "Huomenta Satu, aloitetaan viikkopalaveri, käydään ensin läpi asiakasportaalin tilanne ja sitten ensi viikon julkaisu. … Mistä ne kaatumiset johtuvat, onko kyse testiympäristöstä vai itse koodista?")
        #expect(dropped.first?.reason == .partialEcho)
        #expect((dropped.first?.matchFraction ?? 1) < 0.5)
    }

    @Test func shortSegmentsNeedAContiguousMatchWithTheSameSpan() {
        let short = [seg(3, 5, .system, "joo eli se deploy meni pieleen")]
        // "joo kiitos" is not a contiguous part of the system text.
        #expect(EchoSuppressor().apply(mic: [seg(3, 4.5, .mic, "joo kiitos")], system: short).kept.count == 1)
        // "deploy meni pieleen" is, and the segments cover the same moment.
        #expect(EchoSuppressor().apply(mic: [seg(3.1, 5, .mic, "deploy meni pieleen")], system: short).kept.isEmpty)
        // Inside a much longer system segment the same words are not enough evidence.
        let long = [seg(0, 10, .system, "joo eli se torstain deploy meni pieleen ja se kesti joo tosi kauan")]
        #expect(EchoSuppressor().apply(mic: [seg(3, 5, .mic, "deploy meni pieleen")], system: long).kept.count == 1)
    }

    // Regression cases from the code review: the user's own replies, with no
    // echo at all, used to be dropped because common Finnish words aligned
    // against a long system segment.
    static let longSystemTurn =
        "Joo eli tota mä ajattelin että me voitais siirtää se julkaisu ens viikolle koska testaus on vielä kesken "
        + "ja se on kyllä aika iso riski jos me julkaistaan nyt ja sitten joudutaan korjaamaan kaikki uudestaan"

    @Test(arguments: [
        "kyllä se on niin", "joo se on ihan totta", "mä oon samaa mieltä se on iso riski",
        "ja me ollaan sovittu tästä jo", "eli siirretään se ens viikolle", "Joo.", "kyllä", "se on",
    ])
    func keepsRepliesDuringALongSystemTurn(reply: String) {
        let system = [seg(0, 25, .system, Self.longSystemTurn)]
        let mic = [seg(20, 24, .mic, reply)]
        #expect(EchoSuppressor().apply(mic: mic, system: system).kept == mic)
    }

    @Test(arguments: ["Joo.", "kyllä", "se on", "joo kyllä", "Okei."])
    func keepsRepliesRightAfterTheSystemTurn(reply: String) {
        let system = [seg(0, 20, .system, Self.longSystemTurn)]
        let mic = [seg(21, 22, .mic, reply)]
        #expect(EchoSuppressor().apply(mic: mic, system: system).kept == mic)
    }

    @Test func dropsTheEchoOfAShortSystemReply() {
        let system = [seg(0, 12, .system, Self.longSystemTurn), seg(14.0, 14.6, .system, "Joo, kiitos.")]
        let mic = [seg(14.05, 14.7, .mic, "joo kiitos")]
        #expect(EchoSuppressor().apply(mic: mic, system: system).kept.isEmpty)
    }

    @Test func cutsTheEchoOfAWholeShortUtteranceFromALongerSegment() {
        let system = [seg(111, 112.5, .system, "Selvä, hoidann sen!")]
        let mic = [seg(111.1, 125, .mic, "Selvä, hoidan sen. Flo, sinä valmistelet asiakastiedotteen ja lähetät luonnoksen tiistaihin mennessä.")]
        let (kept, dropped) = EchoSuppressor().apply(mic: mic, system: system)
        #expect(kept.first?.text == "Flo, sinä valmistelet asiakastiedotteen ja lähetät luonnoksen tiistaihin mennessä.")
        #expect(dropped.first?.reason == .partialEcho)
        // Two words are not enough evidence: "joo sovittu" here is the user's own.
        let twoWords = [seg(20, 21, .system, "Joo, sovittu.")]
        let reply = [seg(20.2, 23, .mic, "joo sovittu niin tehdään")]
        #expect(EchoSuppressor().apply(mic: reply, system: twoWords).kept == reply)
    }

    @Test func wordSimilarity() {
        #expect(EchoSuppressor.similar("julkaistaan", "julkastaan"))
        #expect(EchoSuppressor.similar("on", "on"))
        #expect(!EchoSuppressor.similar("on", "en"))
        #expect(!EchoSuppressor.similar("talo", "kala"))
        #expect(EchoSuppressor.words("Hei, tämä — on TESTI!") == ["hei", "tämä", "on", "testi"])
    }
}

@Suite struct TranscriptTests {
    let id = SessionID(rawValue: "20261118-090000-meeting-abcdef") ?? SessionID.make(startedAt: Date(), kind: .meeting)

    @Test func markdownUsesTheAnchorFormat() {
        let transcript = Transcript(
            sessionID: id,
            segments: [
                TranscriptSegment(start: 5.9, end: 8, speaker: "Ture", track: .mic, text: "Hyvää huomenta,\naloitetaan."),
                TranscriptSegment(start: 3725, end: 3730, speaker: "Aino [PM]: *x*", track: .system, text: "Selvä."),
            ])
        #expect(transcript.markdown() == "**Ture** (00:00:05): Hyvää huomenta, aloitetaan.\n**Aino PM x** (01:02:05): Selvä.\n")
        #expect(transcript.promptText(userDisplayName: "Ture") == "[00:00:05] Minä: Hyvää huomenta, aloitetaan.\n[01:02:05] Aino [PM]: *x*: Selvä.")
        #expect(Transcript.anchorName("  ") == "Puhuja")
        #expect(Transcript(sessionID: id, segments: []).markdown() == "")
    }

    @Test func writesAndLoadsBothFiles() throws {
        let root = TempRoot()
        let transcript = Transcript(
            sessionID: id, segments: [TranscriptSegment(start: 1, end: 2, speaker: "Muut", track: .system, text: "Moi")])
        try transcript.write(to: root.url)
        #expect(try Transcript.load(from: root.url) == transcript)
        let markdown = try String(contentsOf: root.url.appending(path: "transcript.md"), encoding: .utf8)
        #expect(markdown == "**Muut** (00:00:01): Moi\n")
    }
}

@Suite struct AudioFilesTests {
    @Test func convertsStereo48kToMono16k() throws {
        let root = TempRoot()
        let input = root.url.appending(path: "in.wav")
        try TestAudio.writeStereo48k(input, seconds: 2)
        let output = root.url.appending(path: "out.wav")
        let info = try AudioFiles.convertToWAV(input: input, output: output)
        #expect(info.sampleRate == 16_000)
        #expect(abs(info.durationSeconds - 2) < 0.01)
        let read = try AudioFiles.info(of: output)
        #expect(read.channels == 1)
        #expect(read.sampleRate == 16_000)
        #expect(read.frames == info.frames)
    }

    @Test func slicesATimeRange() throws {
        let root = TempRoot()
        let input = root.url.appending(path: "in.wav")
        try TestAudio.writeWAV(input, seconds: 10)
        let info = try AudioFiles.slice(input: input, from: 2.5, to: 4, output: root.url.appending(path: "s.wav"))
        #expect(abs(info.durationSeconds - 1.5) < 0.01)
        let clamped = try AudioFiles.slice(input: input, from: 9, to: 30, output: root.url.appending(path: "t.wav"))
        #expect(abs(clamped.durationSeconds - 1) < 0.01)
        let empty = try AudioFiles.slice(input: input, from: 12, to: 13, output: root.url.appending(path: "u.wav"))
        #expect(empty.frames == 0)
    }
}

@Suite struct TranscriptAssemblerTests {
    @Test func wholeTracksAreShiftedLabelledAndInterleaved() async throws {
        let stt = FakeSTT { file, _ in
            file.lastPathComponent == "mic.wav"
                ? [STTSegment(start: 1, end: 3, text: "Minä aloitan tämän palaverin nyt."), STTSegment(start: 6, end: 7, text: "Kiitos kaikille.")]
                : [STTSegment(start: 2.5, end: 5, text: "Hyvä, kerron ensin viime viikon tilanteen.")]
        }
        let fixture = PipelineFixture(stt: stt)
        let meta = try fixture.meeting()
        let assembler = TranscriptAssembler(stt: stt, userDisplayName: "Ture")
        let transcript = try await assembler.transcribe(meta: meta, directory: fixture.store.directory(for: meta))
        #expect(transcript.segments.map(\.speaker) == ["Ture", "Muut", "Ture"])
        #expect(transcript.segments.map(\.start) == [1.25, 3.0, 6.25])  // mic +0.25 s, system +0.5 s
        #expect(transcript.segments.map(\.track) == [.mic, .system, .mic])
        #expect(transcript.tracks.map(\.mode) == [.whole, .whole])
        #expect(stt.calls.count == 2)
    }

    @Test func slicePathTranscribesEachRangeWithItsSpeaker() async throws {
        let stt = FakeSTT { _, duration in [STTSegment(start: 0.1, end: duration, text: "puhetta \(Int(duration * 10))")] }
        let fixture = PipelineFixture(stt: stt)
        let meta = try fixture.meeting()
        let directory = fixture.store.directory(for: meta)
        // Hand-made ranges in system-track file time; two Aino ranges 0.3 s apart merge.
        let ranges = SpeakerRanges(tracks: [
            .system: [
                SpeakerRange(start: 0, end: 2, speaker: "Aino"), SpeakerRange(start: 2.3, end: 3, speaker: "Aino"),
                SpeakerRange(start: 4, end: 6.5, speaker: "Mikko"), SpeakerRange(start: 7.2, end: 7.3, speaker: "Mikko"),
            ]
        ])
        try ranges.write(to: directory)  // picked up from speaker-ranges.json
        let assembler = TranscriptAssembler(stt: stt, userDisplayName: "Ture", echo: EchoSuppressor())
        let transcript = try await assembler.transcribe(meta: meta, directory: directory)
        let system = transcript.segments.filter { $0.track == .system }
        #expect(system.map(\.speaker) == ["Aino", "Mikko"])
        #expect(system.map(\.start) == [0.6, 4.6])  // range start + segment start + 0.5 s offset
        #expect(system.map(\.text) == ["puhetta 30", "puhetta 25"])  // slice durations 3.0 s and 2.5 s
        #expect(abs((system.first?.end ?? 0) - 3.5) < 1e-9)
        #expect(transcript.tracks.first { $0.role == .system }?.mode == .slices)
        #expect(transcript.tracks.first { $0.role == .system }?.requests == 2)
        #expect(stt.calls.filter { $0.file != "mic.wav" }.map { ($0.duration * 10).rounded() } == [30, 25])
        // Slice files are cleaned up.
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: ".slices-system").path))
    }

    @Test func rangeNormalisation() {
        let ranges = SpeakerRanges.normalised(
            [
                SpeakerRange(start: 5, end: 6, speaker: "B"), SpeakerRange(start: -1, end: 1, speaker: " A "),
                SpeakerRange(start: 1.2, end: 1.3, speaker: "A"), SpeakerRange(start: 8, end: 8.1, speaker: "C"),
                SpeakerRange(start: 9, end: 20, speaker: "C"), SpeakerRange(start: 2, end: 3, speaker: ""),
            ], duration: 10)
        #expect(ranges == [
            SpeakerRange(start: 0, end: 1.3, speaker: "A"), SpeakerRange(start: 5, end: 6, speaker: "B"),
            SpeakerRange(start: 9, end: 10, speaker: "C"),
        ])
    }

    @Test func speakerRangesFileRoundTrip() throws {
        let root = TempRoot()
        #expect(try SpeakerRanges.load(from: root.url) == nil)
        let ranges = SpeakerRanges(tracks: [.system: [SpeakerRange(start: 1, end: 2, speaker: "Aino")]])
        try ranges.write(to: root.url)
        #expect(try SpeakerRanges.load(from: root.url) == ranges)
        try Data(#"{"tracks":{"speaker":[]}}"#.utf8).write(to: root.url.appending(path: SpeakerRanges.fileName))
        #expect(throws: ObserverError.self) { try SpeakerRanges.load(from: root.url) }
    }
}

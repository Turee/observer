import Foundation
import Testing

@testable import ObserverCore

@Suite struct PipelineTests {
    static func speech(_ file: URL, _ duration: Double) -> [STTSegment] {
        file.lastPathComponent == "mic.wav"
            ? [STTSegment(start: 1, end: 3, text: "Minä testaan version maanantaina.")]
            : [STTSegment(start: 4, end: 6, text: "Hyvä, julkaistaan tiistaina.")]
    }

    @Test func meetingRunsAllStagesThenIsANoOp() async throws {
        let fixture = PipelineFixture(stt: FakeSTT(answer: Self.speech))
        let meta = try fixture.meeting()
        let events = EventLog()
        let pipeline = try fixture.pipeline()
        let result = try await pipeline.process(profile: meta.profileID, session: meta.id) { events.append($0) }
        for stage in Pipeline.stages { #expect(result.status[stage].state == .done) }
        let directory = fixture.store.directory(for: meta)
        for file in ["transcript.json", "transcript.md", "notes.json", "summary.md", "page.md", "ingest.json"] {
            #expect(FileManager.default.fileExists(atPath: directory.appending(path: file).path), "\(file) missing")
        }
        let slug = try #require(result.pageSlug)
        #expect(slug.hasPrefix("meetings/2026-11-18-testikokous-"))
        #expect(fixture.brain.pages.count == 1)
        #expect(fixture.brain.pages.first?.markdown.contains("**Ture** (00:00:01): Minä testaan version maanantaina.") == true)
        let prompt = fixture.chat.requests.first?.messages.last?.content ?? ""
        #expect(prompt.contains("[00:00:01] Minä: Minä testaan version maanantaina.\n[00:00:04] Muut: Hyvä, julkaistaan tiistaina."))
        #expect(prompt.contains("Meeting date: 2026-11-18 (keskiviikko)"))
        #expect(events.all.filter { $0.kind == .finished }.map(\.stage) == Pipeline.stages)
        #expect(events.all.contains { $0.kind == .progress })

        // A second run does nothing.
        let again = EventLog()
        _ = try await pipeline.process(profile: meta.profileID, session: meta.id) { again.append($0) }
        #expect(again.all.map(\.kind) == Array(repeating: .skipped, count: Pipeline.stages.count))
        #expect(fixture.stt.calls.count == 2)
        #expect(fixture.chat.callCount == 1)
        #expect(fixture.brain.pages.count == 1)
    }

    @Test func failedStageIsRecordedAndResumes() async throws {
        let stt = FakeSTT(answer: Self.speech)
        stt.failing = true
        let fixture = PipelineFixture(stt: stt)
        let meta = try fixture.meeting()
        let pipeline = try fixture.pipeline()
        await #expect(throws: PipelineError.self) { try await pipeline.process(profile: meta.profileID, session: meta.id) }
        let failed = try fixture.store.load(profile: meta.profileID, id: meta.id)
        #expect(failed.status.transcribed.state == .failed)
        #expect(failed.status.transcribed.error?.contains("audio/transcriptions") == false)
        #expect(failed.status.transcribed.error?.isEmpty == false)
        #expect(failed.status.summarized.state == .pending)

        stt.failing = false
        let resumed = try await pipeline.process(profile: meta.profileID, session: meta.id)
        #expect(resumed.status.transcribed.state == .done)
        #expect(resumed.status.ingested.state == .done)
        #expect(fixture.brain.pages.count == 1)
    }

    @Test func fromStageForcesItAndLaterStages() async throws {
        let fixture = PipelineFixture(stt: FakeSTT(answer: Self.speech))
        let meta = try fixture.meeting()
        let pipeline = try fixture.pipeline()
        let first = try await pipeline.process(profile: meta.profileID, session: meta.id)
        fixture.chat.enqueue(ChatResponse(content: FakeChat.notesJSON(title: "Uusi otsikko"), finishReason: "stop"))
        let second = try await pipeline.process(profile: meta.profileID, session: meta.id, from: .summarized)
        #expect(fixture.stt.calls.count == 2)  // not transcribed again
        #expect(fixture.chat.callCount == 2)
        #expect(fixture.brain.pages.count == 2)
        #expect(second.pageSlug == first.pageSlug)  // the page keeps its slug when the title changes
        #expect(fixture.brain.pages.last?.markdown.contains("title: \"Uusi otsikko\"") == true)
    }

    @Test func silentRecordingNeedsNoModelCall() async throws {
        let fixture = PipelineFixture(stt: FakeSTT { _, _ in [] })
        let meta = try fixture.meeting()
        let result = try await fixture.pipeline().process(profile: meta.profileID, session: meta.id)
        #expect(result.status.ingested.state == .done)
        #expect(fixture.chat.callCount == 0)
        let notes = try NotesFile.load(from: fixture.store.directory(for: meta))
        #expect(notes.mode == .empty)
    }

    @Test func echoIsRemovedEndToEnd() async throws {
        let sentence = "Hei, tämä on Observerin äänitesti. Palaverissa sovittiin, että uusi versio julkaistaan ensi viikon tiistaina ja Matti hoitaa testauksen."
        let fixture = PipelineFixture(stt: FakeSTT { file, _ in
            [STTSegment(start: file.lastPathComponent == "mic.wav" ? 2.87 : 2.68, end: 12.2, text: sentence)]
        })
        let meta = try fixture.meeting()
        _ = try await fixture.pipeline().process(profile: meta.profileID, session: meta.id)
        let transcript = try Transcript.load(from: fixture.store.directory(for: meta))
        #expect(transcript.segments.map(\.track) == [.system])
        #expect(transcript.dropped.count == 1)
    }

    @Test func textSessionIsSummarisedWithTheThreadPrompt() async throws {
        let fixture = PipelineFixture(stt: FakeSTT { _, _ in [] })
        let meta = try SessionImport.captureText(
            store: fixture.store, profile: fixture.config.activeProfileID, kind: .slackThread, title: "",
            text: "[2026-11-16 09:12] Laura: Staging on jumissa.\n[2026-11-16 09:15] Jari: Siivoan levyn.")
        #expect(meta.status.recorded.state == .done)
        #expect(meta.status.transcribed.state == .done)
        let result = try await fixture.pipeline().process(profile: meta.profileID, session: meta.id)
        #expect(result.status.ingested.state == .done)
        #expect(fixture.stt.calls.isEmpty)
        #expect(fixture.chat.requests.first?.messages.first?.content.contains("saved Slack thread") == true)
        let page = try #require(fixture.brain.pages.first)
        #expect(page.slug.hasPrefix("slack/saved/2026-11-16-testikokous-"))
        #expect(page.markdown.contains("type: slack"))
        #expect(page.markdown.contains("**Jari** (2026-11-16 09:15): Siivoan levyn."))
        #expect(throws: ObserverError.self) {
            try SessionImport.captureText(store: fixture.store, profile: meta.profileID, kind: .note, title: "", text: "  ")
        }
    }

    @Test func unrecordedSessionIsRefused() async throws {
        let fixture = PipelineFixture(stt: FakeSTT(answer: Self.speech))
        let meta = try fixture.store.create(profile: fixture.config.activeProfileID, kind: .meeting)
        await #expect(throws: ObserverError.self) { try await fixture.pipeline().process(profile: meta.profileID, session: meta.id) }
    }

    @Test func onlyOneRunAtATimePerProcess() async throws {
        let stt = FakeSTT(answer: Self.speech)
        stt.delay = .milliseconds(150)
        let fixture = PipelineFixture(stt: stt)
        let first = try fixture.meeting()
        let second = try fixture.meeting()
        let pipeline = try fixture.pipeline()
        async let a = pipeline.process(profile: first.profileID, session: first.id)
        async let b = pipeline.process(profile: second.profileID, session: second.id)
        _ = try await (a, b)
        #expect(stt.calls.count == 4)
        #expect(stt.maxInFlight == 1)
    }

    @Test func importAudioConvertsAndMarksRecorded() throws {
        let root = TempRoot()
        let input = root.url.appending(path: "in.wav")
        try TestAudio.writeStereo48k(input, seconds: 1.5)
        let store = SessionStore(paths: root.paths)
        let meta = try SessionImport.importAudio(
            store: store, profile: ObserverConfig.defaultProfileID, title: "Tuonti", mic: input, system: input)
        #expect(meta.status.recorded.state == .done)
        #expect(meta.tracks.map(\.role) == [.mic, .system])
        #expect(meta.tracks.allSatisfy { $0.sampleRate == 16_000 && $0.startOffsetSeconds == 0 && abs($0.durationSeconds - 1.5) < 0.01 })
        #expect(throws: ObserverError.self) {
            try SessionImport.importAudio(store: store, profile: meta.profileID, title: "", mic: nil, system: nil)
        }
    }
}

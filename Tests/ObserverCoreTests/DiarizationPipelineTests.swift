import Foundation
import ObserverTestSupport
import Synchronization
import Testing

@testable import ObserverCore

/// Diarizer fake: returns a fixed output (or throws) and counts calls.
final class FakeDiarizer: SpeakerDiarizing {
    let engineName = "fake-diarizer"
    private let state: Mutex<(output: DiarizationOutput, failure: String?, calls: Int)>

    init(_ output: DiarizationOutput, failure: String? = nil) { state = Mutex((output, failure, 0)) }

    var calls: Int { state.withLock { $0.calls } }
    func set(_ output: DiarizationOutput) { state.withLock { $0.output = output } }

    func diarize(wavURL: URL) async throws -> DiarizationOutput {
        let (output, failure) = state.withLock { state in
            state.calls += 1
            return (state.output, state.failure)
        }
        if let failure { throw ObserverError.io(failure) }
        return output
    }
}

enum Voices {
    /// 4-dimensional unit vectors; similarity between voices i and j is cos((i-j) * 1.2).
    static func vector(_ voice: Int, jitter: Double = 0) -> [Float] {
        let angle = Double(voice) * 1.2 + jitter
        return [Float(cos(angle)), Float(sin(angle)), 0, 0]
    }

    /// Three speakers on a 10 s system track: 0-3 s, 3.2-6 s, 6.2-9.5 s, with 30 s of speech each.
    static func threeSpeakers(_ voices: [Int] = [0, 1, 2], jitter: Double = 0) -> DiarizationOutput {
        DiarizationOutput(
            turns: [
                SpeakerTurn(start: 0, end: 3, speaker: 0), SpeakerTurn(start: 3.2, end: 6, speaker: 1),
                SpeakerTurn(start: 6.2, end: 9.5, speaker: 2),
            ],
            speakers: voices.enumerated().map {
                DiarizedSpeaker(index: $0.offset, embedding: vector($0.element, jitter: jitter), speechSeconds: 30)
            },
            processingSeconds: 0.01)
    }

    /// STT fake: one sentence per slice, numbered by slice file, and one for the microphone.
    static func stt() -> FakeSTT {
        FakeSTT { file, duration in
            if file.lastPathComponent == "mic.wav" {
                return [STTSegment(start: 1, end: 2, text: "Minun puheenvuoroni.")]
            }
            let name = file.deletingPathExtension().lastPathComponent
            return [STTSegment(start: 0.2, end: min(duration, 2.5), text: "Puhe numero \(name) Puhuja 2:lle.")]
        }
    }
}

extension PipelineFixture {
    func pipeline(diarizer: any SpeakerDiarizing) throws -> Pipeline {
        let prompts = try PromptLibrary.load()
        let brain = brain
        return Pipeline(
            paths: root.paths, config: config,
            services: PipelineServices(stt: stt, chat: chat, prompts: { prompts }, brain: FakeBrainBackend(ingestor: brain), diarizer: diarizer),
            timeZone: TimeZone(identifier: "Europe/Helsinki") ?? .current)
    }

    func naming() -> SpeakerNaming {
        SpeakerNaming(paths: root.paths, config: config, timeZone: TimeZone(identifier: "Europe/Helsinki") ?? .current)
    }
}

@Suite struct DiarizationPipelineTests {
    @Test func diarizedMeetingIsTranscribedPerSpeakerAndRecorded() async throws {
        let fixture = PipelineFixture(stt: Voices.stt())
        let meta = try fixture.meeting()
        let diarizer = FakeDiarizer(Voices.threeSpeakers())
        let result = try await fixture.pipeline(diarizer: diarizer).process(profile: meta.profileID, session: meta.id)
        let directory = fixture.store.directory(for: meta)

        let record = try #require(try DiarizationRecord.load(from: directory))
        #expect(record.status == .diarized)
        #expect(record.speakers.map(\.label) == ["Puhuja 1", "Puhuja 2", "Puhuja 3"])
        #expect(record.ranges.map(\.speaker) == [0, 1, 2])
        #expect(record.speakers.allSatisfy { $0.embedding.count == 4 })

        let transcript = try Transcript.load(from: directory)
        let system = transcript.segments.filter { $0.track == .system }
        #expect(system.map(\.speaker) == ["Puhuja 1", "Puhuja 2", "Puhuja 3"])
        // Session time = system offset 0.5 + range start (padded by up to 0.15 s) + 0.2.
        #expect(abs(system[0].start - 0.7) < 1e-6)
        #expect(system.map(\.start) == system.map(\.start).sorted())
        #expect(transcript.tracks.first { $0.role == .system }?.mode == .slices)
        #expect(transcript.tracks.first { $0.role == .system }?.requests == 3)
        #expect(result.status.transcribed.error?.contains("diarization: 3 speakers, 0 named, 3 ranges") == true)
        #expect(diarizer.calls == 1)
    }

    @Test func failureFallsBackToTheWholeTrackWithAWarning() async throws {
        let fixture = PipelineFixture(stt: Voices.stt())
        let meta = try fixture.meeting()
        let events = EventLog()
        let diarizer = FakeDiarizer(Voices.threeSpeakers(), failure: "models exploded")
        let result = try await fixture.pipeline(diarizer: diarizer).process(profile: meta.profileID, session: meta.id) {
            events.append($0)
        }
        for stage in Pipeline.stages { #expect(result.status[stage].state == .done) }
        let directory = fixture.store.directory(for: meta)
        let record = try #require(try DiarizationRecord.load(from: directory))
        #expect(record.status == .failed)
        #expect(record.warning?.contains("models exploded") == true)
        let transcript = try Transcript.load(from: directory)
        #expect(transcript.segments.filter { $0.track == .system }.map(\.speaker) == ["Muut"])
        #expect(transcript.tracks.first { $0.role == .system }?.mode == .whole)
        #expect(events.all.contains { $0.kind == .warning && $0.message.contains("diarization failed") })
        #expect(result.status.transcribed.error?.contains("diarization failed") == true)

        // A failed record is not reused: a forced re-run diarizes again.
        _ = try await fixture.pipeline(diarizer: FakeDiarizer(Voices.threeSpeakers()))
            .process(profile: meta.profileID, session: meta.id, from: .transcribed)
        #expect(try DiarizationRecord.load(from: directory)?.status == .diarized)
    }

    @Test func singleSpeakerUsesThePlainPath() async throws {
        let fixture = PipelineFixture(stt: Voices.stt())
        let meta = try fixture.meeting()
        let one = DiarizationOutput(
            turns: [SpeakerTurn(start: 0, end: 9, speaker: 0)],
            speakers: [DiarizedSpeaker(index: 0, embedding: Voices.vector(0), speechSeconds: 9)], processingSeconds: 0)
        let events = EventLog()
        _ = try await fixture.pipeline(diarizer: FakeDiarizer(one)).process(profile: meta.profileID, session: meta.id) {
            events.append($0)
        }
        let directory = fixture.store.directory(for: meta)
        #expect(try DiarizationRecord.load(from: directory)?.status == .singleSpeaker)
        let transcript = try Transcript.load(from: directory)
        #expect(transcript.tracks.first { $0.role == .system }?.mode == .whole)
        #expect(transcript.segments.filter { $0.track == .system }.map(\.speaker) == ["Muut"])
        #expect(events.all.contains { $0.kind == .warning && $0.message.contains("one speaker") })

        // Naming the single speaker relabels the whole system track.
        let named = try await fixture.naming().name(profile: meta.profileID, session: meta.id, index: 0, as: "Aino")
        #expect(named.relabelledSegments == 1)
        #expect(named.voicePrint == .skipped("only 9.0 s of speech; at least 20 s is needed for a voice print"))
        #expect(try Transcript.load(from: directory).segments.filter { $0.track == .system }.map(\.speaker) == ["Aino"])
    }

    @Test func disabledDiarizationNeverCallsTheDiarizer() async throws {
        var fixture = PipelineFixture(stt: Voices.stt())
        fixture.config.diarization.enabled = false
        let meta = try fixture.meeting()
        let diarizer = FakeDiarizer(Voices.threeSpeakers())
        _ = try await fixture.pipeline(diarizer: diarizer).process(profile: meta.profileID, session: meta.id)
        #expect(diarizer.calls == 0)
        #expect(try DiarizationRecord.load(from: fixture.store.directory(for: meta)) == nil)
    }

    @Test func suppliedSpeakerRangesWinOverDiarization() async throws {
        let fixture = PipelineFixture(stt: Voices.stt())
        let meta = try fixture.meeting()
        let directory = fixture.store.directory(for: meta)
        try SpeakerRanges(tracks: [.system: [SpeakerRange(start: 0, end: 5, speaker: "Liisa")]]).write(to: directory)
        let diarizer = FakeDiarizer(Voices.threeSpeakers())
        _ = try await fixture.pipeline(diarizer: diarizer).process(profile: meta.profileID, session: meta.id)
        #expect(diarizer.calls == 0)
        #expect(try Transcript.load(from: directory).speakers.contains("Liisa"))
    }

    @Test func namingRelabelsEnrolsAndReingestsThenTheVoiceIsRecognised() async throws {
        let fixture = PipelineFixture(stt: Voices.stt())
        let meta = try fixture.meeting()
        fixture.chat.enqueue(
            ChatResponse(
                content: """
                    {"title":"Palaveri","summary":"Puhuja 2 esitteli suunnitelman, Puhuja 22 ei.","decisions":[],\
                    "action_items":[{"task":"Lähetä raportti.","owner":"Puhuja 2","due_text":null,"due_date":null}],\
                    "open_questions":[],"people":[{"name":"Puhuja 2","role":null}],"projects":[]}
                    """, finishReason: "stop"))
        let pipeline = try fixture.pipeline(diarizer: FakeDiarizer(Voices.threeSpeakers()))
        _ = try await pipeline.process(profile: meta.profileID, session: meta.id)
        let directory = fixture.store.directory(for: meta)

        let naming = fixture.naming()
        let before = try naming.speakers(profile: meta.profileID, session: meta.id)
        #expect(before.map(\.label) == ["Puhuja 1", "Puhuja 2", "Puhuja 3"])
        #expect(before[1].sampleQuote == "Puhe numero 1 Puhuja 2:lle.")
        #expect(before[1].segmentCount == 1)

        let result = try await naming.name(profile: meta.profileID, session: meta.id, index: 1, as: "Aino Virtanen")
        guard case .enrolled(let print) = result.voicePrint else {
            Issue.record("expected enrolment, got \(result.voicePrint)")
            return
        }
        #expect(result.previousLabel == "Puhuja 2")
        #expect(result.relabelledSegments == 1)
        #expect(result.ingestionPending)
        #expect(result.updatedFiles.contains("page.md"))

        let transcript = try Transcript.load(from: directory)
        #expect(transcript.segments.filter { $0.track == .system }.map(\.speaker) == ["Puhuja 1", "Aino Virtanen", "Puhuja 3"])
        // The text of a segment is never rewritten, only its speaker.
        #expect(transcript.segments.contains { $0.text == "Puhe numero 1 Puhuja 2:lle." })
        let notes = try NotesFile.load(from: directory).notes
        #expect(notes.summary == "Aino Virtanen esitteli suunnitelman, Puhuja 22 ei.")
        #expect(notes.actionItems.first?.owner == "Aino Virtanen")
        let page = try String(contentsOf: directory.appending(path: "page.md"), encoding: .utf8)
        #expect(page.contains("attendees: [\"Aino Virtanen\"]") || page.contains("attendees: [Aino Virtanen]"))
        #expect(try fixture.store.load(profile: meta.profileID, id: meta.id).status.ingested.state == .pending)

        // The next run re-ingests only: the gbrain page gets the new name.
        _ = try await pipeline.process(profile: meta.profileID, session: meta.id)
        #expect(fixture.brain.pages.count == 2)
        #expect(fixture.brain.pages.last?.markdown.contains("**Aino Virtanen** (") == true)
        #expect(fixture.chat.callCount == 1)

        // Naming again with the same name changes nothing in the voice prints.
        let again = try await naming.name(profile: meta.profileID, session: meta.id, index: 1, as: "aino virtanen")
        #expect(again.voicePrint == .unchanged(print))

        // A second meeting with the same voice (slightly different embedding) is recognised.
        let second = try fixture.meeting()
        let pipeline2 = try fixture.pipeline(diarizer: FakeDiarizer(Voices.threeSpeakers([3, 1, 4], jitter: 0.1)))
        _ = try await pipeline2.process(profile: second.profileID, session: second.id)
        let record = try #require(try DiarizationRecord.load(from: fixture.store.directory(for: second)))
        #expect(record.speakers.map(\.label) == ["Puhuja 1", "Aino Virtanen", "Puhuja 3"])
        #expect(record.speakers[1].labelSource == .voicePrint)
        #expect((record.speakers[1].match?.similarity ?? 0) > 0.99)
        let transcript2 = try Transcript.load(from: fixture.store.directory(for: second))
        #expect(transcript2.speakers.contains("Aino Virtanen"))
    }

    @Test func renamingASpeakerReplacesItsOwnFreshVoicePrint() async throws {
        let fixture = PipelineFixture(stt: Voices.stt())
        let meta = try fixture.meeting()
        _ = try await fixture.pipeline(diarizer: FakeDiarizer(Voices.threeSpeakers()))
            .process(profile: meta.profileID, session: meta.id)
        let naming = fixture.naming()
        _ = try await naming.name(profile: meta.profileID, session: meta.id, index: 0, as: "Mikko")
        let renamed = try await naming.name(profile: meta.profileID, session: meta.id, index: 0, as: "Mikko Korhonen")
        #expect(renamed.previousLabel == "Mikko")
        let prints = try await naming.voicePrints(profile: meta.profileID).all()
        #expect(prints.map(\.name) == ["Mikko Korhonen"])
    }

    @Test func candidatesAreTheClosestVoicesNoOtherSpeakerCarries() async throws {
        let fixture = PipelineFixture(stt: Voices.stt())
        let first = try fixture.meeting()
        _ = try await fixture.pipeline(diarizer: FakeDiarizer(Voices.threeSpeakers()))
            .process(profile: first.profileID, session: first.id)
        let naming = fixture.naming()
        _ = try await naming.name(profile: first.profileID, session: first.id, index: 0, as: "Mikko")
        _ = try await naming.name(profile: first.profileID, session: first.id, index: 2, as: "Liisa")

        // Voices at 0.9, 2.1 and 3.3 rad against prints at 0 (Mikko) and 2.4 (Liisa): only the second is recognised.
        let second = try fixture.meeting()
        _ = try await fixture.pipeline(diarizer: FakeDiarizer(Voices.threeSpeakers(jitter: 0.9)))
            .process(profile: second.profileID, session: second.id)
        let speakers = try naming.speakers(profile: second.profileID, session: second.id)
        #expect(speakers.map(\.label) == ["Puhuja 1", "Liisa", "Puhuja 3"])
        #expect(speakers[0].candidates.map(\.name) == ["Mikko"])
        #expect(speakers[1].candidates.map(\.name) == ["Mikko"])
        // Liisa is the closest voice to the third speaker, but the second one already carries the name.
        #expect(speakers[2].bestScore?.name == "Liisa")
        #expect(speakers[2].candidates.map(\.name) == ["Mikko"])
    }

    @Test func invalidNamesAndIndexesAreRejected() async throws {
        let fixture = PipelineFixture(stt: Voices.stt())
        let meta = try fixture.meeting()
        _ = try await fixture.pipeline(diarizer: FakeDiarizer(Voices.threeSpeakers()))
            .process(profile: meta.profileID, session: meta.id)
        let naming = fixture.naming()
        await #expect(throws: ObserverError.self) {
            try await naming.name(profile: meta.profileID, session: meta.id, index: 7, as: "Liisa")
        }
        await #expect(throws: ObserverError.self) {
            try await naming.name(profile: meta.profileID, session: meta.id, index: 0, as: "Liisa: (pomo)")
        }
        await #expect(throws: ObserverError.self) {
            try await naming.name(profile: meta.profileID, session: meta.id, index: 0, as: "   ")
        }
    }
}

@Suite struct VoicePrintProfileIsolationTests {
    @Test func voicePrintsNeverCrossProfiles() async throws {
        var fixture = PipelineFixture(stt: Voices.stt())
        try fixture.config.addProfile(id: try ProfileID("work"), name: "Work", paths: fixture.root.paths, engines: .fake)
        let home = fixture.config.activeProfileID
        let work = try ProfileID("work")

        // Enrol "Aino" in the default profile.
        let first = try fixture.meeting()
        _ = try await fixture.pipeline(diarizer: FakeDiarizer(Voices.threeSpeakers()))
            .process(profile: home, session: first.id)
        _ = try await fixture.naming().name(profile: home, session: first.id, index: 1, as: "Aino")
        #expect(FileManager.default.fileExists(atPath: fixture.root.paths.voicePrintsDirectory(home).appending(path: "voiceprints.json").path))

        // The same voice in the work profile stays anonymous.
        let start = Date(timeIntervalSince1970: 1_795_100_000)
        var meta = try fixture.store.create(profile: work, kind: .meeting, startedAt: start)
        let directory = fixture.store.directory(for: meta)
        for role in [TrackRole.mic, .system] {
            try TestAudio.writeWAV(directory.appending(path: role.fileName), seconds: 10)
            meta.setTrack(TrackInfo(role: role, file: role.fileName, sampleRate: 16_000, channels: 1, startOffsetSeconds: 0, frames: 160_000))
        }
        meta.mark(.recorded, .done)
        try fixture.store.update(meta)
        _ = try await fixture.pipeline(diarizer: FakeDiarizer(Voices.threeSpeakers()))
            .process(profile: work, session: meta.id)
        let record = try #require(try DiarizationRecord.load(from: directory))
        #expect(record.speakers.map(\.label) == ["Puhuja 1", "Puhuja 2", "Puhuja 3"])
        #expect(record.speakers.allSatisfy { $0.scores.isEmpty })
        #expect(!FileManager.default.fileExists(atPath: fixture.root.paths.voicePrintsDirectory(work).path))

        // Naming in the work profile writes only the work profile's prints.
        _ = try await fixture.naming().name(profile: work, session: meta.id, index: 1, as: "Aino")
        let homePrints = try await fixture.naming().voicePrints(profile: home).all()
        let workPrints = try await fixture.naming().voicePrints(profile: work).all()
        #expect(homePrints.map(\.name) == ["Aino"])
        #expect(workPrints.map(\.name) == ["Aino"])
        #expect(workPrints.first?.enrolmentCount == 1)
        #expect(homePrints.first?.id != workPrints.first?.id)

        // A session is only reachable through its own profile.
        #expect(throws: (any Error).self) { try fixture.naming().speakers(profile: work, session: first.id) }
        await #expect(throws: (any Error).self) {
            try await fixture.naming().name(profile: work, session: first.id, index: 0, as: "X")
        }
        #expect(fixture.root.paths.voicePrintsDirectory(home) != fixture.root.paths.voicePrintsDirectory(work))
    }
}

@Suite struct DiarizationSupportTests {
    @Test func wholeWordReplacementLeavesLongerLabelsAlone() {
        let text = "Puhuja 1 ja Puhuja 12 sekä (Puhuja 1)."
        #expect(SpeakerRelabel.replacingWholeWord("Puhuja 1", with: "Aino", in: text) == "Aino ja Puhuja 12 sekä (Aino).")
        #expect(!SpeakerRelabel.isReplaceableInText("Muut", userDisplayName: "Ture"))
        #expect(!SpeakerRelabel.isReplaceableInText("Ture", userDisplayName: "Ture"))
        #expect(SpeakerRelabel.isReplaceableInText("Puhuja 3", userDisplayName: "Ture"))
    }

    @Test func recordMapsTrackTimesToSpeakers() {
        let record = DiarizationRecord(
            sessionID: SessionID(rawValue: "s-1")!, status: .diarized, engine: "x", audioSeconds: 10, processingSeconds: 0,
            ranges: [TranscriptionRange(start: 0, end: 3, speaker: 0), TranscriptionRange(start: 5, end: 8, speaker: 1)],
            speakers: [])
        #expect(record.speakerIndex(atTrackTime: 1) == 0)
        #expect(record.speakerIndex(atTrackTime: 3.02) == 0)
        #expect(record.speakerIndex(atTrackTime: 4.5) == 1)
        #expect(record.speakerIndex(atTrackTime: 20) == 1)
    }

    @Test func matcherIsOneToOneAndRespectsMinimumSpeech() {
        let aino = VoicePrint(
            id: UUID(), name: "Aino", embedding: Voices.vector(0), speechSeconds: 30, enrolmentCount: 1,
            createdAt: Date(), updatedAt: Date())
        var record = DiarizationRecord(
            sessionID: SessionID(rawValue: "s-1")!, status: .diarized, engine: "x", audioSeconds: 10, processingSeconds: 0,
            speakers: [
                .init(index: 0, label: "Puhuja 1", speechSeconds: 30, embedding: Voices.vector(0, jitter: 0.3)),
                .init(index: 1, label: "Puhuja 2", speechSeconds: 30, embedding: Voices.vector(0, jitter: 0.05)),
                .init(index: 2, label: "Puhuja 3", speechSeconds: 3, embedding: Voices.vector(0)),
            ])
        VoicePrintMatcher.apply(
            prints: [aino], to: &record, threshold: 0.75, minimumSeconds: 8, genericLabel: DiarizedSpeaker.label)
        #expect(record.speakers.map(\.label) == ["Puhuja 1", "Aino", "Puhuja 3"])
        #expect(record.speakers[2].scores.first?.similarity == 1)
    }

    @Test func configDecodesDefaultsAndSetsKeys() throws {
        let old = try JSONDecoder().decode(ObserverConfig.self, from: Data(#"{"profiles":[]}"#.utf8))
        #expect(old.diarization == DiarizationConfig())
        #expect(old.diarization.enabled)
        var config = old
        try config.set(key: "diarization.enabled", value: "false")
        try config.set(key: "diarization.matchThreshold", value: "0.8")
        try config.set(key: "diarization.modelDirectory", value: "/tmp/models")
        #expect(!config.diarization.enabled)
        #expect(config.diarization.matchThreshold == 0.8)
        #expect(throws: ObserverError.self) { try config.set(key: "diarization.matchThreshold", value: "2") }
        #expect(throws: ObserverError.self) { try config.set(key: "diarization.nope", value: "1") }
        let paths = ObserverPaths(root: URL(fileURLWithPath: "/tmp/observer-root"))
        #expect(config.diarization.resolvedModelDirectory(paths: paths).path == "/tmp/models")
        #expect(DiarizationConfig().resolvedModelDirectory(paths: paths).path == "/tmp/observer-root/models/diarization")
        let roundTrip = try JSONDecoder().decode(ObserverConfig.self, from: JSONEncoder().encode(config))
        #expect(roundTrip.diarization == config.diarization)
    }
}

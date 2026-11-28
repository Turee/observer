import Foundation
import ObserverCore
import Testing

@testable import ObserverUI

@MainActor
@Suite struct LaunchRecoveryTests {
    @Test func launchQueuesInterruptedAndUnprocessedSessionsAndShowsRecentFailures() async throws {
        let paths = try makeHome(profiles: ["work", "home"])
        let store = SessionStore(paths: paths)
        let work = try ProfileID("work")
        let home = try ProfileID("home")
        func session(_ profile: ProfileID, startedAt: Date = Date(), _ mutate: (inout SessionMeta) -> Void) throws -> SessionID {
            var meta = try store.create(profile: profile, kind: .meeting, startedAt: startedAt)
            meta.mark(.recorded, .done)
            mutate(&meta)
            try store.update(meta)
            return meta.id
        }
        let interrupted = try session(work) { $0.mark(.transcribed, .running) }
        let unprocessed = try session(home) { _ in }
        let failed = try session(work) {
            $0.mark(.transcribed, .done)
            $0.mark(.summarized, .failed, error: "HTTP 502")
        }
        let oldFailure = try session(work, startedAt: Date().addingTimeInterval(-30 * 24 * 3600)) {
            $0.mark(.transcribed, .failed, error: "old")
        }
        let done = try session(work) { meta in for stage in Pipeline.stages { meta.mark(stage, .done) } }
        var recordingFailed = try store.create(profile: work, kind: .meeting)
        recordingFailed.mark(.recorded, .failed, error: "no audio")
        try store.update(recordingFailed)

        let harness = Harness(paths: paths)
        harness.recorder.recovered = 1
        let app = harness.app()
        app.launch()
        await app.queue.waitUntilIdle()

        #expect(Set(harness.processor.calls.map(\.session)) == [interrupted, unprocessed])
        #expect(harness.processor.calls.first { $0.session == unprocessed }?.profile == home)
        #expect(app.queue.failures.keys.contains(failed))
        #expect(!app.queue.failures.keys.contains(oldFailure))
        #expect(!harness.processor.calls.contains { $0.session == done })
        #expect(app.notice?.text.contains("Recovered 2 interrupted recordings") == true)  // one per profile
        let rows = Dictionary(uniqueKeysWithValues: app.sessions.map { ($0.id, $0) })
        #expect(rows[recordingFailed.id]?.canRetry == false)
        #expect(rows[done]?.status == .done)
        #expect(rows[unprocessed] == nil)  // other profile
    }

    @Test func launchWithoutConfigWritesNothing() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "observer-ui-empty-\(UUID().uuidString)")
        let harness = Harness(paths: ObserverPaths(root: root))
        let app = harness.app()
        app.launch()
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(app.config.activeProfileID == ObserverConfig.defaultProfileID)
        #expect(app.menuBarState == .idle)
    }

    /// A session waiting for a gbrain server is not re-run at every launch while
    /// its profile has none, and is sent at launch once the profile is connected.
    @Test func launchQueuesSessionsWaitingForAServerOnlyWhenConnected() async throws {
        let paths = try makeHome(profiles: ["work", "home"])
        var config = try ConfigStore(paths: paths).load()
        config.profiles[1].brain = BrainConnection(kind: "gbrain", settings: ["url": "http://127.0.0.1:7533", "credentialsFile": "/tmp/home-creds.json"])
        try ConfigStore(paths: paths).save(config)
        let store = SessionStore(paths: paths)
        var waiting: [SessionID] = []
        for profile in config.profiles {
            var meta = try store.create(profile: profile.id, kind: .note, title: "x", startedAt: Date())
            for stage in [PipelineStage.recorded, .transcribed, .summarized] { meta.mark(stage, .done) }
            meta.mark(.ingested, .blocked, error: "not connected")
            try store.update(meta)
            waiting.append(meta.id)
        }
        let harness = Harness(paths: paths)
        let app = harness.app()
        app.launch()
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [waiting[1]])
        #expect(app.sessions.first?.status == .notConnected(message: "not connected"))
    }
}

@MainActor
@Suite struct ProfileSwitchTests {
    @Test func switchingIsRefusedWhileRecordingAndSavedOtherwise() async throws {
        let paths = try makeHome(profiles: ["work", "home"])
        let harness = Harness(paths: paths)
        let app = harness.app()
        let home = try ProfileID("home")

        await app.recording.start()
        app.switchProfile(to: home)
        #expect(app.config.activeProfileID.rawValue == "work")
        var changed = app.config
        try changed.useProfile(home)
        #expect(throws: ObserverError.self) { try app.save(changed) }
        app.recording.stop()

        app.switchProfile(to: home)
        #expect(app.config.activeProfileID == home)
        #expect(try ConfigStore(paths: paths).load().activeProfileID == home)
        await app.queue.waitUntilIdle()
    }

    @Test func recordingGoesIntoTheActiveProfile() async throws {
        let paths = try makeHome(profiles: ["work", "home"])
        let harness = Harness(paths: paths)
        let app = harness.app()
        app.switchProfile(to: try ProfileID("home"))
        await app.recording.start()
        #expect(harness.recorder.starts.first?.profile.rawValue == "home")
        app.recording.stop()
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.first?.profile.rawValue == "home")
    }
}

@MainActor
@Suite struct ClipboardModelTests {
    @Test func savesClipboardAsThreadAndQueuesIt() async throws {
        let harness = Harness(paths: try makeHome())
        let text = "[2026-11-17 08:15] Liisa: Keittiössä on vettä.\n[2026-11-17 08:20] Ture: Suljen venttiilin."
        harness.clipboard.text = text
        let app = harness.app()
        app.clipboard.refresh()
        #expect(app.clipboard.contents == .text(characters: text.count, words: 11))
        #expect(app.clipboard.summary == "\(text.count) characters, 11 words")
        app.clipboard.title = "Mökki"
        #expect(app.clipboard.save())
        await app.queue.waitUntilIdle()

        let call = try #require(harness.processor.calls.first)
        let meta = try SessionStore(paths: harness.paths).load(profile: call.profile, id: call.session)
        #expect(meta.kind == .slackThread)
        #expect(meta.title == "Mökki")
        #expect(app.clipboard.title.isEmpty)
        #expect(app.sessions.first?.kind == .slackThread)
    }

    @Test func emptyClipboardIsReported() throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        app.clipboard.refresh()
        #expect(!app.clipboard.hasText)
        #expect(!app.clipboard.save())
        #expect(app.clipboard.failed)
    }

    @Test func measureCountsCharactersAndWords() {
        #expect(ClipboardModel.measure("  \n ") == .empty)
        #expect(ClipboardModel.measure(" yksi kaksi\nkolme ") == .text(characters: 16, words: 3))
    }
}

@MainActor
@Suite struct SessionDetailTests {
    @Test func loadsNotesAndTranscriptAndNamesSpeakers() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        let store = SessionStore(paths: harness.paths)
        var meta = try store.create(profile: app.config.activeProfileID, kind: .meeting)
        for stage in PipelineStage.allCases { meta.mark(stage, .done) }
        try store.update(meta)
        let directory = store.directory(for: meta)
        try NotesFile(
            sessionID: meta.id, kind: .meeting, mode: .single, model: "m", referenceDate: "2026-11-20", parts: 1,
            promptTokens: 1, completionTokens: 1, wallSeconds: 1,
            notes: Notes(title: "Viikkopalaveri", summary: "Yhteenveto.", decisions: [.init(decision: "Päätös")])
        ).write(to: directory, userDisplayName: "Ture")
        try Transcript(
            sessionID: meta.id,
            segments: [
                .init(start: 1, end: 2, speaker: "Ture", track: .mic, text: "Hei."),
                .init(start: 3, end: 5, speaker: "Puhuja 1", track: .system, text: "Hei kaikki."),
            ]
        ).write(to: directory)

        let detail = SessionDetailModel(app: app, profile: meta.profileID, session: meta.id)
        detail.load()
        #expect(detail.title == "Viikkopalaveri")
        #expect(detail.notes?.decisions.first?.decision == "Päätös")
        #expect(detail.lines.map(\.speaker) == ["Ture", "Puhuja 1"])
        #expect(detail.lines.first?.isUser == true)
        #expect(detail.lines.last?.time == "00:00:03")
        #expect(detail.speakers.count == 1)

        detail.nameDrafts[0] = "  Aino Virtanen "
        await detail.nameSpeaker(0)
        #expect(harness.naming.named.withLock { $0.map(\.1) } == ["Aino Virtanen"])
        #expect(detail.message?.contains("Puhuja 1 is now Aino Virtanen") == true)
        #expect(detail.nameDrafts[0] == nil)
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [meta.id])
    }

    /// The user names speakers by ear: each speaker card plays stretches of the recording.
    @Test func playsAndStopsSpeakerSamples() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        let store = SessionStore(paths: harness.paths)
        let meta = try store.create(profile: app.config.activeProfileID, kind: .meeting)
        let detail = SessionDetailModel(app: app, profile: meta.profileID, session: meta.id, tab: .speakers)
        detail.load()
        #expect(detail.speakers.first?.clips.count == 2)

        detail.toggleClip(speaker: 0, clip: 1)
        #expect(harness.clipPlayer.played == [.init(file: "system.wav", start: 20, end: 32)])
        #expect(detail.playing == .init(speaker: 0, clip: 1))
        // Another sample replaces the one playing.
        detail.toggleClip(speaker: 0, clip: 0)
        #expect(harness.clipPlayer.played.last == .init(file: "system.wav", start: 3, end: 9))
        #expect(detail.playing == .init(speaker: 0, clip: 0))
        // The same button stops it.
        detail.toggleClip(speaker: 0, clip: 0)
        #expect(detail.playing == nil)
        #expect(harness.clipPlayer.played.count == 2)
        // A sample that plays to its end clears the state.
        detail.toggleClip(speaker: 0, clip: 0)
        harness.clipPlayer.finish()
        #expect(detail.playing == nil)
        // Unknown samples are ignored; a player failure is reported.
        detail.toggleClip(speaker: 0, clip: 7)
        detail.toggleClip(speaker: 4, clip: 0)
        #expect(harness.clipPlayer.played.count == 3)
        harness.clipPlayer.failing = true
        detail.toggleClip(speaker: 0, clip: 0)
        #expect(detail.playing == nil)
        #expect(detail.error?.contains("could not be played") == true)

        // While a recording runs nothing is played: it would be recorded as meeting audio.
        harness.clipPlayer.failing = false
        await app.recording.start()
        #expect(app.recording.isBusy)
        detail.toggleClip(speaker: 0, clip: 0)
        #expect(harness.clipPlayer.played.count == 3)
        #expect(detail.playing == nil)
        #expect(detail.error?.contains("Stop the recording") == true)
    }

    @Test func textSessionsShowTheirSourceAndNoSpeakers() throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        let meta = try SessionImport.captureText(
            store: SessionStore(paths: harness.paths), profile: app.config.activeProfileID, kind: .note, title: "",
            text: "Muistiinpano")
        let detail = SessionDetailModel(app: app, profile: meta.profileID, session: meta.id, tab: .transcript)
        detail.load()
        #expect(detail.sourceText == "Muistiinpano\n")
        #expect(detail.speakers.isEmpty)
        #expect(detail.speakersUnavailable != nil)
        #expect(detail.title == "Note")
    }

    @Test func sessionRefRoundTripsAndRejectsBadIDs() throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        let ref = SessionRef(profile: try ProfileID("work"), session: try SessionID("20261120-101500-meeting-abcdef"), tab: .speakers)
        let decoded = try JSONDecoder().decode(SessionRef.self, from: JSONEncoder().encode(ref))
        #expect(decoded == ref)
        #expect(SessionDetailModel(app: app, ref: ref)?.tab == .speakers)
        #expect(SessionDetailModel(app: app, ref: SessionRef(profile: try ProfileID("work"), session: try SessionID("x"))) != nil)
        var bad = ref
        bad.profile = "../other"
        #expect(SessionDetailModel(app: app, ref: bad) == nil)
    }
}

@MainActor
@Suite struct FailureHintTests {
    @Test func localNetworkBlockGetsANoticeWithTheSettingsAction() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        let store = SessionStore(paths: harness.paths)
        var meta = try store.create(profile: app.config.activeProfileID, kind: .meeting)
        meta.mark(.recorded, .done)
        meta.mark(.transcribed, .done)
        meta.mark(.summarized, .failed, error: "http://gw/v1/chat/completions: The Internet connection appears to be offline.")
        try store.update(meta)
        app.launch()
        #expect(app.notice?.action == .openLocalNetworkSettings)
        app.perform(.openLocalNetworkSettings)
        #expect(harness.system.opened == ["local network settings"])
        #expect(FailureHint.notice(for: "HTTP 500") == nil)
    }

    @Test func healthCheckExplainsAnOfflineAnswer() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths, transport: StubTransport(error: URLError(.notConnectedToInternet)))
        let config = try ConfigStore(paths: paths).load()
        let check = await harness.services.health.run(.speechToText, config: config, paths: paths, microphone: .granted, systemAudio: .none)
        #expect(check.status == .failed)
        #expect(check.detail.contains("Local Network"))
    }
}

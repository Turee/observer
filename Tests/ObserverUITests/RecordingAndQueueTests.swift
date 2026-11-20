import Foundation
import ObserverCore
import Testing

@testable import ObserverUI

@MainActor
@Suite struct RecordingModelTests {
    @Test func startAsksForUndeterminedMicrophoneThenRecordsAndStopQueuesProcessing() async throws {
        let harness = Harness(paths: try makeHome(), microphone: FakeMicrophone(status: .notDetermined, answer: true))
        let app = harness.app()
        app.recording.title = "  Viikkopalaveri "
        await app.recording.start()

        #expect(harness.microphone.requests == 1)
        #expect(app.recording.phase == .recording)
        #expect(harness.recorder.starts.first?.captureMicrophone == true)
        #expect(harness.recorder.starts.first?.title == "Viikkopalaveri")
        #expect(harness.activity.active.count == 1)
        #expect(app.menuBarState == .recording)
        #expect(!app.canSwitchProfile)

        let id = try #require(app.recording.sessionID)
        app.recording.title = "Kuusamo-palaveri"  // edited during the recording
        app.recording.stop()

        #expect(app.recording.phase == .idle)
        #expect(app.recording.title.isEmpty)
        #expect(harness.recorder.handle?.stopped == 1)
        let meta = try SessionStore(paths: harness.paths).load(profile: app.config.activeProfileID, id: id)
        #expect(meta.title == "Kuusamo-palaveri")
        #expect(app.preferences.systemAudio == .permitted)
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [id])
        #expect(harness.activity.active.isEmpty)
    }

    @Test func deniedMicrophoneDoesNotStartButOffersSystemOnlyRecording() async throws {
        let harness = Harness(paths: try makeHome(), microphone: FakeMicrophone(status: .denied))
        let app = harness.app()
        await app.recording.start()

        #expect(harness.microphone.requests == 0)
        #expect(app.recording.phase == .idle)
        #expect(app.recording.microphoneDenied)
        #expect(harness.recorder.starts.isEmpty)
        #expect(app.menuBarState == .attention)

        await app.recording.start(withoutMicrophone: true)
        #expect(app.recording.phase == .recording)
        #expect(app.recording.withoutMicrophone)
        #expect(harness.recorder.starts.first?.captureMicrophone == false)
        #expect(!app.recording.microphoneDenied)
    }

    @Test func quietSystemTrackHintAfterFiveSecondsOfZeros() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        await app.recording.start()
        harness.recorder.levels = RecordingLevels(micPeak: 0.2, systemPeak: 0, systemAllZeroSeconds: 2)
        app.recording.tick()
        #expect(!app.recording.systemAudioQuiet)
        harness.recorder.levels = RecordingLevels(micPeak: 0.2, systemPeak: 0, systemAllZeroSeconds: 6)
        app.recording.tick()
        #expect(app.recording.systemAudioQuiet)
        harness.recorder.levels = RecordingLevels(micPeak: 0.2, systemPeak: 0.1, systemAllZeroSeconds: nil)
        app.recording.tick()
        #expect(!app.recording.systemAudioQuiet)
    }

    @Test func suspectSystemAudioAfterStopShowsNoticeAndRemembersIt() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        await app.recording.start()
        harness.recorder.handle?.suspect = true
        app.recording.stop()
        #expect(app.notice?.action == .openSystemAudioSettings)
        #expect(AppPreferences.load(paths: harness.paths).systemAudio == .probablyNotPermitted)
        app.perform(.openSystemAudioSettings)
        #expect(harness.system.opened == ["system audio settings"])
        await app.queue.waitUntilIdle()
    }

    @Test func shutdownStopsTheRecording() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        await app.recording.start()
        let id = try #require(app.recording.sessionID)
        app.shutdown()
        #expect(harness.recorder.handle?.stopped == 1)
        let meta = try SessionStore(paths: harness.paths).load(profile: app.config.activeProfileID, id: id)
        #expect(meta.status.recorded.state == .done)
        await app.queue.waitUntilIdle()
    }
}

@MainActor
@Suite struct ProcessingQueueTests {
    @Test func processesJobsOneAtATimeInOrderAndRecordsFailures() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        let store = SessionStore(paths: harness.paths)
        let profile = app.config.activeProfileID
        var ids: [SessionID] = []
        for _ in 0..<3 {
            var meta = try store.create(profile: profile, kind: .meeting)
            meta.mark(.recorded, .done)
            try store.update(meta)
            ids.append(meta.id)
        }
        harness.processor.fail(ids[1])
        for id in ids { app.queue.enqueue(ProcessingJob(profile: profile, session: id)) }
        app.queue.enqueue(ProcessingJob(profile: profile, session: ids[2]))  // duplicate: ignored
        #expect(app.queue.position(of: ids[2]) == .queued(ahead: 2))
        #expect(app.menuBarState == .processing)

        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == ids)
        #expect(harness.processor.maxInFlight == 1)
        #expect(app.queue.failures[ids[1]] == .init(stage: .summarized, message: "HTTP 500: boom"))
        #expect(app.queue.warnings[ids[0]] == ["diarization fell back"])
        #expect(harness.activity.active.isEmpty)
        #expect(app.menuBarState == .attention)

        let failed = try #require(app.sessions.first { $0.id == ids[1] })
        #expect(failed.status == .failed(stage: .summarized, message: "HTTP 500: boom"))
        #expect(failed.statusText == "Summary failed")
        #expect(failed.canRetry)

        app.retry(failed)
        #expect(app.queue.failures[ids[1]] == nil)
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.count == 4)
    }

    @Test func notifiesOnlyWhenSwitchedOn() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        let store = SessionStore(paths: harness.paths)
        var meta = try store.create(profile: app.config.activeProfileID, kind: .meeting, title: "Palaveri")
        meta.mark(.recorded, .done)
        try store.update(meta)
        app.queue.enqueue(ProcessingJob(profile: meta.profileID, session: meta.id))
        await app.queue.waitUntilIdle()
        #expect(harness.notifications.posted.isEmpty)
        #expect(harness.notifications.authorizationRequests == 0)

        await app.setNotifyWhenProcessed(true)
        #expect(harness.notifications.authorizationRequests == 1)
        #expect(app.preferences.notifyWhenProcessed)
        app.queue.enqueue(ProcessingJob(profile: meta.profileID, session: meta.id, from: .summarized))
        await app.queue.waitUntilIdle()
        #expect(harness.notifications.posted == ["Processed: Palaveri"])
    }

    @Test func notificationPermissionRefusedKeepsTheToggleOff() async throws {
        let harness = Harness(paths: try makeHome())
        harness.notifications.allow = false
        let app = harness.app()
        await app.setNotifyWhenProcessed(true)
        #expect(!app.preferences.notifyWhenProcessed)
        #expect(app.notice?.kind == .warning)
    }
}

import Foundation
import ObserverCore
import Testing

@testable import ObserverUI

@MainActor
@Suite struct SettingsModelTests {
    @Test func addsAProfileWithoutAServer() throws {
        let harness = Harness(paths: try makeHome())
        let settings = SettingsModel(app: harness.app())
        settings.newProfile.name = "Sivuprojekti Ä"
        #expect(settings.newProfile.resolvedID == "sivuprojekti-a")
        settings.addProfile()
        #expect(settings.error == nil)
        let profile = try #require(settings.app.config.profile(try ProfileID("sivuprojekti-a")))
        #expect(!settings.app.engines.isConnected(profile))
        #expect(try ConfigStore(paths: harness.paths).load().profiles.count == 2)
        #expect(settings.newProfile == SettingsModel.NewProfile())
    }

    @Test func addsAConnectedProfileOnlyWithBothFields() throws {
        let harness = Harness(paths: try makeHome())
        let settings = SettingsModel(app: harness.app())
        settings.newProfile.name = "Työ"
        settings.newProfile.settings["url"] = "http://127.0.0.1:7433/mcp"
        settings.addProfile()
        #expect(settings.error?.contains("both") == true)
        #expect(settings.app.config.profiles.count == 1)
        settings.newProfile.settings["credentialsFile"] = "/tmp/tyo.json"
        settings.addProfile()
        #expect(settings.error == nil)
        let profile = try #require(settings.app.config.profile(try ProfileID("tyo")))
        #expect(profile.brain["url"] == "http://127.0.0.1:7433")
        #expect(profile.brain["credentialsFile"] == "/tmp/tyo.json")
    }

    /// Connecting a profile checks it and queues the sessions that were waiting for a server.
    @Test func savingAConnectionChecksItAndQueuesWaitingSessions() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let app = harness.app()
        let store = SessionStore(paths: paths)
        var waiting = try store.create(profile: app.config.activeProfileID, kind: .note, title: "x", startedAt: Date())
        for stage in [PipelineStage.recorded, .transcribed, .summarized] { waiting.mark(stage, .done) }
        waiting.mark(.ingested, .blocked, error: "not connected")
        try store.update(waiting)
        let settings = SettingsModel(app: app)
        let id = app.config.activeProfileID
        settings.connectionDrafts[id] = .init(kind: "gbrain", settings: ["url": "http://127.0.0.1:7533"])
        await settings.saveConnection(id)
        #expect(settings.error?.contains("both") == true)
        settings.connectionDrafts[id] = .init(kind: "gbrain", settings: ["url": "http://127.0.0.1:7533", "credentialsFile": "/tmp/creds.json"])
        await settings.saveConnection(id)
        #expect(settings.error == nil)
        #expect(app.config.profile(id).map(app.engines.isConnected) == true)
        guard case .checked(let check)? = settings.connections[id] else {
            Issue.record("no connection check")
            return
        }
        #expect(check.outcome == .connected)
        #expect(settings.message?.contains("1 waiting session") == true)
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.contains { $0.session == waiting.id })
    }

    /// A profile on an engine this build does not include keeps its settings
    /// through other changes, says why it is not connected, and can be moved
    /// to a registered engine.
    @Test func aProfileOnAnUnknownEngineCanBeMovedToAKnownOne() async throws {
        let paths = try makeHome(profiles: ["work", "home"])
        var config = try ConfigStore(paths: paths).load()
        config.profiles[1].brain = BrainConnection(kind: "future", settings: ["path": "/x"])
        try ConfigStore(paths: paths).save(config)
        let harness = Harness(paths: paths)
        let app = harness.app()
        let settings = SettingsModel(app: app)
        let home = try ProfileID("home")
        settings.renames[home] = "Koti"
        settings.renameProfile(home)
        #expect(settings.error == nil)
        #expect(try ConfigStore(paths: paths).load().profile(home)?.brain == BrainConnection(kind: "future", settings: ["path": "/x"]))
        let profile = try #require(app.config.profile(home))
        #expect(!app.engines.isConnected(profile))
        await settings.saveConnection(home)
        #expect(settings.error?.contains("does not include") == true)
        await settings.checkConnection(home)
        guard case .checked(let failed)? = settings.connections[home], case .failed = failed.outcome else {
            Issue.record("expected a failed check")
            return
        }
        var draft = settings.connectionDraft(profile)
        draft.choose("gbrain")
        #expect(draft.settings.isEmpty)
        draft["url"] = "http://127.0.0.1:7534/mcp"
        draft["credentialsFile"] = "/tmp/home.json"
        settings.connectionDrafts[home] = draft
        await settings.saveConnection(home)
        #expect(settings.error == nil)
        #expect(app.config.profile(home)?.brain == BrainConnection(
            kind: "gbrain", settings: ["url": "http://127.0.0.1:7534", "credentialsFile": "/tmp/home.json"]))
        #expect(settings.message == "Saved the gbrain connection of Koti")
    }

    @Test func renamesAndRemovesButNeverTheActiveProfile() throws {
        let harness = Harness(paths: try makeHome(profiles: ["work", "home"]))
        let settings = SettingsModel(app: harness.app())
        let work = try ProfileID("work")
        let home = try ProfileID("home")
        settings.renames[home] = "Koti"
        settings.renameProfile(home)
        #expect(settings.app.config.profile(home)?.name == "Koti")
        settings.removeProfile(work)
        #expect(settings.error?.contains("active") == true)
        settings.removeProfile(home)
        #expect(settings.error == nil)
        #expect(try ConfigStore(paths: harness.paths).load().profiles.map(\.id) == [work])
    }

    @Test func invalidEndpointIsRejectedAndNothingIsSaved() throws {
        let harness = Harness(paths: try makeHome())
        let settings = SettingsModel(app: harness.app())
        settings.draft.stt["baseURL"] = "not a url"
        #expect(settings.hasChanges)
        settings.saveDraft()
        #expect(settings.error?.contains("stt.baseURL") == true)
        #expect(try ConfigStore(paths: harness.paths).load().stt["baseURL"] == nil)

        settings.draft.stt["baseURL"] = "http://127.0.0.1:9000/v1"
        settings.draft.stt["apiKeyFile"] = " "
        settings.draft.llm["model"] = "kuvamalli-2"
        settings.saveDraft()
        #expect(settings.error == nil)
        let saved = try ConfigStore(paths: harness.paths).load()
        #expect(saved.stt.settings == ["baseURL": "http://127.0.0.1:9000/v1"])
        #expect(saved.llm.settings == ["model": "kuvamalli-2"])
        #expect(!settings.hasChanges)
    }

    /// The models are asked for with the settings being typed, before they are saved.
    @Test func discoversTheModelsOfTheSettingsBeingTyped() async throws {
        let harness = Harness(paths: try makeHome())
        let settings = SettingsModel(app: harness.app())
        #expect(settings.modelLists[.chat] == nil)
        settings.draft.llm["baseURL"] = "http://gateway.test/v1"
        await settings.discoverModels(.chat)
        #expect(settings.modelLists[.chat] == .loaded(["gateway.test-a", "gateway.test-b"]))
        #expect(settings.modelLists[.speech] == nil)
        #expect(try ConfigStore(paths: harness.paths).load().llm["baseURL"] == nil)

        settings.draft.stt["baseURL"] = "http://down.test/v1"
        await settings.discoverModels(.speech)
        #expect(settings.modelLists[.speech] == .failed("http://down.test/v1 is not reachable"))
        settings.draft.stt["baseURL"] = "http://nolist.test/v1"
        await settings.discoverModels(.speech)
        #expect(settings.modelLists[.speech] == .unavailable)
    }

    /// A provider this build does not include cannot list models.
    @Test func anUnknownProviderListsNoModels() async throws {
        let harness = Harness(paths: try makeHome())
        let settings = SettingsModel(app: harness.app())
        settings.draft.llm.choose("future-chat")
        await settings.discoverModels(.chat)
        guard case .failed(let message)? = settings.modelLists[.chat] else {
            Issue.record("expected a failure, got \(String(describing: settings.modelLists[.chat]))")
            return
        }
        #expect(message.contains("future-chat"))
    }

    /// The chat provider no longer needs a key file: an empty one is saved as none.
    @Test func theChatKeyFileMayBeEmpty() throws {
        let harness = Harness(paths: try makeHome())
        let settings = SettingsModel(app: harness.app())
        settings.draft.llm["apiKeyFile"] = "/keys/chat"
        settings.saveDraft()
        #expect(try ConfigStore(paths: harness.paths).load().llm["apiKeyFile"] == "/keys/chat")
        settings.draft.llm["apiKeyFile"] = ""
        settings.saveDraft()
        #expect(settings.error == nil)
        #expect(try ConfigStore(paths: harness.paths).load().llm["apiKeyFile"] == nil)
    }

    /// A provider this build does not include keeps its settings when the form is saved.
    @Test func anUnknownProviderIsLeftAsItIs() throws {
        let paths = try makeHome()
        var config = try ConfigStore(paths: paths).load()
        config.llm = ProviderConnection(kind: "future-chat", settings: ["region": "north"])
        try ConfigStore(paths: paths).save(config)
        let harness = Harness(paths: paths)
        let settings = SettingsModel(app: harness.app())
        #expect(settings.draft.llm.kind == "future-chat")
        settings.draft.stt["model"] = "puhe-2"
        settings.saveDraft()
        #expect(settings.error == nil)
        let saved = try ConfigStore(paths: paths).load()
        #expect(saved.llm == ProviderConnection(kind: "future-chat", settings: ["region": "north"]))
        #expect(saved.stt["model"] == "puhe-2")
    }

    @Test func displayNameAndDiarizationSaveImmediately() throws {
        let harness = Harness(paths: try makeHome())
        let settings = SettingsModel(app: harness.app())
        settings.displayName = "  "
        settings.saveDisplayName()
        #expect(settings.error != nil)
        settings.displayName = "Ture"
        #expect(settings.displayNameChanged)
        settings.saveDisplayName()
        settings.setDiarization(false)
        settings.setMatchThreshold(0.7)
        #expect(settings.matchThresholdChoices.contains(0.7))
        #expect(SettingsModel.percentText(0.7) == "70 %")
        #expect(SettingsModel.percentText(0.725) == "72.5 %")
        let saved = try ConfigStore(paths: harness.paths).load()
        #expect(saved.diarization.matchThreshold == 0.7)
        #expect(saved.userDisplayName == "Ture")
        #expect(!saved.diarization.enabled)
    }

    @Test func loginItemIsRegisteredOnlyWhenSwitchedOn() throws {
        let harness = Harness(paths: try makeHome())
        let settings = SettingsModel(app: harness.app())
        #expect(harness.loginItem.calls.isEmpty)
        #expect(!settings.launchAtLogin)
        settings.setLaunchAtLogin(true)
        #expect(harness.loginItem.calls == [true])
        #expect(settings.launchAtLogin)
    }
}

@MainActor
@Suite struct HealthCheckTests {
    /// The endpoint rows are the providers' own checks.
    @Test func reportsTheProvidersChecks() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        var config = try ConfigStore(paths: paths).load()
        let checker = harness.services.health
        let llm = await checker.run(.llm, config: config, paths: paths, microphone: .granted, systemAudio: .none)
        #expect(llm == HealthCheck(id: .llm, title: "LLM gateway", status: .ok, detail: "http://127.0.0.1:11434/v1 answered HTTP 200 in 1 ms"))
        config.stt["baseURL"] = "http://down.example/v1"
        let stt = await checker.run(.speechToText, config: config, paths: paths, microphone: .granted, systemAudio: .none)
        #expect(stt.status == .failed)
        #expect(stt.detail == "http://down.example/v1 is not reachable")
    }

    @Test func anUnknownProviderFails() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        var config = try ConfigStore(paths: paths).load()
        config.llm = ProviderConnection(kind: "future-chat")
        let llm = await harness.services.health.run(.llm, config: config, paths: paths, microphone: .granted, systemAudio: .none)
        #expect(llm.status == .failed)
        #expect(llm.detail.contains("\"future-chat\""))
        // The configuration itself stays valid.
        let row = await harness.services.health.run(.config, config: config, paths: paths, microphone: .granted, systemAudio: .none)
        #expect(row.status == .ok)
    }

    @Test func permissionChecksOnlyReportStatus() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let config = try ConfigStore(paths: paths).load()
        let checker = harness.services.health
        #expect(await checker.run(.microphone, config: config, paths: paths, microphone: .notDetermined, systemAudio: .none).status == .info)
        #expect(await checker.run(.microphone, config: config, paths: paths, microphone: .denied, systemAudio: .none).status == .failed)
        #expect(await checker.run(.systemAudio, config: config, paths: paths, microphone: .granted, systemAudio: .probablyNotPermitted).status == .warning)
        #expect(await checker.run(.memory, config: config, paths: paths, microphone: .granted, systemAudio: .none).status == .info)
        #expect(harness.microphone.requests == 0)
    }

    @Test func healthModelRunsEveryCheck() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let settings = SettingsModel(app: harness.app())
        await settings.runHealthChecks()
        #expect(settings.health.checks.map(\.id) == HealthChecker.CheckID.allCases)
        #expect(!settings.health.checks.contains { $0.status == .running })
        #expect(settings.health.failures == 0)
    }
}

@Suite struct SessionRowTests {
    let directory = URL(fileURLWithPath: "/tmp/x")

    func meta(_ kind: SessionKind = .meeting, title: String = "") throws -> SessionMeta {
        var meta = SessionMeta(
            id: try SessionID("20261120-101500-meeting-abcdef"), profileID: try ProfileID("work"), kind: kind, title: title,
            startedAt: Date(timeIntervalSince1970: 1_795_000_000))
        meta.setTrack(TrackInfo(role: .mic, file: "mic.wav", sampleRate: 16_000, channels: 1, startOffsetSeconds: 0, frames: 16_000 * 125))
        return meta
    }

    func row(_ meta: SessionMeta, recording: SessionID? = nil, position: ProcessingQueue.Position? = nil,
             failure: ProcessingQueue.Failure? = nil, notesTitle: String? = nil) -> SessionRow {
        SessionRow.make(meta: meta, directory: directory, recordingID: recording, position: position, failure: failure,
                        notesTitle: notesTitle, fileExists: { $0 == NotesFile.fileName })
    }

    @Test func statusPrecedence() throws {
        var meta = try meta()
        #expect(row(meta).status == .waiting)
        #expect(row(meta, recording: meta.id).status == .recording)
        #expect(row(meta, position: .queued(ahead: 1)).statusText == "Queued (1 ahead)")
        meta.mark(.transcribed, .failed, error: "STT down")
        #expect(row(meta).status == .failed(stage: .transcribed, message: "STT down"))
        #expect(row(meta).statusText == "Transcription failed")
        for stage in PipelineStage.allCases { meta.mark(stage, .done) }
        #expect(row(meta).status == .done)
        #expect(!row(meta).canRetry)
        #expect(row(meta).hasSummary)
        #expect(!row(meta).hasTranscript)
        meta.mark(.ingested, .blocked, error: "profile work is not connected to a gbrain server")
        #expect(row(meta).status == .notConnected(message: "profile work is not connected to a gbrain server"))
        #expect(row(meta).statusText == "Not sent to the memory engine")
        // The row names the profile's engine when it is given.
        let named = SessionRow.make(
            meta: meta, directory: directory, recordingID: nil, position: nil, failure: nil, notesTitle: nil,
            brainName: "Markdown folder", fileExists: { _ in false })
        #expect(named.statusText == "Not sent to Markdown folder")
        #expect(named.statusDetail(now: Date()) == "Connect this profile to Markdown folder in Settings › Profiles, then retry.")
        #expect(StageText.running(.ingested, brain: "Markdown folder") == "Saving to Markdown folder")
        #expect(StageText.failed(.ingested, brain: "Markdown folder") == "Saving to Markdown folder failed")
        #expect(row(meta).canRetry && !row(meta).isFailed)
    }

    @Test func titleFallsBackToNotesThenKind() throws {
        #expect(row(try meta(title: "Oma")).title == "Oma")
        #expect(row(try meta(), notesTitle: "Mallin otsikko").title == "Mallin otsikko")
        #expect(row(try meta()).title.hasPrefix("Meeting at "))
        #expect(row(try meta(.slackThread)).title == "Saved thread")
        #expect(row(try meta(.slackThread)).duration == nil)
        #expect(row(try meta()).duration == 125)
    }

    @Test func formatting() {
        #expect(Formatting.duration(45) == "45 s")
        #expect(Formatting.duration(32 * 60 + 10) == "32 min")
        #expect(Formatting.duration(3900) == "1 h 05 min")
        #expect(Formatting.clock(247) == "4:07")
        #expect(Formatting.clock(3729) == "1:02:09")
        #expect(Formatting.count(1240, "word") == "1 240 words")
        #expect(Formatting.count(1, "word") == "1 word")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Helsinki") ?? .current
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        #expect(Formatting.day(now, now: now, calendar: calendar).hasPrefix("Today "))
        #expect(Formatting.day(now.addingTimeInterval(-86_400), now: now, calendar: calendar).hasPrefix("Yesterday "))
        #expect(LevelMeter.fill(1) == 1)
        #expect(LevelMeter.fill(0) == 0)
        #expect(abs(LevelMeter.fill(0.001) - 0) < 0.01)
    }
}

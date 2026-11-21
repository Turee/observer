import Foundation
import ObserverCore
import Testing

@testable import ObserverUI

@MainActor
@Suite struct SessionDeletionTests {
    func recorded(_ store: SessionStore, profile: ProfileID, title: String = "") throws -> SessionMeta {
        var meta = try store.create(profile: profile, kind: .meeting, title: title)
        meta.mark(.recorded, .done)
        try store.update(meta)
        return meta
    }

    func row(_ app: AppModel, _ id: SessionID) throws -> SessionRow {
        try #require(app.sessions.first { $0.id == id })
    }

    @Test func deletingASessionTakesItOffTheListTheDiskAndItsFailure() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        let store = SessionStore(paths: harness.paths)
        let profile = app.config.activeProfileID
        let kept = try recorded(store, profile: profile, title: "team daily")
        let failed = try recorded(store, profile: profile, title: "testing")
        harness.processor.fail(failed.id)
        app.queue.enqueue(ProcessingJob(profile: profile, session: kept.id))
        app.queue.enqueue(ProcessingJob(profile: profile, session: failed.id))
        await app.queue.waitUntilIdle()
        #expect(app.menuBarState == .attention)
        let target = try row(app, failed.id)
        #expect(target.canDelete)

        // The menu only asks; the row confirms.
        app.rowRequest = .init(session: failed.id, action: .deleteSession)
        await app.delete(target)

        #expect(app.rowRequest == nil)
        #expect(app.sessions.map(\.id) == [kept.id])
        #expect(!FileManager.default.fileExists(atPath: store.directory(for: failed).path))
        #expect(FileManager.default.fileExists(atPath: store.directory(for: kept).path))
        #expect(app.queue.failures.isEmpty)
        #expect(app.menuBarState == .idle)
        #expect(app.deleted == [failed.id])
        #expect(app.deleting.isEmpty)
        #expect(app.notice == nil)
        // Nothing queues it again.
        app.queue.enqueue(ProcessingJob(profile: profile, session: failed.id))
        #expect(!app.queue.isBusy)
    }

    @Test func aQueuedSessionLeavesTheQueueAndARunningOneIsRefused() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        let store = SessionStore(paths: harness.paths)
        let profile = app.config.activeProfileID
        let ids = try (0..<3).map { _ in try recorded(store, profile: profile).id }
        for id in ids { app.queue.enqueue(ProcessingJob(profile: profile, session: id)) }
        // Let the worker take the first job.
        while app.queue.current == nil { await Task.yield() }
        #expect(!(try row(app, ids[0])).canDelete)

        await app.delete(try row(app, ids[0]))
        #expect(app.notice?.kind == .warning)
        #expect(FileManager.default.fileExists(atPath: store.directory(profile: profile, id: ids[0]).path))

        await app.delete(try row(app, ids[2]))
        #expect(!FileManager.default.fileExists(atPath: store.directory(profile: profile, id: ids[2]).path))
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [ids[0], ids[1]])
        #expect(app.queue.failures.isEmpty)
        #expect(Set(app.sessions.map(\.id)) == [ids[0], ids[1]])
    }

    @Test func aRecordingCannotBeDeleted() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        await app.recording.start()
        let id = try #require(app.recording.sessionID)
        app.reloadSessions()
        let recording = try row(app, id)
        #expect(recording.status == .recording)
        #expect(!recording.canDelete)

        await app.delete(recording)
        #expect(app.sessions.map(\.id) == [id])
        app.recording.stop()
        await app.queue.waitUntilIdle()
    }

    @Test func aFailedDeletionKeepsTheSessionAndSaysWhy() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        var services = harness.services
        services.discard = { _ in throw ObserverError.io("the Trash is not available") }
        let app = AppModel(paths: paths, services: services, autoTick: false)
        let store = SessionStore(paths: paths)
        let meta = try recorded(store, profile: app.config.activeProfileID, title: "testing")
        app.reloadSessions()

        await app.delete(try row(app, meta.id))

        #expect(app.sessions.map(\.id) == [meta.id])
        #expect(app.notice?.kind == .error)
        #expect(app.notice?.text.contains("the Trash is not available") == true)
        #expect(app.deleted.isEmpty)
        // It can be processed again.
        app.retry(try row(app, meta.id))
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [meta.id])
    }

    @Test func theRowDeletesTheReviewChat() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let meta = try makeReviewedMeeting(paths: paths, reviewedAt: harness.clock.now, summarised: true)
        let directory = SessionStore(paths: paths).directory(for: meta)
        let app = harness.app()
        app.launch()
        #expect(!(try row(app, meta.id)).hasConversation)

        try Data("{}".utf8).write(to: directory.appending(path: ReviewFiles.chatFileName))
        app.reloadSessions()
        let target = try row(app, meta.id)
        #expect(target.hasConversation)
        app.rowRequest = .init(session: meta.id, action: .deleteChat)
        await app.deleteChat(target)

        #expect(app.rowRequest == nil)
        #expect(harness.reviewChat.deletes == 1)
        #expect(app.notice == nil)
        // The session and its review stay.
        #expect(app.sessions.map(\.id) == [meta.id])
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: SessionReview.fileName).path))
    }
}

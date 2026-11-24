import Foundation
import ObserverTestSupport
import Synchronization
import Testing

@testable import ObserverCore

@Suite struct SessionRemovalTests {
    let work = try! ProfileID("work")

    func recorded(_ store: SessionStore, title: String = "") throws -> SessionMeta {
        var meta = try store.create(profile: work, kind: .meeting, title: title)
        meta.mark(.recorded, .done)
        try store.update(meta)
        try Data("audio".utf8).write(to: store.directory(for: meta).appending(path: "mic.wav"))
        return meta
    }

    @Test func removesTheSessionFolderAndNothingElse() async throws {
        let root = TempRoot()
        let store = SessionStore(paths: root.paths)
        let gone = try recorded(store, title: "testing")
        let kept = try recorded(store, title: "team daily")
        let discarded = Mutex<[URL]>([])
        let removal = SessionRemoval(paths: root.paths) { url in
            discarded.withLock { $0.append(url) }
            try SessionRemoval.erase(url)
        }

        let meta = try await removal.remove(profile: work, session: gone.id)

        #expect(meta.title == "testing")
        #expect(discarded.withLock { $0 }.map(\.lastPathComponent) == [gone.id.rawValue])
        #expect(!FileManager.default.fileExists(atPath: store.directory(for: gone).path))
        #expect(try store.list(profile: work).map(\.id) == [kept.id])
        #expect(FileManager.default.fileExists(atPath: store.directory(for: kept).appending(path: "mic.wav").path))
    }

    @Test func refusesARecordingInProgressAndAMissingSession() async throws {
        let root = TempRoot()
        let store = SessionStore(paths: root.paths)
        var recording = try store.create(profile: work, kind: .meeting)
        recording.mark(.recorded, .running)
        try store.update(recording)
        let removal = SessionRemoval(paths: root.paths, discard: SessionRemoval.erase)

        await #expect(throws: ObserverError.self) { try await removal.remove(profile: work, session: recording.id) }
        #expect(FileManager.default.fileExists(atPath: store.directory(for: recording).path))

        let other = try recorded(store)
        try await removal.remove(profile: work, session: other.id)
        do {
            try await removal.remove(profile: work, session: other.id)
            Issue.record("a deleted session was deleted again")
        } catch ObserverError.notFound {
        }
        // A session of another profile is not found under this one.
        let home = try! ProfileID("home")
        do {
            try await removal.remove(profile: home, session: recording.id)
            Issue.record("deleted a session through another profile")
        } catch ObserverError.notFound {
        }
    }

    @Test func waitsForARunThatHoldsThePipeline() async throws {
        let root = TempRoot()
        let paths = root.paths
        let store = SessionStore(paths: paths)
        let meta = try recorded(store)
        let log = Mutex<[String]>([])

        // A run on some session holds the pipeline.
        let run = Task {
            try await Pipeline.exclusively(paths: paths) {
                log.withLock { $0.append("run started") }
                try await Task.sleep(for: .milliseconds(150))
                log.withLock { $0.append("run finished") }
            }
        }
        while log.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(5)) }
        let removal = SessionRemoval(paths: paths) { url in
            log.withLock { $0.append("discarded") }
            try SessionRemoval.erase(url)
        }
        try await removal.remove(profile: work, session: meta.id)
        try await run.value

        #expect(log.withLock { $0 } == ["run started", "run finished", "discarded"])
        #expect(!FileManager.default.fileExists(atPath: store.directory(for: meta).path))
    }
}

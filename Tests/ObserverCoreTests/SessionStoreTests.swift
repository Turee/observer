import Foundation
import ObserverTestSupport
import Testing

@testable import ObserverCore

@Suite struct SessionStoreTests {
    let work = try! ProfileID("work")
    let home = try! ProfileID("home")

    @Test func sessionIDFormat() throws {
        var components = DateComponents()
        (components.year, components.month, components.day) = (2026, 11, 19)
        (components.hour, components.minute, components.second) = (9, 5, 7)
        let date = Calendar(identifier: .gregorian).date(from: components)!
        let id = SessionID.make(startedAt: date, kind: .slackThread, shortID: "ab12cd")
        #expect(id.rawValue == "20261119-090507-slackThread-ab12cd")
        let random = SessionID.make(startedAt: date, kind: .meeting)
        #expect(random.rawValue.wholeMatch(of: /20261119-090507-meeting-[0-9a-f]{6}/) != nil)
        #expect(SessionID(rawValue: "../x") == nil)
        #expect(SessionID(rawValue: "a/b") == nil)
    }

    @Test func createLoadUpdateList() throws {
        let root = TempRoot()
        let store = SessionStore(paths: root.paths)
        let start = Date(timeIntervalSince1970: 1_800_000_000.25)
        var meta = try store.create(profile: work, kind: .meeting, title: "Standup", startedAt: start)
        #expect(store.directory(for: meta).path.hasPrefix(root.paths.sessionsDirectory(work).path + "/"))
        #expect(FileManager.default.fileExists(atPath: store.directory(for: meta).appending(path: "meta.json").path))

        let loaded = try store.load(profile: work, id: meta.id)
        #expect(loaded == meta)
        #expect(loaded.startedAt == start)  // fractional seconds survive
        #expect(loaded.status.recorded.state == .pending)

        meta.mark(.recorded, .done)
        meta.endedAt = start.addingTimeInterval(60)
        meta.setTrack(TrackInfo(role: .mic, file: "mic.wav", sampleRate: 16_000, channels: 1, startOffsetSeconds: 0.12, frames: 960_000))
        meta.setTrack(TrackInfo(role: .system, file: "system.wav", sampleRate: 16_000, channels: 1, startOffsetSeconds: 0.3, frames: 950_000))
        try store.update(meta)
        #expect(try store.load(profile: work, id: meta.id) == meta)

        let updated = try store.update(profile: work, id: meta.id) { $0.mark(.transcribed, .failed, error: "boom") }
        #expect(updated.status.transcribed.error == "boom")
        #expect(try store.load(profile: work, id: meta.id).status.transcribed.state == .failed)

        let second = try store.create(profile: work, kind: .note, startedAt: start.addingTimeInterval(10))
        _ = try store.create(profile: home, kind: .note)
        #expect(try store.list(profile: work).map(\.id) == [meta.id, second.id])
        #expect(try store.list(profile: home).count == 1)
        #expect(try store.list(profile: ProfileID("empty")).isEmpty)

        // Only meta.json remains in the session directory: atomic writes left no temp files.
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory(for: meta).path) == ["meta.json"])
    }

    @Test func idCollisionIsAvoided() throws {
        let root = TempRoot()
        let store = SessionStore(paths: root.paths)
        let start = Date()
        let ids = try (0..<20).map { _ in try store.create(profile: work, kind: .meeting, startedAt: start).id }
        #expect(Set(ids).count == 20)
    }

    @Test func profilesAreIsolated() throws {
        let root = TempRoot()
        let store = SessionStore(paths: root.paths)
        var meta = try store.create(profile: work, kind: .meeting)

        // The same session id does not exist in another profile.
        #expect(throws: ObserverError.self) { try store.load(profile: home, id: meta.id) }

        // Re-homing a session through update is refused, nothing is written under "home".
        meta.profileID = home
        #expect(throws: ObserverError.self) { try store.update(meta) }
        #expect(!FileManager.default.fileExists(atPath: root.paths.profileDirectory(home).path))
        #expect(throws: ObserverError.self) {
            try store.update(profile: work, id: meta.id) { $0.profileID = self.home }
        }

        // A meta.json copied into another profile's directory is rejected on load.
        meta.profileID = work
        let foreign = root.paths.sessionDirectory(profile: home, session: meta.id)
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: store.directory(for: meta).appending(path: "meta.json"), to: foreign.appending(path: "meta.json"))
        #expect(throws: ObserverError.isolationViolation("\(foreign.appending(path: "meta.json").path) claims profile work but lives under profile home")) {
            try store.load(profile: home, id: meta.id)
        }
        let listing = try store.listWithErrors(profile: home)
        #expect(listing.sessions.isEmpty)
        #expect(listing.errors.count == 1)

        // Track files cannot point outside the session directory.
        var escaping = try store.load(profile: work, id: meta.id)
        escaping.setTrack(TrackInfo(role: .mic, file: "../../home/x.wav", sampleRate: 16_000, channels: 1, startOffsetSeconds: 0, frames: 0))
        #expect(throws: ObserverError.self) { try store.update(escaping) }
    }

    @Test func tolerantMetaDecoding() throws {
        let json = """
            {"id": "20260101-000000-meeting-abcdef", "profileID": "work", "startedAt": "2026-01-01T00:00:00Z",
             "kind": "someFutureKind", "extra": 1, "status": {"recorded": {"state": "done"}}}
            """
        let meta = try SessionMeta.decode(Data(json.utf8))
        #expect(meta.kind == .meeting)
        #expect(meta.status.recorded.state == .done)
        #expect(meta.status.ingested.state == .pending)
        #expect(meta.tracks.isEmpty)
        #expect(throws: (any Error).self) { try SessionMeta.decode(Data(#"{"id": "x"}"#.utf8)) }
    }
}

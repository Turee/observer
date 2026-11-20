import Foundation

/// Creates, updates, loads and lists sessions under `<root>/profiles/<profileID>/sessions/`.
///
/// Profile isolation: every path is derived from the session's own `profileID`
/// and validated ``SessionID``. Updates refuse to change a session's profile or id,
/// loads refuse a `meta.json` whose identity does not match its directory, and
/// track files must be plain file names inside the session directory.
public struct SessionStore: Sendable {
    public static let metaFileName = "meta.json"

    public let paths: ObserverPaths

    public init(paths: ObserverPaths) { self.paths = paths }

    public func directory(profile: ProfileID, id: SessionID) -> URL {
        paths.sessionDirectory(profile: profile, session: id)
    }

    public func directory(for meta: SessionMeta) -> URL { directory(profile: meta.profileID, id: meta.id) }

    /// Creates the session directory and its initial `meta.json`.
    public func create(
        profile: ProfileID, kind: SessionKind, title: String = "", startedAt: Date = Date()
    ) throws -> SessionMeta {
        let startedAt = startedAt.roundedToMilliseconds
        var id = SessionID.make(startedAt: startedAt, kind: kind)
        var url = directory(profile: profile, id: id)
        try FileManager.default.createDirectory(at: paths.sessionsDirectory(profile), withIntermediateDirectories: true)
        // mkdir fails when the directory exists, which also guards against id collisions.
        var attempts = 0
        while mkdir(url.path, 0o755) != 0 {
            guard errno == EEXIST, attempts < 10 else {
                throw ObserverError.io("cannot create \(url.path): \(errnoString())")
            }
            attempts += 1
            id = SessionID.make(startedAt: startedAt, kind: kind)
            url = directory(profile: profile, id: id)
        }
        let meta = SessionMeta(id: id, profileID: profile, kind: kind, title: title, startedAt: startedAt)
        try write(meta)
        return meta
    }

    /// Replaces `meta.json` of an existing session atomically.
    public func update(_ meta: SessionMeta) throws {
        let url = directory(for: meta)
        guard FileManager.default.fileExists(atPath: url.appending(path: Self.metaFileName).path) else {
            throw ObserverError.notFound("session \(meta.id) does not exist in profile \(meta.profileID)")
        }
        let current = try load(profile: meta.profileID, id: meta.id)
        guard current.profileID == meta.profileID, current.id == meta.id else {
            throw ObserverError.isolationViolation("session \(meta.id) cannot change its identity")
        }
        try write(meta)
    }

    /// Loads, mutates and writes a session in one step; returns the written value.
    @discardableResult
    public func update(
        profile: ProfileID, id: SessionID, _ mutate: (inout SessionMeta) throws -> Void
    ) throws -> SessionMeta {
        var meta = try load(profile: profile, id: id)
        try mutate(&meta)
        guard meta.profileID == profile, meta.id == id else {
            throw ObserverError.isolationViolation("session \(id) cannot move to profile \(meta.profileID) or id \(meta.id)")
        }
        try write(meta)
        return meta
    }

    public func load(profile: ProfileID, id: SessionID) throws -> SessionMeta {
        let url = directory(profile: profile, id: id).appending(path: Self.metaFileName)
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw ObserverError.notFound("session \(id) not found in profile \(profile)")
        }
        let meta = try SessionMeta.decode(data)
        guard meta.profileID == profile else {
            throw ObserverError.isolationViolation(
                "\(url.path) claims profile \(meta.profileID) but lives under profile \(profile)")
        }
        guard meta.id == id else {
            throw ObserverError.isolationViolation("\(url.path) claims id \(meta.id)")
        }
        return meta
    }

    /// Lists a profile's sessions, oldest first. Unreadable entries are skipped.
    public func list(profile: ProfileID) throws -> [SessionMeta] {
        try listWithErrors(profile: profile).sessions
    }

    public func listWithErrors(profile: ProfileID) throws -> (sessions: [SessionMeta], errors: [String]) {
        let directory = paths.sessionsDirectory(profile)
        guard FileManager.default.fileExists(atPath: directory.path) else { return ([], []) }
        var sessions: [SessionMeta] = []
        var errors: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() {
            guard let id = SessionID(rawValue: name) else { continue }
            do {
                sessions.append(try load(profile: profile, id: id))
            } catch {
                errors.append("\(name): \(error)")
            }
        }
        sessions.sort { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
        return (sessions, errors)
    }

    private func write(_ meta: SessionMeta) throws {
        for track in meta.tracks {
            guard !track.file.isEmpty, !track.file.contains("/"), track.file != "..", track.file != "." else {
                throw ObserverError.isolationViolation("track file \"\(track.file)\" must be a file name in the session directory")
            }
        }
        try writeAtomically(try meta.encoded(), to: directory(for: meta).appending(path: Self.metaFileName))
    }
}

import Foundation

/// Every on-disk location Observer uses, derived from one root directory.
///
/// The root is `~/Library/Application Support/Observer/` unless the environment
/// variable `OBSERVER_HOME` names another directory. Per-profile paths are only
/// reachable through a validated ``ProfileID``, so a profile's data can never be
/// addressed outside `<root>/profiles/<id>/`.
public struct ObserverPaths: Sendable, Equatable {
    public static let environmentKey = "OBSERVER_HOME"

    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    /// Resolves the root from `OBSERVER_HOME`, falling back to Application Support.
    public static func fromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ObserverPaths {
        if let override = environment[environmentKey], !override.isEmpty {
            return ObserverPaths(root: URL(fileURLWithPath: expandTilde(override), isDirectory: true))
        }
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Observer", directoryHint: .isDirectory)
        return ObserverPaths(root: support)
    }

    public var configFile: URL { root.appending(path: "config.json", directoryHint: .notDirectory) }
    public var profilesDirectory: URL { root.appending(path: "profiles", directoryHint: .isDirectory) }

    public func profileDirectory(_ id: ProfileID) -> URL {
        profilesDirectory.appending(path: id.rawValue, directoryHint: .isDirectory)
    }

    /// Model files shared by every profile (they hold no user data): `<root>/models`.
    public var modelsDirectory: URL { root.appending(path: "models", directoryHint: .isDirectory) }

    /// A profile's voice prints: `<root>/profiles/<id>/voiceprints`. Voice prints
    /// are user data and are never read or written for another profile.
    public func voicePrintsDirectory(_ id: ProfileID) -> URL {
        profileDirectory(id).appending(path: "voiceprints", directoryHint: .isDirectory)
    }

    /// A profile's term glossary (corrections of misrecognised words):
    /// `<root>/profiles/<id>/glossary.json`. Never read for another profile.
    public func glossaryFile(_ id: ProfileID) -> URL {
        profileDirectory(id).appending(path: TermGlossary.fileName, directoryHint: .notDirectory)
    }

    public func sessionsDirectory(_ id: ProfileID) -> URL {
        profileDirectory(id).appending(path: "sessions", directoryHint: .isDirectory)
    }

    public func sessionDirectory(profile: ProfileID, session: SessionID) -> URL {
        sessionsDirectory(profile).appending(path: session.rawValue, directoryHint: .isDirectory)
    }
}

/// Expands a leading `~` or `~/` to the current user's home directory.
public func expandTilde(_ value: String) -> String {
    if value == "~" { return FileManager.default.homeDirectoryForCurrentUser.path }
    if value.hasPrefix("~/") {
        return FileManager.default.homeDirectoryForCurrentUser
            .appending(path: String(value.dropFirst(2))).path
    }
    return value
}

/// The path with `~` expanded, `.`/`..` removed and symlinks in its existing
/// part resolved with `realpath` (so `/tmp/x` becomes `/private/tmp/x`); the
/// part that does not exist yet is appended unchanged.
public func resolvingExistingSymlinks(_ path: String) -> String {
    var existing = URL(fileURLWithPath: expandTilde(path)).standardizedFileURL
    var missing: [String] = []
    while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
        missing.insert(existing.lastPathComponent, at: 0)
        existing = existing.deletingLastPathComponent()
    }
    guard let resolved = realpath(existing.path, nil) else { return existing.path }
    defer { free(resolved) }
    return missing.reduce(URL(fileURLWithPath: String(cString: resolved))) { $0.appending(path: $1) }.path
}

/// A key for deciding whether two paths name the same place: symlinks resolved
/// (``resolvingExistingSymlinks(_:)``) and letter case folded, because the
/// default APFS volume is case-insensitive. On a case-sensitive volume this can
/// call two distinct directories the same, which only errs on the safe side.
public func pathIdentityKey(_ path: String) -> String {
    resolvingExistingSymlinks(path).precomposedStringWithCanonicalMapping.lowercased()
}

/// Writes data atomically: a temporary file in the same directory is written,
/// flushed to disk and renamed over the destination, so readers see either the
/// old or the new content and never a torn file.
public func writeAtomically(_ data: Data, to url: URL) throws {
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let temporary = directory.appending(
        path: ".\(url.lastPathComponent).tmp-\(UUID().uuidString)", directoryHint: .notDirectory)
    let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
    guard fd >= 0 else { throw ObserverError.io("cannot create \(temporary.path): \(errnoString())") }
    var ok = false
    defer {
        close(fd)
        if !ok { unlink(temporary.path) }
    }
    try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < raw.count {
            let written = write(fd, base + offset, raw.count - offset)
            if written < 0 {
                if errno == EINTR { continue }
                throw ObserverError.io("cannot write \(temporary.path): \(errnoString())")
            }
            offset += written
        }
    }
    guard fsync(fd) == 0 else { throw ObserverError.io("fsync \(temporary.path): \(errnoString())") }
    guard rename(temporary.path, url.path) == 0 else {
        throw ObserverError.io("cannot rename to \(url.path): \(errnoString())")
    }
    ok = true
}

func errnoString() -> String { String(cString: strerror(errno)) }

public enum ObserverError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case invalidProfileID(String)
    case invalidSessionID(String)
    case invalidValue(String)
    case notFound(String)
    case isolationViolation(String)
    case io(String)

    public var description: String {
        switch self {
        case .invalidProfileID(let value):
            "invalid profile id \"\(value)\": use lowercase letters, digits and hyphens"
        case .invalidSessionID(let value): "invalid session id \"\(value)\""
        case .invalidValue(let message): message
        case .notFound(let message): message
        case .isolationViolation(let message): "profile isolation violation: \(message)"
        case .io(let message): message
        }
    }

    public var errorDescription: String? { description }
}

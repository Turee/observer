import CryptoKit
import Foundation

/// Runs the gbrain CLI for one profile with full isolation.
///
/// Every call starts gbrain from an empty environment holding only
/// ``environment(includeKey:)``'s whitelist, with the profile's gbrain home as
/// working directory (gbrain loads `.env` from the working directory and walks
/// up from it looking for `.gbrain-source`). `GBRAIN_HOME` is the *parent* of
/// the `.gbrain` data directory. The provider key is read from the key file at
/// spawn time and handed over only in the child's environment
/// (`OLLAMA_API_KEY`); it is never written to disk or logged.
///
/// Calls for the same gbrain home are serialised: within the process by an
/// async lock, and across Observer processes by an `flock` on
/// `<observer root>/locks/gbrain-<hash>.lock` (PGLite admits one holder at a time).
public struct GbrainClient: Sendable {
    public let profile: Profile
    public let llm: LLMConfig
    public let executable: URL
    private let lockFile: URL

    /// Variables gbrain may receive; nothing else ever reaches the child process.
    public static let allowedEnvironmentKeys: Set<String> = [
        "HOME", "PATH", "TMPDIR", "LANG", "GBRAIN_HOME", "GBRAIN_COORDINATION_HOME", "GBRAIN_SKIP_STARTUP_HOOKS",
        "GBRAIN_SELF_UPGRADE_MODE", "GBRAIN_NO_AUTOPILOT_INSTALL", "OLLAMA_BASE_URL", "OLLAMA_API_KEY",
    ]

    /// - Parameters:
    ///   - managed: whether Observer manages this brain; only then is
    ///     `GBRAIN_COORDINATION_HOME` set to `<gbrainHome>/coordination` (an
    ///     unmanaged brain, possibly `~/.gbrain` with `GBRAIN_HOME=$HOME`, keeps gbrain's default).
    public init(profile: Profile, config: ObserverConfig, paths: ObserverPaths, executable: URL? = nil) throws {
        self.profile = profile
        self.llm = config.llm
        guard let resolved = executable ?? Self.findExecutable(configured: config.gbrainPath) else {
            throw ObserverError.notFound(
                "gbrain executable not found (set it with `observer config set gbrainPath <path>`)")
        }
        self.executable = resolved
        let digest = SHA256.hash(data: Data(Self.standardHome(profile.gbrainHome).utf8))
        let hash = digest.map { String(format: "%02x", $0) }.joined().prefix(16)
        lockFile = paths.root.appending(path: "locks/gbrain-\(hash).lock")
    }

    /// The profile's gbrain home as a URL (validated: absolute, no `..`).
    public var home: URL { URL(fileURLWithPath: Self.standardHome(profile.gbrainHome), isDirectory: true) }

    /// The canonical form of a gbrain home: symlinks in its existing part resolved
    /// with `realpath` (so `/tmp/x` becomes `/private/tmp/x`, the form gbrain itself
    /// records), the missing rest appended. gbrain refuses a brain whose recorded
    /// paths disagree, so every call must use the same spelling.
    static func standardHome(_ path: String) -> String { resolvingExistingSymlinks(path) }

    /// The child environment. With `includeKey` false the key is left out (for
    /// display and tests). With `managed` false (a brain Observer did not
    /// create) `OLLAMA_BASE_URL` is set only when the profile has its own
    /// `providerBaseURL`, and `GBRAIN_COORDINATION_HOME` is not set.
    public func environment(includeKey: Bool = true, managed: Bool = true) throws -> [String: String] {
        let raw = expandTilde(profile.gbrainHome)
        guard raw.hasPrefix("/"), !raw.split(separator: "/").contains("..") else {
            throw ObserverError.invalidValue("gbrainHome must be an absolute path without '..': \(profile.gbrainHome)")
        }
        let homeDirectory = Self.userHome()
        var searchPath = [executable.deletingLastPathComponent().path, "\(homeDirectory)/.bun/bin"]
        searchPath += ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        searchPath = searchPath.filter { seen.insert($0).inserted }
        var environment: [String: String] = [
            "HOME": homeDirectory,
            "PATH": searchPath.joined(separator: ":"),
            "TMPDIR": Self.userTemporaryDirectory(),
            "LANG": "en_US.UTF-8",
            "GBRAIN_HOME": home.path,
            "GBRAIN_SKIP_STARTUP_HOOKS": "1",
            "GBRAIN_SELF_UPGRADE_MODE": "off",
            "GBRAIN_NO_AUTOPILOT_INSTALL": "1",
        ]
        // A brain Observer did not create keeps its own provider setting unless
        // the profile names one: the raw gateway would give an existing brain
        // vectors of the wrong dimension.
        if managed || profile.providerBaseURL != nil {
            environment["OLLAMA_BASE_URL"] = profile.resolvedProviderBaseURL(llm: llm)
        }
        if managed {
            environment["GBRAIN_COORDINATION_HOME"] = home.appending(path: "coordination").path
        }
        if includeKey {
            environment["OLLAMA_API_KEY"] = try KeyFile.read(profile.resolvedProviderAPIKeyFile(llm: llm))
        }
        return environment
    }

    /// Runs `gbrain <arguments>` (see the type documentation for isolation and serialisation).
    public func run(
        _ arguments: [String], stdin: Data? = nil, timeout: TimeInterval = 600, managed: Bool = true
    ) async throws -> GbrainResult {
        let environment = try environment(includeKey: true, managed: managed)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let lock = KeyedLocks.shared.lock(for: home.path)
        let lockFile = lockFile
        let executable = executable
        let home = home
        return try await lock.withLock {
            let fileLock = try await FileLock.acquire(at: lockFile)
            defer { fileLock.release() }
            let output = try await ProcessRunner.run(
                executable: executable, arguments: arguments, environment: environment, workingDirectory: home,
                stdin: stdin, timeout: timeout)
            return GbrainResult(arguments: arguments, output: output)
        }
    }

    /// Like ``run(_:stdin:timeout:managed:)`` but throws ``GbrainError`` unless gbrain exits 0.
    public func runChecked(
        _ arguments: [String], stdin: Data? = nil, timeout: TimeInterval = 600, managed: Bool = true
    ) async throws -> GbrainResult {
        let result = try await run(arguments, stdin: stdin, timeout: timeout, managed: managed)
        guard result.output.exitCode == 0, !result.output.timedOut else { throw GbrainError(result: result) }
        return result
    }

    /// The configured path, or the first `gbrain` on PATH, in ~/.bun/bin, ~/.local/bin or Homebrew.
    public static func findExecutable(configured: String?) -> URL? {
        if let configured {
            let path = expandTilde(configured)
            return FileManager.default.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        let home = userHome()
        var directories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        directories += ["\(home)/.bun/bin", "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        for directory in directories where directory.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: directory).appending(path: "gbrain")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// The user's real home directory (from the password database, not `$HOME`).
    static func userHome() -> String {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return String(cString: directory)
        }
        return NSHomeDirectory()
    }

    /// The per-user temporary directory (`/var/folders/.../T/`), independent of `$TMPDIR`.
    static func userTemporaryDirectory() -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard length > 0 else { return NSTemporaryDirectory() }
        return String(decoding: buffer.prefix(length - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// The output of one gbrain run.
public struct GbrainResult: Sendable {
    public var arguments: [String]
    public var output: ProcessOutput

    /// stdout parsed as JSON: the whole output, or else the last line that parses
    /// (some commands print log lines before the JSON document).
    public func json() -> Any? {
        let data = output.stdout
        if let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) { return value }
        let text = output.stdoutText
        if let start = text.firstIndex(where: { $0 == "{" || $0 == "[" }),
            let value = try? JSONSerialization.jsonObject(with: Data(text[start...].utf8))
        {
            return value
        }
        for line in text.split(separator: "\n").reversed() {
            if let value = try? JSONSerialization.jsonObject(with: Data(line.utf8)) { return value }
        }
        return nil
    }

    public func jsonObject() -> [String: Any]? { json() as? [String: Any] }
}

/// gbrain exited with an error or timed out.
public struct GbrainError: Error, CustomStringConvertible, LocalizedError {
    public var result: GbrainResult

    public var description: String {
        let command = "gbrain \(result.arguments.prefix(3).joined(separator: " "))"
        if result.output.timedOut { return "\(command) timed out after \(Int(result.output.wallSeconds)) s" }
        var detail = ""
        if let object = result.jsonObject(), let error = object["error"] {
            if let error = error as? [String: Any] {
                detail = [error["code"], error["message"], error["reason"]].compactMap { $0.map { "\($0)" } }
                    .joined(separator: ": ")
            } else {
                detail = "\(error)"
            }
        }
        if detail.isEmpty {
            detail = String(result.output.stderrText.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))
        }
        return "\(command) failed with exit code \(result.output.exitCode): \(detail)"
    }

    public var errorDescription: String? { description }
}

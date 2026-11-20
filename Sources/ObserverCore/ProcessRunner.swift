import Foundation
import Synchronization

/// The captured result of a child process.
public struct ProcessOutput: Sendable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    public var wallSeconds: Double
    /// True when the process was stopped because it exceeded its timeout.
    public var timedOut: Bool

    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

/// Runs a child process with an exact environment and working directory.
enum ProcessRunner {
    /// Runs `executable` with `arguments`, giving it exactly `environment` (nothing
    /// is inherited), `workingDirectory` as its current directory and `stdin` as
    /// its standard input (empty when nil). The child runs in its own process
    /// group with no inherited file descriptors besides stdin/stdout/stderr and
    /// with default signal handling.
    /// After `timeout` seconds the group gets SIGTERM, and SIGKILL five seconds
    /// later. Blocks a dispatch thread, not the caller's task.
    static func run(
        executable: URL, arguments: [String], environment: [String: String], workingDirectory: URL,
        stdin: Data?, timeout: TimeInterval, onStart: @escaping @Sendable (pid_t) -> Void = { _ in }
    ) async throws -> ProcessOutput {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    with: Result {
                        try runBlocking(
                            executable: executable, arguments: arguments, environment: environment,
                            workingDirectory: workingDirectory, stdin: stdin, timeout: timeout, onStart: onStart)
                    })
            }
        }
    }

    private static func runBlocking(
        executable: URL, arguments: [String], environment: [String: String], workingDirectory: URL,
        stdin: Data?, timeout: TimeInterval, onStart: @Sendable (pid_t) -> Void
    ) throws -> ProcessOutput {
        var inputPipe: [Int32] = [-1, -1]
        var outputPipe: [Int32] = [-1, -1]
        var errorPipe: [Int32] = [-1, -1]
        guard pipe(&inputPipe) == 0, pipe(&outputPipe) == 0, pipe(&errorPipe) == 0 else {
            throw ObserverError.io("cannot create pipes: \(errnoString())")
        }
        let parentEnds = [inputPipe[1], outputPipe[0], errorPipe[0]]
        let childEnds = [inputPipe[0], outputPipe[1], errorPipe[1]]

        var actions = posix_spawn_file_actions_t(nil as OpaquePointer?)
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, inputPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, outputPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errorPipe[1], 2)
        posix_spawn_file_actions_addchdir(&actions, workingDirectory.path)

        var attributes = posix_spawnattr_t(nil as OpaquePointer?)
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Own process group, so a timeout stops the whole tree; close every other descriptor.
        // Default signal handling and an empty mask: Observer ignores SIGPIPE and
        // (in the app) SIGTERM, and a child would otherwise inherit that and
        // ignore the SIGTERM sent on timeout or quit.
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attributes, &emptyMask)

        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        let started = Date()
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
        childEnds.forEach { close($0) }
        guard status == 0 else {
            parentEnds.forEach { close($0) }
            throw ObserverError.io("cannot start \(executable.path): \(String(cString: strerror(status)))")
        }

        let childPID = pid
        ChildProcesses.register(childPID)
        defer { ChildProcesses.unregister(childPID) }
        onStart(childPID)
        let group = DispatchGroup()
        let stdoutData = Mutex(Data())
        let stderrData = Mutex(Data())
        let outputHandle = FileHandle(fileDescriptor: outputPipe[0], closeOnDealloc: true)
        let errorHandle = FileHandle(fileDescriptor: errorPipe[0], closeOnDealloc: true)
        let inputHandle = FileHandle(fileDescriptor: inputPipe[1], closeOnDealloc: true)
        DispatchQueue.global().async(group: group) {
            let data = outputHandle.readDataToEndOfFile()
            stdoutData.withLock { $0 = data }
        }
        DispatchQueue.global().async(group: group) {
            let data = errorHandle.readDataToEndOfFile()
            stderrData.withLock { $0 = data }
        }
        let payload = stdin ?? Data()
        // A child that exits without reading its input closes the pipe: the write
        // must fail with EPIPE instead of killing this process with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        DispatchQueue.global().async(group: group) {
            try? inputHandle.write(contentsOf: payload)
            try? inputHandle.close()
        }

        let timedOut = Atomic<Bool>(false)
        let watchdog = DispatchWorkItem {
            timedOut.store(true, ordering: .sequentiallyConsistent)
            kill(-childPID, SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { kill(-childPID, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        var waitStatus: Int32 = 0
        while waitpid(pid, &waitStatus, 0) == -1 && errno == EINTR {}
        watchdog.cancel()
        if timedOut.load(ordering: .sequentiallyConsistent) {
            // Children that inherited the pipes would keep the readers waiting.
            kill(-pid, SIGKILL)
        }
        group.wait()
        let exitCode: Int32 = (waitStatus & 0x7f) == 0 ? (waitStatus >> 8) & 0xff : 128 + (waitStatus & 0x7f)
        return ProcessOutput(
            exitCode: exitCode, stdout: stdoutData.withLock { $0 }, stderr: stderrData.withLock { $0 },
            wallSeconds: Date().timeIntervalSince(started), timedOut: timedOut.load(ordering: .sequentiallyConsistent))
    }
}

/// The child processes (gbrain) Observer is running, so they can be stopped
/// when Observer quits instead of being left holding a brain's lock.
public enum ChildProcesses {
    private static let groups = Mutex<Set<pid_t>>([])

    static func register(_ pid: pid_t) { _ = groups.withLock { $0.insert(pid) } }
    static func unregister(_ pid: pid_t) { _ = groups.withLock { $0.remove(pid) } }

    /// Process-group ids of the children still running.
    public static var running: Set<pid_t> { groups.withLock { $0 } }

    /// Sends SIGTERM to every running child's process group, waits up to
    /// `grace` seconds for them to exit, then sends SIGKILL to what is left.
    /// Blocks the calling thread for at most `grace` seconds; call it on quit.
    public static func terminateAll(grace: TimeInterval = 2) {
        terminate(running, grace: grace)
    }

    /// ``terminateAll(grace:)`` for the given children only.
    static func terminate(_ pids: Set<pid_t>, grace: TimeInterval) {
        guard !pids.isEmpty else { return }
        for pid in pids { kill(-pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(grace)
        // A child leaves `running` once its runner has reaped it.
        while Date() < deadline, !running.isDisjoint(with: pids) {
            usleep(50_000)
        }
        for pid in running.intersection(pids) { kill(-pid, SIGKILL) }
    }
}

/// A FIFO async mutex: at most one holder; waiters are resumed in order.
actor AsyncLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    /// Runs `body` while holding the lock.
    func withLock<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }
}

/// Process-wide async locks keyed by a string (for example a gbrain home path).
final class KeyedLocks: Sendable {
    static let shared = KeyedLocks()
    private let locks = Mutex<[String: AsyncLock]>([:])

    func lock(for key: String) -> AsyncLock {
        locks.withLock { table in
            if let existing = table[key] { return existing }
            let created = AsyncLock()
            table[key] = created
            return created
        }
    }
}

/// An exclusive `flock` on a file, so separate Observer processes (the app and
/// the CLI) also take turns. Acquiring blocks a dispatch thread, not the caller's task.
final class FileLock: Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    static func acquire(at url: URL) async throws -> FileLock {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw ObserverError.io("cannot open lock file \(url.path): \(errnoString())") }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                while flock(fd, LOCK_EX) != 0 && errno == EINTR {}
                continuation.resume()
            }
        }
        return FileLock(descriptor: fd)
    }

    func release() {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

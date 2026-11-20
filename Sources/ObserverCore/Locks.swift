import Foundation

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

/// Exclusive access to one session's review chat (`review-chat.json`), across
/// chat objects and processes (the app and `observer chat`): a turn reads the
/// thread, waits for the model and writes it back, so two turns must not overlap.
public enum ReviewChatLock {
    /// Runs `body` holding `<root>/locks/review-chat-<session>.lock`.
    public static func exclusively<T: Sendable>(
        paths: ObserverPaths, session: SessionID, _ body: @Sendable () async throws -> T
    ) async throws -> T {
        let lock = try await FileLock.acquire(at: paths.root.appending(path: "locks/review-chat-\(session).lock"))
        do {
            let result = try await body()
            lock.release()
            return result
        } catch {
            lock.release()
            throw error
        }
    }
}

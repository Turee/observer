import Foundation
import Synchronization

/// Appends timestamped lines to `capture.log` in the session directory.
/// Thread-safe; never called from a real-time audio thread.
public final class CaptureLog: Sendable {
    public static let fileName = "capture.log"

    public let url: URL
    private let handle: Mutex<FileHandle?>
    private let mirror: (@Sendable (String) -> Void)?

    public init(directory: URL, mirror: (@Sendable (String) -> Void)? = nil) {
        url = directory.appending(path: Self.fileName)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
        self.handle = Mutex(handle)
        self.mirror = mirror
    }

    public func write(_ message: String) {
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
        let line = "\(stamp) \(message)\n"
        handle.withLock { handle in
            try? handle?.write(contentsOf: Data(line.utf8))
        }
        mirror?(message)
    }

    public func close() {
        handle.withLock { handle in
            try? handle?.synchronize()
            try? handle?.close()
            handle = nil
        }
    }
}

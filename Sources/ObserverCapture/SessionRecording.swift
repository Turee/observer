import Foundation
import ObserverCore

/// A meeting recording bound to a session in the store: creates the session,
/// marks `recorded` as running (so ``CaptureRecovery`` can finish it after a
/// crash), records into the session directory and writes the result on stop.
public final class SessionRecording: @unchecked Sendable {
    // @unchecked Sendable: `meta` is only mutated inside `stop()`, which is
    // serialised by `lock`; the recorder is itself thread-safe.
    public let store: SessionStore
    public let recorder: MeetingRecorder
    public private(set) var meta: SessionMeta
    private let lock = NSLock()

    public var directory: URL { store.directory(for: meta) }

    private init(store: SessionStore, recorder: MeetingRecorder, meta: SessionMeta) {
        self.store = store
        self.recorder = recorder
        self.meta = meta
    }

    /// Creates a session in `profile` and starts recording into it. If the
    /// recorder cannot start, the session is kept and marked `recorded: failed`.
    public static func start(
        store: SessionStore, profile: ProfileID, kind: SessionKind = .meeting, title: String = "",
        options: MeetingRecorder.Options = .init(), onEvent: (@Sendable (CaptureEvent) -> Void)? = nil
    ) throws -> SessionRecording {
        var meta = try store.create(profile: profile, kind: kind, title: title)
        meta.mark(.recorded, .running)
        try store.update(meta)
        let recorder = MeetingRecorder(options: options, onEvent: onEvent)
        do {
            try recorder.start(directory: store.directory(for: meta), sessionStartedAt: meta.startedAt)
        } catch {
            meta.mark(.recorded, .failed, error: "\(error)")
            meta.endedAt = Date().roundedToMilliseconds
            try? store.update(meta)
            throw error
        }
        return SessionRecording(store: store, recorder: recorder, meta: meta)
    }

    /// Stops recording and writes tracks, `endedAt` and the `recorded` stage to meta.json.
    @discardableResult
    public func stop() throws -> (meta: SessionMeta, summary: CaptureSummary) {
        lock.lock()
        defer { lock.unlock() }
        let summary = recorder.stop()
        if !summary.tracks.isEmpty || meta.status.recorded.state == .running {
            var updated = meta
            summary.apply(to: &updated)
            try store.update(updated)
            meta = updated
        }
        return (meta, summary)
    }
}

import Foundation
import ObserverCore

/// Finishes sessions whose recording was interrupted because the app died.
///
/// A session needs recovery when its `recorded` stage is still `running` and the
/// process named in `capture-state.json` is gone (a live process with the
/// same pid but another start time is a reused pid and counts as gone). Recovery repairs each WAV
/// header from the file length, fills the tracks (start offsets come from the
/// sidecar), sets `endedAt` from the WAV length and marks `recorded` as done
/// with the note "recovered after interruption" (or failed if nothing usable).
public enum CaptureRecovery {
    public struct Outcome: Sendable, Equatable {
        public var sessionID: SessionID
        public var recoveredTracks: [TrackRole]
        public var note: String
    }

    /// Recovers every interrupted session of `profile`, skipping `excluding`
    /// (sessions this process is recording right now).
    @discardableResult
    public static func recoverInterruptedSessions(
        store: SessionStore, profile: ProfileID, excluding: Set<SessionID> = []
    ) throws -> [Outcome] {
        var outcomes: [Outcome] = []
        for meta in try store.list(profile: profile)
        where meta.status.recorded.state == .running && !excluding.contains(meta.id) {
            let directory = store.directory(for: meta)
            let state = readState(directory)
            if let state, state.pid != getpid(), isAlive(state.pid, startedAt: state.processStartTime) { continue }
            if let outcome = try recover(meta: meta, state: state, store: store) { outcomes.append(outcome) }
        }
        return outcomes
    }

    static func readState(_ directory: URL) -> CaptureState? {
        guard let data = FileManager.default.contents(atPath: directory.appending(path: CaptureState.fileName).path)
        else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(CaptureState.self, from: data)
    }

    /// True when `pid` is running and, if `startedAt` is known, is the same
    /// process (same start time), not a later one that reused the pid.
    static func isAlive(_ pid: Int32, startedAt: Double?) -> Bool {
        guard kill(pid, 0) == 0 || errno == EPERM else { return false }
        guard let startedAt, let current = startTime(of: pid) else { return true }
        return abs(current - startedAt) < 0.001
    }

    /// The start time of process `pid` in seconds since 1970, or nil when unknown.
    static func startTime(of pid: Int32) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    }

    private static func recover(meta: SessionMeta, state: CaptureState?, store: SessionStore) throws -> Outcome? {
        let directory = store.directory(for: meta)
        let log = CaptureLog(directory: directory)
        defer { log.close() }
        var recovered: [TrackRole] = []
        var updated = meta
        var latestEnd = meta.startedAt
        for role in TrackRole.allCases {
            let url = directory.appending(path: role.fileName)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                let frames = try WAVWriter.repairHeader(at: url)
                let info = try WAVWriter.readInfo(at: url)
                let offset = state?.tracks.first { $0.role == role }?.startOffsetSeconds ?? 0
                let track = TrackInfo(
                    role: role, file: role.fileName, sampleRate: Double(info.sampleRate), channels: info.channels,
                    startOffsetSeconds: offset, frames: frames)
                updated.setTrack(track)
                recovered.append(role)
                latestEnd = max(latestEnd, meta.startedAt.addingTimeInterval(offset + track.durationSeconds))
                log.write("recovery: \(role.fileName) repaired, \(frames) frames")
            } catch {
                log.write("recovery: \(role.fileName) unusable: \(error)")
            }
        }
        updated.endedAt = updated.endedAt ?? latestEnd
        let note = recovered.isEmpty ? "interrupted, no usable audio" : "recovered after interruption"
        updated.mark(.recorded, recovered.isEmpty ? .failed : .done, error: note)
        try store.update(updated)
        log.write("recovery: session marked \(updated.status.recorded.state.rawValue) (\(note))")
        return Outcome(sessionID: meta.id, recoveredTracks: recovered, note: note)
    }
}

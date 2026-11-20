import AppKit
import CoreAudio
import Foundation
import ObserverCore
import Synchronization

/// Something the recorder wants the UI or log to know. Delivered on an arbitrary queue.
public enum CaptureEvent: Sendable, Equatable {
    case trackStarted(TrackRole, startOffsetSeconds: Double)
    case sourceRebuilt(TrackRole, reason: String)
    case sourceFailed(TrackRole, message: String)
    case message(String)
}

/// The outcome of one recording, returned by ``MeetingRecorder/stop()``.
public struct CaptureSummary: Sendable, Codable, Equatable {
    public struct Track: Sendable, Codable, Equatable {
        public var role: TrackRole
        /// Nil when no audio at all arrived for this track (no file was written).
        public var info: TrackInfo?
        public var stats: TrackStats
        /// The first error that affected this track, if any.
        public var error: String?
    }

    public var startedAt: Date
    public var endedAt: Date
    public var tracks: [Track]
    public var systemAudioHint: SystemAudioPermissionHint

    public func track(_ role: TrackRole) -> Track? { tracks.first { $0.role == role } }

    /// Copies the result into a session's metadata: tracks, end time and the
    /// `recorded` stage (done when at least one track has audio, failed otherwise).
    public func apply(to meta: inout SessionMeta) {
        for track in tracks { if let info = track.info { meta.setTrack(info) } }
        meta.endedAt = endedAt.roundedToMilliseconds
        let errors = tracks.compactMap { track in track.error.map { "\(track.role.rawValue): \($0)" } }
        if tracks.contains(where: { $0.info != nil }) {
            meta.mark(.recorded, .done, error: errors.isEmpty ? nil : errors.joined(separator: "; "), at: endedAt)
        } else {
            meta.mark(.recorded, .failed, error: errors.isEmpty ? "no audio captured" : errors.joined(separator: "; "), at: endedAt)
        }
    }
}

/// Crash-recovery sidecar written next to the WAV files while recording.
struct CaptureState: Codable {
    static let fileName = "capture-state.json"
    var pid: Int32
    /// When the recording process started (seconds since 1970), so a later
    /// process that reuses the pid is not mistaken for the recorder. Nil in
    /// files written before this field existed.
    var processStartTime: Double?
    var active: Bool
    var startedAt: Date
    var tracks: [TrackInfo]
}

/// Records the microphone and system audio as two aligned 16 kHz mono WAV tracks.
///
/// Threading: public methods may be called from any thread; all mutable state is
/// confined to a private serial control queue (hence `@unchecked Sendable`).
/// Audio callbacks only copy into lock-free rings; conversion and file I/O run on
/// one writer queue per track.
///
/// Robustness: default input/output device changes, output sample-rate changes,
/// AVAudioEngine configuration changes, sleep/wake and stalled sources all
/// rebuild the affected source. The new source appends to the same file and the
/// writer pads the gap with silence based on timestamps, so both tracks stay on
/// the session timeline. Events are logged to `capture.log`.
///
/// Crash tolerance: the WAV header is rewritten after every ~100 ms append and the
/// file is fsynced every 5 s, so a killed process leaves playable WAVs; the
/// `capture-state.json` sidecar records pid, start offsets and formats so
/// ``CaptureRecovery`` can finish the session's metadata on the next launch.
public final class MeetingRecorder: @unchecked Sendable {
    public struct Options: Sendable {
        public var captureMicrophone = true
        public var captureSystemAudio = true
        public init(captureMicrophone: Bool = true, captureSystemAudio: Bool = true) {
            self.captureMicrophone = captureMicrophone
            self.captureSystemAudio = captureSystemAudio
        }
    }

    private let options: Options
    private let onEvent: (@Sendable (CaptureEvent) -> Void)?
    private let control = DispatchQueue(label: "observer.capture.control", qos: .userInitiated)

    // Control-queue state.
    private var directory: URL?
    private var log: CaptureLog?
    private var startedAt = Date()
    private var sessionStart = 0.0
    private var pipelines: [TrackRole: TrackPipeline] = [:] {
        didSet { publishedPipelines.withLock { $0 = pipelines } }
    }
    /// A copy of `pipelines` readable from any thread without waiting for the
    /// control queue, which can be busy for a second or more while a source is
    /// rebuilt. Each pipeline guards its own levels and statistics.
    private let publishedPipelines = Mutex<[TrackRole: TrackPipeline]>([:])
    private var generations: [TrackRole: Int] = [:]
    private var errors: [TrackRole: String] = [:]
    private var trackInfos: [TrackRole: TrackInfo] = [:]
    private let mic = MicrophoneSource()
    private let system = SystemAudioSource()
    private var wanted: Set<TrackRole> = []
    private var running: Set<TrackRole> = []
    private var pendingRebuild: [TrackRole: DispatchWorkItem] = [:]
    private var lastFrames: [TrackRole: (frames: Int64, since: Double)] = [:]
    private var lastWatchdogRebuild: [TrackRole: Double] = [:]
    private var asleep = false
    private var systemListeners: [PropertyListener] = []
    private var outputListeners: [PropertyListener] = []
    private var workspaceObservers: [any NSObjectProtocol] = []
    private var watchdog: DispatchSourceTimer?

    private let recordingFlag = Atomic<Bool>(false)

    public init(options: Options = Options(), onEvent: (@Sendable (CaptureEvent) -> Void)? = nil) {
        self.options = options
        self.onEvent = onEvent
    }

    deinit {
        if recordingFlag.load(ordering: .relaxed) { _ = stop() }
    }

    public var isRecording: Bool { recordingFlag.load(ordering: .relaxed) }

    /// Live levels for meters (updated about ten times a second). Never blocks
    /// on the recorder's control queue, so it is safe to poll from the main thread.
    public func levels() -> [TrackRole: TrackLevel] {
        publishedPipelines.withLock { $0 }.mapValues(\.level)
    }

    /// Running statistics per track.
    public func stats() -> [TrackRole: TrackStats] {
        publishedPipelines.withLock { $0 }.mapValues(\.currentStats)
    }

    public var systemAudioHint: SystemAudioPermissionHint {
        guard let stats = stats()[.system] else { return .unknown }
        return SystemAudioPermissionHint.evaluate(stats)
    }

    /// Starts recording into `directory` (created if needed). `sessionStartedAt`
    /// is the zero point of the timeline that track start offsets refer to.
    /// Throws only when no source could be started at all.
    public func start(directory: URL, sessionStartedAt: Date = Date()) throws {
        try control.sync {
            guard !recordingFlag.load(ordering: .relaxed) else { throw CaptureError("already recording") }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            _ = HostClock.now()  // initialise the timebase off the real-time thread
            self.directory = directory
            let log = CaptureLog(directory: directory)
            self.log = log
            startedAt = sessionStartedAt
            sessionStart = HostClock.now() - Date().timeIntervalSince(sessionStartedAt)
            errors = [:]
            trackInfos = [:]
            pipelines = [:]
            lastFrames = [:]
            wanted = []
            if options.captureMicrophone { wanted.insert(.mic) }
            if options.captureSystemAudio { wanted.insert(.system) }
            log.write("recording started in \(directory.path) (pid \(getpid()), microphone permission \(MicrophonePermission.status.rawValue))")

            for role in TrackRole.allCases where wanted.contains(role) {
                let pipeline = TrackPipeline(
                    role: role, directory: directory, sessionStart: sessionStart, log: log
                ) { [weak self] role, offset in
                    guard let self else { return }
                    self.control.async { self.trackStarted(role, offset: offset) }
                }
                pipeline.start()
                pipelines[role] = pipeline
                generations[role] = 0
            }
            writeState(active: true)
            // Microphone first: once this process is an audio client the system tap can exclude it.
            if wanted.contains(.mic) { startSource(.mic, reason: nil) }
            if wanted.contains(.system) { startSource(.system, reason: nil) }
            if running.isEmpty {
                let message = TrackRole.allCases.compactMap { role in errors[role].map { "\(role.rawValue): \($0)" } }
                    .joined(separator: "; ")
                for pipeline in pipelines.values { _ = pipeline.finish() }
                pipelines = [:]
                writeState(active: false)
                log.write("recording failed to start: \(message)")
                log.close()
                throw CaptureError("no audio source could be started: \(message)")
            }
            recordingFlag.store(true, ordering: .relaxed)
            installMonitors()
        }
    }

    /// Stops recording, finalises both files and returns what was recorded. Idempotent.
    @discardableResult
    public func stop() -> CaptureSummary {
        control.sync {
            let endedAt = Date()
            guard recordingFlag.load(ordering: .relaxed) else {
                return CaptureSummary(startedAt: startedAt, endedAt: endedAt, tracks: [], systemAudioHint: .unknown)
            }
            recordingFlag.store(false, ordering: .relaxed)
            removeMonitors()
            for item in pendingRebuild.values { item.cancel() }
            pendingRebuild = [:]
            stopSource(.mic)
            stopSource(.system)
            let now = HostClock.now()
            var tracks: [CaptureSummary.Track] = []
            for role in TrackRole.allCases {
                guard let pipeline = pipelines[role] else { continue }
                pipeline.padUpTo(time: now)
                let result = pipeline.finish()
                var info: TrackInfo?
                if let offset = result.startOffset {
                    info = TrackInfo(
                        role: role, file: role.fileName, sampleRate: TrackPipeline.outputRate, channels: 1,
                        startOffsetSeconds: offset, frames: result.stats.frames)
                    trackInfos[role] = info
                }
                if let error = result.error, errors[role] == nil { errors[role] = error }
                tracks.append(CaptureSummary.Track(role: role, info: info, stats: result.stats, error: errors[role]))
            }
            let hint = tracks.first { $0.role == .system }.map { SystemAudioPermissionHint.evaluate($0.stats) } ?? .unknown
            writeState(active: false)
            for track in tracks {
                log?.write(
                    "\(track.role.rawValue): stopped, \(track.stats.frames) frames (\(String(format: "%.1f", Double(track.stats.frames) / TrackPipeline.outputRate)) s), padded \(track.stats.paddedFrames), peak \(String(format: "%.4f", track.stats.peak))"
                )
            }
            if wanted.contains(.system), hint == .probablyNotPermitted { log?.write("system: \(hint.message)") }
            log?.write("recording stopped")
            log?.close()
            pipelines = [:]
            return CaptureSummary(startedAt: startedAt, endedAt: endedAt, tracks: tracks, systemAudioHint: hint)
        }
    }

    // MARK: Sources (control queue)

    private func startSource(_ role: TrackRole, reason: String?) {
        guard let pipeline = pipelines[role], let log else { return }
        let generation = (generations[role] ?? 0) + (reason == nil ? 0 : 1)
        generations[role] = generation
        do {
            switch role {
            case .mic:
                try mic.start(ring: pipeline.ring, generation: generation, log: log) { [weak self] in
                    self?.scheduleRebuild(.mic, reason: "audio engine configuration changed")
                }
            case .system:
                try system.start(ring: pipeline.ring, generation: generation, log: log)
                watchOutputDevice()
            }
            running.insert(role)
            lastFrames[role] = (pipeline.currentStats.frames, HostClock.now())
            if let reason {
                log.write("\(role.rawValue): rebuilt (\(reason))")
                onEvent?(.sourceRebuilt(role, reason: reason))
            }
        } catch {
            running.remove(role)
            let message = "\(error)"
            if errors[role] == nil { errors[role] = message }
            log.write("\(role.rawValue): ERROR \(message)")
            onEvent?(.sourceFailed(role, message: message))
            if reason != nil { scheduleRebuild(role, reason: "retry after failure", delay: 3) }
        }
    }

    private func stopSource(_ role: TrackRole) {
        switch role {
        case .mic: mic.stop()
        case .system:
            if system.isRunning, let summary = system.diagnosticSummary { log?.write("system: \(summary)") }
            system.stop()
        }
        running.remove(role)
    }

    private func scheduleRebuild(_ role: TrackRole, reason: String, delay: Double = 0.5) {
        control.async { [self] in
            guard recordingFlag.load(ordering: .relaxed), wanted.contains(role), !asleep else { return }
            pendingRebuild[role]?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.recordingFlag.load(ordering: .relaxed), !self.asleep else { return }
                self.pendingRebuild[role] = nil
                self.stopSource(role)
                self.startSource(role, reason: reason)
            }
            pendingRebuild[role] = item
            control.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func trackStarted(_ role: TrackRole, offset: Double) {
        trackInfos[role] = TrackInfo(
            role: role, file: role.fileName, sampleRate: TrackPipeline.outputRate, channels: 1,
            startOffsetSeconds: offset, frames: 0)
        writeState(active: recordingFlag.load(ordering: .relaxed))
        onEvent?(.trackStarted(role, startOffsetSeconds: offset))
    }

    private func writeState(active: Bool) {
        guard let directory else { return }
        let state = CaptureState(
            pid: getpid(), processStartTime: CaptureRecovery.startTime(of: getpid()), active: active,
            startedAt: startedAt,
            tracks: TrackRole.allCases.compactMap { trackInfos[$0] })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(state) {
            try? writeAtomically(data, to: directory.appending(path: CaptureState.fileName))
        }
    }

    // MARK: Monitoring (control queue)

    private func installMonitors() {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        if wanted.contains(.system),
            let listener = PropertyListener(
                object: systemObject, selector: kAudioHardwarePropertyDefaultOutputDevice, queue: control,
                handler: { [weak self] in self?.scheduleRebuild(.system, reason: "default output device changed") })
        {
            systemListeners.append(listener)
        }
        if wanted.contains(.mic),
            let listener = PropertyListener(
                object: systemObject, selector: kAudioHardwarePropertyDefaultInputDevice, queue: control,
                handler: { [weak self] in self?.scheduleRebuild(.mic, reason: "default input device changed") })
        {
            systemListeners.append(listener)
        }
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.control.async { self.willSleep() }
            })
        workspaceObservers.append(
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.control.async { self.didWake() }
            })
        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.checkStalls() }
        timer.resume()
        watchdog = timer
    }

    private func removeMonitors() {
        systemListeners.forEach { $0.cancel() }
        systemListeners = []
        outputListeners.forEach { $0.cancel() }
        outputListeners = []
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { center.removeObserver($0) }
        workspaceObservers = []
        watchdog?.cancel()
        watchdog = nil
    }

    /// Follows the sample rate and liveness of the output device the tap is clocked by.
    private func watchOutputDevice() {
        outputListeners.forEach { $0.cancel() }
        outputListeners = []
        let device = system.outputDeviceID
        guard device != kAudioObjectUnknown else { return }
        for (selector, reason) in [
            (kAudioDevicePropertyNominalSampleRate, "output sample rate changed"),
            (kAudioDevicePropertyDeviceIsAlive, "output device disappeared"),
        ] {
            if let listener = PropertyListener(
                object: device, selector: selector, queue: control,
                handler: { [weak self] in self?.scheduleRebuild(.system, reason: reason) })
            {
                outputListeners.append(listener)
            }
        }
    }

    private func willSleep() {
        guard recordingFlag.load(ordering: .relaxed) else { return }
        log?.write("system is going to sleep: pausing capture")
        asleep = true
        for role in TrackRole.allCases where wanted.contains(role) { stopSource(role) }
    }

    private func didWake() {
        guard recordingFlag.load(ordering: .relaxed) else { return }
        log?.write("system woke up: resuming capture")
        asleep = false
        for role in TrackRole.allCases where wanted.contains(role) {
            scheduleRebuild(role, reason: "wake from sleep", delay: 2)
        }
    }

    /// Rebuilds a source that stopped delivering audio without any notification.
    private func checkStalls() {
        guard recordingFlag.load(ordering: .relaxed), !asleep else { return }
        let now = HostClock.now()
        for role in TrackRole.allCases where wanted.contains(role) {
            guard let pipeline = pipelines[role], pendingRebuild[role] == nil else { continue }
            let frames = pipeline.currentStats.frames
            if let last = lastFrames[role], last.frames == frames {
                let stalledFor = now - last.since
                let lastRebuild = lastWatchdogRebuild[role] ?? 0
                if stalledFor > 4, now - lastRebuild > 15 {
                    lastWatchdogRebuild[role] = now
                    log?.write("\(role.rawValue): no audio for \(Int(stalledFor)) s")
                    pipeline.padUpTo(time: now)
                    scheduleRebuild(role, reason: running.contains(role) ? "source stalled" : "retry", delay: 0)
                }
            } else {
                lastFrames[role] = (frames, now)
            }
        }
    }
}

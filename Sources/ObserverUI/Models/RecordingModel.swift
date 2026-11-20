import Foundation
import ObserverCore
import Observation

/// Starting and stopping a meeting recording, with the live state the panel shows.
///
/// Permissions: nothing is requested until ``start(withoutMicrophone:)``. With
/// the microphone undetermined, starting asks for it; when it is denied the
/// recording does not start and ``microphoneDenied`` is set so the panel can
/// explain and offer the privacy settings (or recording system audio only).
@MainActor
@Observable
public final class RecordingModel {
    public enum Phase: Equatable, Sendable {
        case idle, requestingPermission, starting, recording, stopping
    }

    /// Seconds of all-zero system audio after which the panel shows the quiet hint.
    public static let quietHintSeconds = 5.0

    public private(set) var phase: Phase = .idle
    /// The meeting title; editable before and during a recording, stored when it stops.
    public var title = ""
    public private(set) var sessionID: SessionID?
    public private(set) var startedAt: Date?
    public private(set) var now: Date
    public private(set) var levels = RecordingLevels()
    /// True while recording without the microphone (it was denied and the user chose to go on).
    public private(set) var withoutMicrophone = false
    /// Set when a start found the microphone denied; cleared by the next start or ``dismissMicrophoneProblem()``.
    public private(set) var microphoneDenied = false
    /// The last start or stop error.
    public private(set) var error: String?

    /// Called after a recording stopped and its `meta.json` was written.
    @ObservationIgnored public var onStopped: (@MainActor (SessionMeta, _ systemAudioSuspect: Bool) -> Void)?

    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private let paths: ObserverPaths
    @ObservationIgnored private let profile: @MainActor () -> ProfileID
    @ObservationIgnored private let autoTick: Bool
    @ObservationIgnored private var handle: (any RecordingHandle)?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var token: ActivityToken?

    /// - Parameter autoTick: poll the levels ten times a second while recording (off in tests, which call ``tick()``).
    public init(
        services: AppServices, paths: ObserverPaths, profile: @escaping @MainActor () -> ProfileID, autoTick: Bool = true
    ) {
        self.services = services
        self.paths = paths
        self.profile = profile
        self.autoTick = autoTick
        now = services.now()
    }

    public var isRecording: Bool { phase == .recording }
    public var isBusy: Bool { phase != .idle }

    /// Seconds since the recording started.
    public var elapsed: TimeInterval { startedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0 }

    /// True when the system track has been exact zeros for ``quietHintSeconds``:
    /// nothing is playing, or system audio recording is not permitted.
    public var systemAudioQuiet: Bool {
        isRecording && (levels.systemAllZeroSeconds ?? 0) >= Self.quietHintSeconds
    }

    /// Starts a recording in the active profile. Requests the microphone if it was never asked.
    public func start(withoutMicrophone skipMicrophone: Bool = false) async {
        guard phase == .idle else { return }
        error = nil
        microphoneDenied = false
        var captureMicrophone = false
        if !skipMicrophone {
            var status = services.microphone.status
            if status == .notDetermined {
                phase = .requestingPermission
                status = await services.microphone.request() ? .granted : .denied
            }
            guard status == .granted else {
                microphoneDenied = true
                phase = .idle
                return
            }
            captureMicrophone = true
        }
        phase = .starting
        do {
            let handle = try services.recorder.start(
                profile: profile(), title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                captureMicrophone: captureMicrophone)
            self.handle = handle
            sessionID = handle.sessionID
            startedAt = handle.startedAt
            withoutMicrophone = !captureMicrophone
            now = services.now()
            levels = RecordingLevels()
            token = services.activity.begin("Recording a meeting")
            phase = .recording
            if autoTick { startTicker() }
        } catch {
            self.error = "Could not start recording: \(ProcessingQueue.describe(error))"
            phase = .idle
        }
    }

    /// Stops the recording, stores the title and hands the session on through ``onStopped``.
    /// Synchronous so it can run during Quit and on SIGTERM.
    public func stop() {
        guard phase == .recording, let handle else { return }
        phase = .stopping
        ticker?.cancel()
        ticker = nil
        var stopped: (meta: SessionMeta, systemAudioSuspect: Bool)?
        do {
            var result = try handle.stop()
            let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if title != result.meta.title {
                result.meta = try SessionStore(paths: paths).update(profile: handle.profileID, id: handle.sessionID) {
                    $0.title = title
                }
            }
            stopped = result
        } catch {
            self.error = "The recording could not be saved completely: \(ProcessingQueue.describe(error))"
        }
        if let token { services.activity.end(token) }
        token = nil
        self.handle = nil
        sessionID = nil
        startedAt = nil
        levels = RecordingLevels()
        withoutMicrophone = false
        title = ""
        phase = .idle
        if let stopped { onStopped?(stopped.meta, stopped.systemAudioSuspect) }
    }

    /// Reads the current levels and clock (called by the ticker, or by tests).
    public func tick() {
        guard let handle, phase == .recording else { return }
        levels = handle.levels()
        now = services.now()
    }

    public func dismissMicrophoneProblem() { microphoneDenied = false }
    public func dismissError() { error = nil }

    private func startTicker() {
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
}

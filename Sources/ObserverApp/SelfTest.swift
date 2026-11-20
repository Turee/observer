import AppKit
import Foundation
import ObserverCapture
import ObserverCore

/// Options of the headless capture check:
/// `Observer --self-test [--seconds N] --out DIR [--no-prompt]`.
struct SelfTestOptions: Sendable {
    var seconds: Double = 10
    var out: URL
    var noPrompt = false
    /// Record into a session of the active profile under $OBSERVER_HOME (the app's
    /// own code path) instead of directly into `out`. Pass OBSERVER_HOME with `open --env`.
    var useStore = false

    static func parse(_ arguments: [String]) -> SelfTestOptions? {
        guard arguments.contains("--self-test") else { return nil }
        func value(_ name: String) -> String? {
            guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        let out = value("--out").map { URL(fileURLWithPath: expandTilde($0), isDirectory: true) }
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "observer-self-test-\(getpid())")
        var options = SelfTestOptions(out: out)
        if let seconds = value("--seconds").flatMap(Double.init), seconds > 0 { options.seconds = min(seconds, 600) }
        options.noPrompt = arguments.contains("--no-prompt")
        options.useStore = arguments.contains("--store")
        return options
    }
}

/// What the self-test writes to `<out>/result.json`.
struct SelfTestResult: Codable, Sendable {
    struct Track: Codable, Sendable {
        var file: String?
        var frames: Int64
        var seconds: Double
        var rms: Double
        var peak: Double
        var silent: Bool
        var allZero: Bool
        var paddedFrames: Int64
        var startOffsetSeconds: Double?
        var error: String?
    }

    var needsPermission: Bool
    var microphoneAuthorization: MicrophonePermission
    var microphoneAuthorizationAfter: MicrophonePermission?
    var noPrompt: Bool
    var requestedSeconds: Double
    var outDir: String
    var executable: String
    var bundleIdentifier: String?
    var pid: Int32
    var startedAt: Date?
    var endedAt: Date?
    var tracks: [String: Track] = [:]
    var systemAudioHint: SystemAudioPermissionHint?
    var systemAudioHintMessage: String?
    var errors: [String] = []
    /// Set with --store: the session directory and its meta.json after stopping.
    var sessionDirectory: String?
    var session: SessionMeta?
}

enum SelfTest {
    @MainActor
    static func run(_ options: SelfTestOptions) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let code = await perform(options)
            exit(code)
        }
        app.run()
        exit(0)
    }

    @MainActor
    static func perform(_ options: SelfTestOptions) async -> Int32 {
        let before = MicrophonePermission.status
        var result = SelfTestResult(
            needsPermission: false, microphoneAuthorization: before, noPrompt: options.noPrompt,
            requestedSeconds: options.seconds, outDir: options.out.path,
            executable: Bundle.main.executablePath ?? CommandLine.arguments[0],
            bundleIdentifier: Bundle.main.bundleIdentifier, pid: getpid())
        do {
            try FileManager.default.createDirectory(at: options.out, withIntermediateDirectories: true)
        } catch {
            FileHandle.standardError.write(Data("cannot create \(options.out.path): \(error)\n".utf8))
            return 2
        }

        if before == .notDetermined && options.noPrompt {
            // Stop before touching any audio API that could show a permission prompt.
            result.needsPermission = true
            result.errors.append("microphone permission not determined; rerun without --no-prompt to be asked")
            return write(result, to: options.out)
        }

        var captureMicrophone = true
        if before == .notDetermined {
            _ = await MicrophonePermission.request()
        }
        let after = MicrophonePermission.status
        result.microphoneAuthorizationAfter = after
        if after != .granted {
            captureMicrophone = false
            result.needsPermission = true
            result.errors.append("microphone permission is \(after.rawValue): only system audio is recorded")
        }

        let recorderOptions = MeetingRecorder.Options(captureMicrophone: captureMicrophone, captureSystemAudio: true)
        let summary: CaptureSummary
        if options.useStore {
            let paths = ObserverPaths.fromEnvironment()
            do {
                let config = try ConfigStore(paths: paths).load()
                let recording = try SessionRecording.start(
                    store: SessionStore(paths: paths), profile: config.activeProfileID, kind: .meeting,
                    title: "Self-test", options: recorderOptions)
                result.sessionDirectory = recording.directory.path
                try? await Task.sleep(for: .seconds(options.seconds))
                let stopped = try recording.stop()
                summary = stopped.summary
                result.session = stopped.meta
            } catch {
                result.errors.append("session recording failed: \(error)")
                return write(result, to: options.out)
            }
        } else {
            let recorder = MeetingRecorder(options: recorderOptions)
            do {
                try recorder.start(directory: options.out, sessionStartedAt: Date())
            } catch {
                result.errors.append("recorder failed to start: \(error)")
                return write(result, to: options.out)
            }
            try? await Task.sleep(for: .seconds(options.seconds))
            summary = recorder.stop()
        }

        result.startedAt = summary.startedAt
        result.endedAt = summary.endedAt
        for track in summary.tracks {
            result.tracks[track.role.rawValue] = SelfTestResult.Track(
                file: track.info?.file, frames: track.stats.frames,
                seconds: Double(track.stats.frames) / 16_000, rms: track.stats.rms, peak: track.stats.peak,
                silent: track.stats.silent, allZero: track.stats.allZero, paddedFrames: track.stats.paddedFrames,
                startOffsetSeconds: track.info?.startOffsetSeconds, error: track.error)
            if let error = track.error { result.errors.append("\(track.role.rawValue): \(error)") }
        }
        result.systemAudioHint = summary.systemAudioHint
        result.systemAudioHintMessage = summary.systemAudioHint.message
        if summary.systemAudioHint == .probablyNotPermitted { result.needsPermission = true }
        return write(result, to: options.out)
    }

    static func write(_ result: SelfTestResult, to directory: URL) -> Int32 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try writeAtomically(try encoder.encode(result), to: directory.appending(path: "result.json"))
            return 0
        } catch {
            FileHandle.standardError.write(Data("cannot write result.json: \(error)\n".utf8))
            return 2
        }
    }
}

@preconcurrency import AVFAudio
import Foundation

/// Microphone authorisation for this app (macOS keys it to bundle id + signing identity).
public enum MicrophonePermission: String, Sendable, Codable {
    case notDetermined
    case denied
    case granted

    /// The current status. Never prompts.
    public static var status: MicrophonePermission {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: .granted
        case .denied: .denied
        case .undetermined: .notDetermined
        @unknown default: .notDetermined
        }
    }

    /// Prompts the user if the status is not yet determined; returns whether access is granted.
    /// Call only in response to a user action, from a process started through LaunchServices.
    public static func request() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in continuation.resume(returning: granted) }
        }
    }
}

/// System audio has no public authorisation status API. A tap that is not
/// permitted delivers buffers of exact zeros, so an all-zero track is the signal.
public enum SystemAudioPermissionHint: String, Sendable, Codable {
    /// Some non-zero audio was captured: access is granted.
    case permitted
    /// Every captured sample was zero: access was probably denied (or nothing played).
    case probablyNotPermitted
    /// Too little audio was captured to tell.
    case unknown

    /// Judges a finished or running system track. Needs at least `minimumSeconds` of audio.
    public static func evaluate(_ stats: TrackStats, minimumSeconds: Double = 3) -> SystemAudioPermissionHint {
        if !stats.allZero { return .permitted }
        let seconds = Double(stats.frames - stats.paddedFrames) / TrackPipeline.outputRate
        return seconds >= minimumSeconds ? .probablyNotPermitted : .unknown
    }

    public var message: String {
        switch self {
        case .permitted: "system audio is being captured"
        case .probablyNotPermitted:
            "system audio probably not permitted: the system track is all zeros (or nothing played). Allow Observer under System Settings > Privacy & Security > Screen & System Audio Recording."
        case .unknown: "not enough system audio captured yet to tell whether it is permitted"
        }
    }
}

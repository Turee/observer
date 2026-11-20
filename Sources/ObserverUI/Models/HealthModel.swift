import Foundation
import ObserverCore
import Observation

/// The health panel: runs ``HealthChecker`` checks one after another and shows
/// each result as soon as it is known.
@MainActor
@Observable
public final class HealthModel {
    public private(set) var checks: [HealthCheck] = []
    public private(set) var isRunning = false
    public private(set) var lastRun: Date?

    /// The checks this panel runs (also used for single connection checks in Settings).
    @ObservationIgnored public let checker: HealthChecker

    public init(checker: HealthChecker) { self.checker = checker }

    public var failures: Int { checks.filter { $0.status == .failed }.count }

    /// Runs every check. A second call while running is ignored.
    public func run(
        config: ObserverConfig, paths: ObserverPaths, microphone: MicrophoneStatus, systemAudio: SystemAudioObservation,
        now: Date = Date()
    ) async {
        guard !isRunning else { return }
        isRunning = true
        checks = HealthChecker.CheckID.allCases.map {
            HealthCheck(id: $0, title: HealthChecker.title($0), status: .running, detail: "Checking…")
        }
        for (index, id) in HealthChecker.CheckID.allCases.enumerated() {
            checks[index] = await checker.run(
                id, config: config, paths: paths, microphone: microphone, systemAudio: systemAudio)
        }
        lastRun = now
        isRunning = false
    }

    /// Shows fixed results without running anything (used by the snapshot renderer).
    public func show(_ results: [HealthCheck], at date: Date) {
        checks = results
        lastRun = date
    }
}

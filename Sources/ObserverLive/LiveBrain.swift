import ObserverCore
import ObserverCognee
import ObserverGbrain

/// The memory engines the app and the CLI use, listed in one place so the
/// pipeline, the review chat, the Settings window, the health panel and
/// `observer doctor` all reach the same ones.
///
/// To add an engine, add its target to this target's dependencies in
/// Package.swift and its backend to ``engines``; see "Adding a memory engine"
/// in the README.
public enum LiveBrain {
    /// The registered engines, the default (for new profiles) first.
    static var engines: [any BrainEngine] {
        [
            GbrainBackend(),
            CogneeBackend(),
        ]
    }

    /// The routing backend: each profile goes to the engine its configuration names.
    public static func backend() -> BrainEngines { BrainEngines(engines) }
}

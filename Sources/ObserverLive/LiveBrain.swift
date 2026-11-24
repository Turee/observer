import ObserverCore
import ObserverGbrain

/// The memory backend the app and the CLI use, chosen in one place so the
/// pipeline, the review chat, the health panel and `observer doctor` all
/// reach the same one.
public enum LiveBrain {
    /// Each profile's gbrain server (``GbrainBackend``).
    public static func backend() -> any BrainBackend { GbrainBackend() }
}

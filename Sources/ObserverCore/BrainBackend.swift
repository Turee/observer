import Foundation

/// A memory backend: where a profile's pages are written and searched, and how
/// its connection is checked. The gbrain adapter is one implementation; tests
/// use fakes.
///
/// The pipeline, the reviewer, the review chat, the health checks and the CLI
/// reach the knowledge base only through a backend they are given; only the
/// composition code (the `live` factories and the CLI's command wiring) names
/// a concrete one.
public protocol BrainBackend: Sendable {
    /// A short name for the backend `profile` uses, for example `gbrain`. Per
    /// profile, so a backend that routes each profile to its own kind can answer.
    func name(for profile: Profile) -> String
    /// The writer for a profile's pages. Throws ``BrainNotConnected`` when the
    /// profile is not connected to this backend; other errors mean its
    /// configuration is wrong.
    func ingestor(for profile: Profile) throws -> any BrainIngesting
    /// Read-only search of a profile's knowledge base. Throws
    /// ``BrainNotConnected`` when the profile is not connected to this backend.
    func searcher(for profile: Profile) throws -> any BrainSearching
    /// Checks a profile's connection, allowing each request `timeout` seconds.
    /// Never throws: a failure is the check's outcome.
    func check(_ profile: Profile, timeout: TimeInterval) async -> BrainConnectionCheck
}

/// The profile is not connected to a knowledge base, so nothing can be written
/// to or searched in it yet. Not a failure: the pipeline leaves `ingested`
/// blocked with ``message`` and a later run, after the profile is connected,
/// sends the page.
public struct BrainNotConnected: Error, Equatable, CustomStringConvertible, LocalizedError {
    /// The profile that is not connected.
    public var profile: ProfileID
    /// What to do about it, as stored in `meta.json` and shown to the user.
    public var message: String

    /// - Parameter message: the explanation the backend gives (see ``message``).
    public init(profile: ProfileID, message: String) {
        self.profile = profile
        self.message = message
    }

    /// The same text as ``message``.
    public var description: String { message }
    /// The same text as ``message``.
    public var errorDescription: String? { message }
}

/// The result of checking a profile's knowledge base connection, for
/// `observer profiles check`, `observer doctor`, the Settings window and the
/// health panel. Plain values: the backend has already put what it learned
/// into words.
public struct BrainConnectionCheck: Sendable, Equatable {
    /// How the check ended.
    public enum Outcome: Sendable, Equatable {
        /// The profile has no connection configured.
        case notConfigured
        /// The connection works and pages can be written.
        case connected
        /// The connection works but pages cannot be written; the message says why.
        case limited(String)
        /// The connection does not work; the message says why.
        case failed(String)
    }

    /// The profile checked.
    public var profile: ProfileID
    /// The server checked, as configured or as the backend resolved it; nil when none is configured.
    public var server: String?
    /// How the check ended.
    public var outcome: Outcome
    /// One line for the UI and the CLI.
    public var summary: String
    /// Details of what the credential may do, one fact per line (no secrets),
    /// for `observer profiles check`.
    public var details: [String]
    /// Facts worth a line in `observer doctor` even when the check passed (for
    /// example a restriction on where pages may be written), each completing
    /// "profile <id> <backend>: ".
    public var notices: [String]

    /// A check result; ``details`` and ``notices`` default to none.
    public init(
        profile: ProfileID, server: String?, outcome: Outcome, summary: String, details: [String] = [],
        notices: [String] = []
    ) {
        self.profile = profile
        self.server = server
        self.outcome = outcome
        self.summary = summary
        self.details = details
        self.notices = notices
    }

    /// Seconds a connection check allows each request: a check should answer
    /// quickly, unlike a page write.
    public static let defaultTimeout: TimeInterval = 10
}

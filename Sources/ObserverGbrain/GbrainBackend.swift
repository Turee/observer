import Foundation
import ObserverCore

/// The gbrain memory engine: each profile writes to its own gbrain server
/// (the `url` setting, with the credential in the `credentialsFile` setting)
/// through ``GbrainServerIngestor``, searches it with ``GbrainServerClient``
/// and checks it with ``GbrainConnectionCheck``.
///
/// A profile without a server URL or credentials file gets
/// ``BrainNotConnected`` with the text of ``GbrainServerError/notConnected(profile:)``.
public struct GbrainBackend: BrainEngine {
    /// `gbrain`, the kind in `config.json`.
    public static let engineKind = "gbrain"
    /// The setting key of the server URL.
    public static let urlKey = "url"
    /// The setting key of the credentials file path.
    public static let credentialsKey = "credentialsFile"

    private let transport: (any HTTPTransport)?

    /// - Parameter transport: the HTTP transport for every client; nil (the
    ///   default) gives each client its own ``URLSessionTransport``.
    public init(transport: (any HTTPTransport)? = nil) {
        self.transport = transport
    }

    /// ``engineKind``.
    public var kind: String { Self.engineKind }

    /// `gbrain`.
    public var name: String { "gbrain" }

    /// The server URL and the credentials file. Their aliases are the
    /// `observer profiles set` keys from before profiles named their engine.
    public var settings: [ConnectionSetting] {
        [
            ConnectionSetting(
                key: Self.urlKey, label: "gbrain server", placeholder: "http://127.0.0.1:7433", aliases: ["gbrainURL"]),
            ConnectionSetting(
                key: Self.credentialsKey, label: "Credentials file",
                placeholder: "file from gbrain mcp grant --credentials-out",
                help: "Create the credential on the brain's host with gbrain mcp grant (see the README).",
                isFilePath: true, aliases: ["gbrainCredentials", "gbrainCredentialsFile"]),
        ]
    }

    /// A server URL loses a trailing `/` or `/mcp` (and must be http(s) with a
    /// host); a credentials path must be absolute after `~` expansion.
    public func normalize(_ value: String, for setting: ConnectionSetting) throws -> String {
        switch setting.key {
        case Self.urlKey: return try GbrainServer(value).description
        case Self.credentialsKey:
            guard expandTilde(value).hasPrefix("/") else {
                throw ObserverError.invalidValue("the credentials file must be an absolute path: \(value)")
            }
            return value
        default: return value
        }
    }

    /// Each profile is its own brain, so profiles never share a gbrain server
    /// (compared by scheme, host and port, with `localhost` and `127.0.0.1` the
    /// same) nor a credentials file (compared after resolving symlinks and
    /// ignoring case): two clients on one server would write into the same
    /// brain. Also reports a URL or path that ``normalize(_:for:)`` would refuse
    /// (a hand-edited `config.json`).
    public func issues(_ profiles: [Profile]) -> [String] {
        var issues: [String] = []
        var files: [(ProfileID, String)] = []
        var servers: [(ProfileID, String)] = []
        for profile in profiles {
            if let url = profile.brain[Self.urlKey] {
                do {
                    let server = try GbrainServer(url)
                    for (other, key) in servers where key == server.identityKey {
                        issues.append(
                            "profiles \(other) and \(profile.id) use the same gbrain server \(server); "
                                + "each profile needs its own server so their pages stay in separate brains")
                    }
                    servers.append((profile.id, server.identityKey))
                } catch {
                    issues.append("profile \(profile.id): \(error)")
                }
            }
            guard let file = profile.brain[Self.credentialsKey] else { continue }
            if !expandTilde(file).hasPrefix("/") {
                issues.append("profile \(profile.id): the credentials file must be an absolute path: \(file)")
            }
            let key = pathIdentityKey(file)
            for (other, otherKey) in files where otherKey == key {
                issues.append("profiles \(other) and \(profile.id) use the same gbrain credentials file \(file)")
            }
            files.append((profile.id, key))
        }
        return issues
    }

    /// ``GbrainServerIngestor`` for the profile's server.
    public func ingestor(for profile: Profile) throws -> any BrainIngesting {
        try Self.translating { try GbrainServerIngestor(profile: profile, transport: makeTransport()) }
    }

    /// ``GbrainServerClient`` for the profile's server.
    public func searcher(for profile: Profile) throws -> any BrainSearching {
        try Self.translating { try GbrainServerClient(profile: profile, transport: makeTransport()) }
    }

    /// ``GbrainConnectionCheck/run(profile:transport:timeout:)`` as a ``BrainConnectionCheck``.
    public func check(_ profile: Profile, timeout: TimeInterval) async -> BrainConnectionCheck {
        await GbrainConnectionCheck.run(profile: profile, transport: makeTransport(), timeout: timeout).connectionCheck
    }

    /// The core signal for a profile without a gbrain server.
    public static func notConnected(_ profile: ProfileID) -> BrainNotConnected {
        BrainNotConnected(profile: profile, message: GbrainServerError.notConnected(profile: profile).description)
    }

    /// A gbrain connection with these settings (nil leaves one unset), for
    /// tests and sample data.
    public static func connection(url: String?, credentialsFile: String?) -> BrainConnection {
        var connection = BrainConnection(kind: engineKind)
        connection[urlKey] = url
        connection[credentialsKey] = credentialsFile
        return connection
    }

    private func makeTransport() -> any HTTPTransport { transport ?? URLSessionTransport() }

    /// Runs `body`, turning ``GbrainServerError/notConnected(profile:)`` into ``BrainNotConnected``.
    private static func translating<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch GbrainServerError.notConnected(let profile) {
            throw notConnected(profile)
        }
    }
}

import Foundation
import ObserverCore

/// The Cognee memory engine: each profile writes to one dataset (the `dataset`
/// setting) on a Cognee REST API server (the `url` setting, with an optional
/// API key in the `apiKeyFile` setting) through ``CogneeIngestor``, searches
/// it with ``CogneeClient`` and checks it with ``check(_:timeout:)``.
///
/// A profile without a server URL or dataset gets ``BrainNotConnected`` with
/// the text of ``CogneeError/notConnected(profile:)``.
public struct CogneeBackend: BrainEngine {
    /// `cognee`, the kind in `config.json`.
    public static let engineKind = "cognee"
    /// The setting key of the server URL.
    public static let urlKey = "url"
    /// The setting key of the dataset name.
    public static let datasetKey = "dataset"
    /// The setting key of the API key file path.
    public static let apiKeyFileKey = "apiKeyFile"

    private let transport: (any HTTPTransport)?

    /// - Parameter transport: the HTTP transport for every client; nil (the
    ///   default) gives each client its own ``URLSessionTransport``.
    public init(transport: (any HTTPTransport)? = nil) {
        self.transport = transport
    }

    /// ``engineKind``.
    public var kind: String { Self.engineKind }

    /// `Cognee`.
    public var name: String { "Cognee" }

    /// The server URL, the dataset and, for a server that requires
    /// authentication, the API key file.
    public var settings: [ConnectionSetting] {
        [
            ConnectionSetting(
                key: Self.urlKey, label: "Server URL", placeholder: "http://127.0.0.1:8000",
                help: "The Cognee REST API server, not the MCP server."),
            ConnectionSetting(
                key: Self.datasetKey, label: "Dataset", placeholder: "observer",
                help: "Pages are written to and searched in this dataset; the first page creates it."),
            ConnectionSetting(
                key: Self.apiKeyFileKey, label: "API key file", placeholder: "optional",
                help: "Only for a server that requires authentication: a file holding a Cognee API key.",
                isFilePath: true, isRequired: false),
        ]
    }

    /// A server URL loses a trailing `/`, `/api` or `/api/v1` (and must be
    /// http(s) with a host); a dataset name may hold only letters, digits, `_`
    /// and `-`; an API key file must be an absolute path after `~` expansion.
    public func normalize(_ value: String, for setting: ConnectionSetting) throws -> String {
        switch setting.key {
        case Self.urlKey: return try CogneeServer(value).description
        case Self.datasetKey: return try CogneeDataset.validate(value)
        case Self.apiKeyFileKey:
            guard expandTilde(value).hasPrefix("/") else {
                throw ObserverError.invalidValue("the API key file must be an absolute path: \(value)")
            }
            return value
        default: return value
        }
    }

    /// Each profile is its own memory, so two profiles never use the same
    /// dataset on the same server (compared by scheme, host, port and path, with
    /// `localhost` and `127.0.0.1` the same). Also reports a value that
    /// ``normalize(_:for:)`` would refuse (a hand-edited `config.json`).
    public func issues(_ profiles: [Profile]) -> [String] {
        var issues: [String] = []
        var places: [(ProfileID, String)] = []
        for profile in profiles {
            var server: CogneeServer?
            if let url = profile.brain[Self.urlKey] {
                do { server = try CogneeServer(url) } catch { issues.append("profile \(profile.id): \(error)") }
            }
            var dataset: String?
            if let name = profile.brain[Self.datasetKey] {
                do { dataset = try CogneeDataset.validate(name) } catch { issues.append("profile \(profile.id): \(error)") }
            }
            if let file = profile.brain[Self.apiKeyFileKey], !expandTilde(file).hasPrefix("/") {
                issues.append("profile \(profile.id): the API key file must be an absolute path: \(file)")
            }
            guard let server, let dataset else { continue }
            let key = server.identityKey + "#" + dataset
            for (other, otherKey) in places where otherKey == key {
                issues.append(
                    "profiles \(other) and \(profile.id) use the same Cognee dataset \(dataset) on \(server); "
                        + "each profile needs its own dataset so their pages stay apart")
            }
            places.append((profile.id, key))
        }
        return issues
    }

    /// ``CogneeIngestor`` for the profile's dataset.
    public func ingestor(for profile: Profile) throws -> any BrainIngesting {
        try Self.translating { try CogneeIngestor(profile: profile, transport: makeTransport()) }
    }

    /// ``CogneeClient`` for the profile's dataset.
    public func searcher(for profile: Profile) throws -> any BrainSearching {
        try Self.translating { try CogneeClient(profile: profile, transport: makeTransport(), timeout: 60) }
    }

    /// Checks the server's health, who the requests act as, and the dataset.
    /// `limited` when the server works but the dataset cannot be read.
    public func check(_ profile: Profile, timeout: TimeInterval) async -> BrainConnectionCheck {
        let configured = profile.brain[Self.urlKey]
        let client: CogneeClient
        do {
            client = try CogneeClient(profile: profile, transport: makeTransport(), timeout: timeout)
        } catch CogneeError.notConnected {
            return BrainConnectionCheck(
                profile: profile.id, server: configured, outcome: .notConfigured, summary: "Not connected to a Cognee server")
        } catch {
            return Self.failed(profile, configured, "\(error)")
        }
        let server = client.server.description
        let health: CogneeHealth
        let user: String?
        do {
            health = try await client.health()
            user = try await client.currentUser()
        } catch {
            return Self.failed(profile, server, "\(error)")
        }
        var details = [
            "server: Cognee \(health.version ?? "?") (\(([health.status] + [health.health].compactMap { $0 }).joined(separator: ", ")))",
            "acting as: \(user ?? "?")",
            "authentication: \(client.apiKeyFile.map { "API key from \($0)" } ?? "none")",
        ]
        var summary = "Connected to \(server)" + (health.version.map { " (Cognee \($0))" } ?? "")
        do {
            if let datasetID = try await client.datasetID() {
                let count = try await client.itemCount(datasetID: datasetID)
                details.append("dataset: \(client.dataset) (\(datasetID)), \(count.map(String.init) ?? "?") documents")
                if let status = try await client.buildStatus(datasetID: datasetID) {
                    details.append("last graph build: \(Self.buildStatus(status))")
                }
            } else {
                details.append("dataset: \(client.dataset) (does not exist yet; the first page creates it)")
            }
        } catch {
            let message = "Connected to \(server), but the dataset \(client.dataset) cannot be read: \(error)"
            return BrainConnectionCheck(
                profile: profile.id, server: server, outcome: .limited(message), summary: message, details: details)
        }
        summary += ", dataset \(client.dataset)" + (user.map { " as \($0)" } ?? "")
        return BrainConnectionCheck(profile: profile.id, server: server, outcome: .connected, summary: summary, details: details)
    }

    /// The core signal for a profile without a Cognee server or dataset.
    public static func notConnected(_ profile: ProfileID) -> BrainNotConnected {
        BrainNotConnected(profile: profile, message: CogneeError.notConnected(profile: profile).description)
    }

    /// A Cognee connection with these settings (nil leaves one unset), for tests and sample data.
    public static func connection(url: String?, dataset: String?, apiKeyFile: String? = nil) -> BrainConnection {
        var connection = BrainConnection(kind: engineKind)
        connection[urlKey] = url
        connection[datasetKey] = dataset
        connection[apiKeyFileKey] = apiKeyFile
        return connection
    }

    /// `DATASET_PROCESSING_COMPLETED` → `completed`.
    static func buildStatus(_ status: String) -> String {
        status.hasPrefix("DATASET_PROCESSING_") ? status.dropFirst("DATASET_PROCESSING_".count).lowercased() : status
    }

    private static func failed(_ profile: Profile, _ server: String?, _ message: String) -> BrainConnectionCheck {
        BrainConnectionCheck(profile: profile.id, server: server, outcome: .failed(message), summary: message)
    }

    private func makeTransport() -> any HTTPTransport { transport ?? URLSessionTransport() }

    /// Runs `body`, turning ``CogneeError/notConnected(profile:)`` into ``BrainNotConnected``.
    private static func translating<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch CogneeError.notConnected(let profile) {
            throw notConnected(profile)
        }
    }
}

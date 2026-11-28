import Foundation

/// What one ingestion did; written to `ingest.json` in the session directory.
///
/// Reports written before engines had names (gbrain's `server`, `requestID`,
/// `embeddingState` and `factsBackstop` fields) still decode: `server` becomes
/// ``destination`` and the other three go into ``details`` under the same keys.
public struct IngestReport: Codable, Sendable, Equatable {
    public static let fileName = "ingest.json"

    public var slug: String
    public var profileID: ProfileID
    /// The memory engine that wrote the page (its ``BrainEngine/kind``); nil in older reports.
    public var engine: String?
    /// Where the page was written, as the engine names it: a server URL, a folder.
    public var destination: String?
    /// The engine's write status, for example `created_or_updated`, or `skipped` for identical content.
    public var status: String?
    /// True when the page content was identical and the engine changed nothing.
    public var noop: Bool
    /// The page's revision after the write, when the engine keeps revisions.
    public var revision: String?
    /// Further facts the engine reports about the write, by name (for gbrain:
    /// `requestID`, `embeddingState` and `factsBackstop`).
    public var details: [String: String]
    public var wallSeconds: Double

    public init(
        slug: String, profileID: ProfileID, engine: String? = nil, destination: String? = nil, status: String?,
        noop: Bool, revision: String?, details: [String: String] = [:], wallSeconds: Double
    ) {
        self.slug = slug
        self.profileID = profileID
        self.engine = engine
        self.destination = destination
        self.status = status
        self.noop = noop
        self.revision = revision
        self.details = details
        self.wallSeconds = wallSeconds
    }

    enum CodingKeys: String, CodingKey {
        case slug, profileID, engine, destination, status, noop, revision, details, wallSeconds
    }
    /// The keys of reports written before engines had names.
    enum LegacyKeys: String, CodingKey, CaseIterable { case server, requestID, embeddingState, factsBackstop }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        slug = try container.decode(String.self, forKey: .slug)
        profileID = try container.decode(ProfileID.self, forKey: .profileID)
        engine = try container.decodeIfPresent(String.self, forKey: .engine)
        destination =
            try container.decodeIfPresent(String.self, forKey: .destination)
            ?? legacy.decodeIfPresent(String.self, forKey: .server)
        status = try container.decodeIfPresent(String.self, forKey: .status)
        noop = try container.decode(Bool.self, forKey: .noop)
        revision = try container.decodeIfPresent(String.self, forKey: .revision)
        var details = try container.decodeIfPresent([String: String].self, forKey: .details) ?? [:]
        for key in LegacyKeys.allCases where key != .server {
            if details[key.rawValue] == nil, let value = try legacy.decodeIfPresent(String.self, forKey: key) {
                details[key.rawValue] = value
            }
        }
        self.details = details
        wallSeconds = try container.decode(Double.self, forKey: .wallSeconds)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(slug, forKey: .slug)
        try container.encode(profileID, forKey: .profileID)
        try container.encodeIfPresent(engine, forKey: .engine)
        try container.encodeIfPresent(destination, forKey: .destination)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encode(noop, forKey: .noop)
        try container.encodeIfPresent(revision, forKey: .revision)
        if !details.isEmpty { try container.encode(details, forKey: .details) }
        try container.encode(wallSeconds, forKey: .wallSeconds)
    }
}

/// Puts a page into a profile's knowledge base. A ``BrainBackend`` gives a profile's (``BrainBackend/ingestor(for:)``).
public protocol BrainIngesting: Sendable {
    func ingest(_ page: BrainPage, progress: @Sendable (String) -> Void) async throws -> IngestReport
}

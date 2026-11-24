import Foundation

/// What one ingestion did; written to `ingest.json` in the session directory.
public struct IngestReport: Codable, Sendable, Equatable {
    public static let fileName = "ingest.json"

    public var slug: String
    public var profileID: ProfileID
    /// The gbrain server the page was written to.
    public var server: String?
    /// The server's write status, for example `created_or_updated`, or `skipped` for identical content.
    public var status: String?
    /// True when the page content was identical and the server changed nothing.
    public var noop: Bool
    public var revision: String?
    /// The id of the write request (for `get_write_request` on the server).
    public var requestID: String?
    /// The server's embedding state for the page, for example `queued`.
    public var embeddingState: String?
    /// What the server does about fact extraction, for example `queued` or `skipped: not_imported`.
    public var factsBackstop: String?
    public var wallSeconds: Double

    public init(
        slug: String, profileID: ProfileID, server: String? = nil, status: String?, noop: Bool, revision: String?,
        requestID: String? = nil, embeddingState: String? = nil, factsBackstop: String? = nil, wallSeconds: Double
    ) {
        self.slug = slug
        self.profileID = profileID
        self.server = server
        self.status = status
        self.noop = noop
        self.revision = revision
        self.requestID = requestID
        self.embeddingState = embeddingState
        self.factsBackstop = factsBackstop
        self.wallSeconds = wallSeconds
    }
}

/// Puts a page into a profile's knowledge base. A ``BrainBackend`` gives a profile's (``BrainBackend/ingestor(for:)``).
public protocol BrainIngesting: Sendable {
    func ingest(_ page: BrainPage, progress: @Sendable (String) -> Void) async throws -> IngestReport
}

/// Writes pages to the profile's gbrain server with ``GbrainServerClient/putPage(slug:markdown:)``.
/// Embedding, fact extraction, timelines and storage are the server's job.
public struct GbrainServerIngestor: BrainIngesting {
    public let profileID: ProfileID
    public let client: GbrainServerClient

    public init(profileID: ProfileID, client: GbrainServerClient) {
        self.profileID = profileID
        self.client = client
    }

    /// The ingestor for a profile; throws ``GbrainServerError/notConnected(profile:)``
    /// when the profile has no server URL or credentials file.
    public init(profile: Profile, transport: any HTTPTransport = URLSessionTransport()) throws {
        self.init(profileID: profile.id, client: try GbrainServerClient(profile: profile, transport: transport))
    }

    public func ingest(_ page: BrainPage, progress: @Sendable (String) -> Void) async throws -> IngestReport {
        let started = Date()
        progress("gbrain: writing \(page.slug) to \(client.server)")
        let receipt = try await client.putPage(slug: page.slug, markdown: page.markdown)
        return IngestReport(
            slug: receipt.slug, profileID: profileID, server: client.server.description, status: receipt.status,
            noop: receipt.noop, revision: receipt.revision, requestID: receipt.requestID,
            embeddingState: receipt.embeddingState, factsBackstop: receipt.factsBackstop,
            wallSeconds: Date().timeIntervalSince(started))
    }
}

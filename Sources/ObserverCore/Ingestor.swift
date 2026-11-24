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

import Foundation
import ObserverCore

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
        var details = ["requestID": receipt.requestID]
        details["embeddingState"] = receipt.embeddingState
        details["factsBackstop"] = receipt.factsBackstop
        return IngestReport(
            slug: receipt.slug, profileID: profileID, engine: GbrainBackend.engineKind,
            destination: client.server.description, status: receipt.status, noop: receipt.noop,
            revision: receipt.revision, details: details, wallSeconds: Date().timeIntervalSince(started))
    }
}

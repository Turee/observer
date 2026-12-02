import Foundation
import ObserverCore

/// Writes pages to the profile's Cognee dataset, one document per page, and
/// starts the graph build. Entity extraction, embeddings and storage are the
/// server's job.
///
/// - A new page is added (`POST /add`) and a background build started
///   (`POST /cognify`); the write is done when the document is stored, not when
///   its graph is built, which takes minutes on a local model.
/// - A changed page replaces its document (`PATCH /update`), which keeps the
///   document's id and rebuilds its part of the graph before answering.
/// - An identical page changes nothing; if its graph was never built (an
///   earlier build failed), a background build is started again.
public struct CogneeIngestor: BrainIngesting {
    public let profileID: ProfileID
    public let client: CogneeClient

    public init(profileID: ProfileID, client: CogneeClient) {
        self.profileID = profileID
        self.client = client
    }

    /// The ingestor for a profile; throws ``CogneeError/notConnected(profile:)``
    /// when the profile has no server URL or dataset.
    public init(profile: Profile, transport: any HTTPTransport = URLSessionTransport()) throws {
        self.init(profileID: profile.id, client: try CogneeClient(profile: profile, transport: transport))
    }

    public func ingest(_ page: BrainPage, progress: @Sendable (String) -> Void) async throws -> IngestReport {
        let started = Date()
        let hash = CogneeClient.contentHash(page.markdown)
        progress("cognee: writing \(page.slug) to \(client.destination)")
        var details: [String: String] = [:]
        let status: String
        var noop = false

        let existingDataset = try await client.datasetID()
        var existing: CogneeItem?
        if let existingDataset { existing = try await client.item(slug: page.slug, datasetID: existingDataset) }
        if let datasetID = existingDataset, let existing {
            details["dataID"] = existing.id
            details["datasetID"] = datasetID
            if existing.contentHash == hash {
                noop = true
                status = "unchanged"
                if try await client.isBuilt(dataID: existing.id, datasetID: datasetID) {
                    details["graph"] = "built"
                } else {
                    progress("cognee: \(page.slug) is stored but its graph is not built; starting the build")
                    details["graph"] = "build started"
                    details["pipelineRunID"] = try await client.startBuild(datasetID: datasetID)
                }
            } else {
                progress("cognee: updating \(page.slug); the server rebuilds its graph first, which can take minutes")
                let result = try await client.update(
                    dataID: existing.id, datasetID: datasetID, slug: page.slug, markdown: page.markdown)
                status = "updated"
                details["update"] = result.status
                details["graph"] = "built"
                details["pipelineRunID"] = result.pipelineRunID
            }
        } else {
            let added = try await client.add(slug: page.slug, markdown: page.markdown)
            details["datasetID"] = added.datasetID
            details["dataID"] = added.dataID
            status = "added"
            progress("cognee: stored \(page.slug); starting the graph build in the background")
            details["graph"] = "build started"
            details["pipelineRunID"] = try await client.startBuild(datasetID: added.datasetID)
        }
        return IngestReport(
            slug: page.slug, profileID: profileID, engine: CogneeBackend.engineKind, destination: client.destination,
            status: status, noop: noop, revision: hash, details: details, wallSeconds: Date().timeIntervalSince(started))
    }
}

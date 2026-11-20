import Foundation

/// What one ingestion did; written to `ingest.json` in the session directory.
public struct IngestReport: Codable, Sendable, Equatable {
    public static let fileName = "ingest.json"

    public var slug: String
    public var profileID: ProfileID
    /// False when the brain is unmanaged (only put/embed/extract were run).
    public var managed: Bool
    /// gbrain's put status, for example `created_or_updated` or `skipped`.
    public var putStatus: String?
    /// True when the page content was identical and gbrain changed nothing.
    public var noop: Bool
    public var revision: String?
    public var embeddedChunks: Int?
    public var timelineEntries: Int?
    public var wallSeconds: Double

    public init(
        slug: String, profileID: ProfileID, managed: Bool, putStatus: String?, noop: Bool, revision: String?,
        embeddedChunks: Int?, timelineEntries: Int?, wallSeconds: Double
    ) {
        self.slug = slug
        self.profileID = profileID
        self.managed = managed
        self.putStatus = putStatus
        self.noop = noop
        self.revision = revision
        self.embeddedChunks = embeddedChunks
        self.timelineEntries = timelineEntries
        self.wallSeconds = wallSeconds
    }
}

/// Puts a page into a profile's knowledge base. ``GbrainIngestor`` is the gbrain implementation.
public protocol BrainIngesting: Sendable {
    func ingest(_ page: BrainPage, progress: @Sendable (String) -> Void) async throws -> IngestReport
}

/// Ingests pages into a profile's gbrain: lazily initialises a managed brain,
/// then `put --force` (identical content is a no-op, changed content updates
/// the same slug), `embed --stale`, and for meetings `extract timeline --from-meetings`.
public struct GbrainIngestor: BrainIngesting {
    public let brain: GbrainBrain

    public init(brain: GbrainBrain) { self.brain = brain }

    public func ingest(_ page: BrainPage, progress: @Sendable (String) -> Void) async throws -> IngestReport {
        let started = Date()
        let state = try await brain.ensureReady(progress: progress)
        progress("gbrain: put \(page.slug)")
        let put = try await brain.put(slug: page.slug, markdown: page.markdown).jsonObject() ?? [:]
        progress("gbrain: embedding new chunks")
        let embed = try await brain.embedStale().jsonObject() ?? [:]
        var timeline: Int?
        if page.isMeeting {
            progress("gbrain: extracting meeting timeline")
            let extract = try await brain.extractMeetingTimeline().jsonObject() ?? [:]
            timeline = extract["timeline_entries_created"] as? Int
        }
        return IngestReport(
            slug: (put["slug"] as? String) ?? page.slug, profileID: brain.profile.id, managed: state.isManaged,
            putStatus: put["status"] as? String, noop: (put["noop"] as? Bool) ?? false,
            revision: put["revision"] as? String, embeddedChunks: embed["embedded"] as? Int, timelineEntries: timeline,
            wallSeconds: Date().timeIntervalSince(started))
    }
}

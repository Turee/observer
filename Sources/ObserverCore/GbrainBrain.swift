import Foundation

/// A profile's gbrain installation: whether Observer manages it, lazy
/// initialisation, and the calls the pipeline makes (put, embed, extract).
///
/// Ownership is recorded in a marker file, `<gbrainHome>/.observer-brain.json`,
/// written *before* Observer first creates `<gbrainHome>/.gbrain`. A brain is
/// managed only when the profile allows it (`managed`, the default) and either
/// no `.gbrain` exists yet or the marker is present. A `.gbrain` without the
/// marker was made by someone else: Observer never runs `init`,
/// `apply-migrations` or `config set` on it, and only puts pages, embeds and
/// extracts timelines.
///
/// The marker also names the profile that created the brain. A brain whose
/// marker names another profile is ``State/foreign(owner:)``: Observer refuses
/// to write to it, so two profiles can never share one brain, even when their
/// paths are spelled differently.
public struct GbrainBrain: Sendable {
    public static let markerFileName = ".observer-brain.json"

    public enum State: Equatable, Sendable {
        /// No `.gbrain` yet; Observer will create it on first use.
        case absent
        /// Observer started initialising but did not finish (it resumes on next use).
        case incomplete
        /// Observer created and initialised it.
        case ready
        /// Not Observer's: only put/embed/extract.
        case unmanaged(reason: String)
        /// Created by Observer for another profile: never written to.
        case foreign(owner: String)

        public var isManaged: Bool {
            switch self {
            case .absent, .incomplete, .ready: true
            case .unmanaged, .foreign: false
            }
        }
    }

    struct Marker: Codable {
        var createdBy = "observer"
        var profileID: String
        var createdAt: Date
        var initializedAt: Date?
        var embeddingModel: String
        var embeddingDimensions: Int
    }

    public let client: GbrainClient

    public init(client: GbrainClient) { self.client = client }

    public var profile: Profile { client.profile }
    var markerURL: URL { client.home.appending(path: Self.markerFileName) }
    var dataDirectory: URL { client.home.appending(path: ".gbrain", directoryHint: .isDirectory) }

    public var state: State {
        let hasData = FileManager.default.fileExists(atPath: dataDirectory.path)
        let marker = readMarker()
        if let marker, marker.profileID != profile.id.rawValue { return .foreign(owner: marker.profileID) }
        guard profile.managed else {
            return .unmanaged(reason: "profile \(profile.id) is configured as unmanaged")
        }
        guard let marker else {
            return hasData
                ? .unmanaged(reason: "\(dataDirectory.path) exists but was not created by Observer") : .absent
        }
        return marker.initializedAt != nil && hasData ? .ready : .incomplete
    }

    /// Makes the brain usable: initialises a managed brain that is absent or
    /// incomplete (idempotent), and checks that an unmanaged one exists.
    /// Returns the state after the call.
    @discardableResult
    public func ensureReady(progress: @Sendable (String) -> Void = { _ in }) async throws -> State {
        let current = state
        switch current {
        case .ready:
            return current
        case .foreign(let owner):
            throw Self.foreignError(profile: profile.id, owner: owner, home: client.home)
        case .unmanaged(let reason):
            guard FileManager.default.fileExists(atPath: dataDirectory.path) else {
                throw ObserverError.notFound(
                    "gbrain for profile \(profile.id) is not initialised and Observer may not initialise it (\(reason))")
            }
            return current
        case .absent, .incomplete:
            try await initialise(progress: progress)
            return .ready
        }
    }

    /// The managed initialisation recipe: a PGLite brain with local models through
    /// the provider endpoint, migrations without the autopilot job, and update
    /// checks, free upkeep and the conversation archive turned off.
    private func initialise(progress: @Sendable (String) -> Void) async throws {
        try FileManager.default.createDirectory(at: client.home, withIntermediateDirectories: true)
        var marker =
            readMarker()
            ?? Marker(
                profileID: profile.id.rawValue, createdAt: Date(), embeddingModel: profile.embeddingModel,
                embeddingDimensions: profile.embeddingDimensions)
        try writeMarker(marker)
        let chatModel = "ollama:\(client.llm.model)"
        let steps: [(String, [String], TimeInterval)] = [
            (
                "creating the brain",
                [
                    "init", "--pglite", "--non-interactive", "--json",
                    "--embedding-model", "ollama:\(marker.embeddingModel)",
                    "--embedding-dimensions", String(marker.embeddingDimensions),
                    "--chat-model", chatModel, "--expansion-model", chatModel,
                ], 300
            ),
            ("applying migrations", ["apply-migrations", "--yes", "--no-autopilot-install"], 300),
            ("turning off self-upgrade", ["config", "set", "self_upgrade.mode", "off"], 60),
            ("turning off automatic upkeep", ["config", "set", "maintenance.auto", "false"], 60),
            (
                "setting the provider endpoint",
                ["config", "set", "provider_base_urls.ollama", profile.resolvedProviderBaseURL(llm: client.llm)], 60
            ),
            ("turning off the conversation archive", ["transcripts", "archive", "off"], 60),
        ]
        for (label, arguments, timeout) in steps {
            progress("gbrain: \(label)")
            let result = try await client.runChecked(arguments, timeout: timeout, managed: true)
            if arguments.first == "init", let object = result.jsonObject(), let status = object["status"] as? String,
                status != "success"
            {
                throw ObserverError.io("gbrain init reported status \(status)")
            }
        }
        marker.initializedAt = Date()
        try writeMarker(marker)
    }

    // MARK: Ingestion calls

    /// `gbrain put <slug> --force --content-origin tool_output --json` with the page on stdin.
    public func put(slug: String, markdown: String) async throws -> GbrainResult {
        try refuseForeign()
        return try await client.runChecked(
            ["put", slug, "--force", "--content-origin", "tool_output", "--json"], stdin: Data(markdown.utf8),
            timeout: 180, managed: state.isManaged)
    }

    /// `gbrain embed --stale --json`: embeds pages written since the last run.
    public func embedStale() async throws -> GbrainResult {
        try refuseForeign()
        return try await client.runChecked(["embed", "--stale", "--json"], timeout: 900, managed: state.isManaged)
    }

    /// `gbrain extract timeline --from-meetings --source db --json`: person-page timelines from meeting pages.
    public func extractMeetingTimeline() async throws -> GbrainResult {
        try refuseForeign()
        return try await client.runChecked(
            ["extract", "timeline", "--from-meetings", "--source", "db", "--json"], timeout: 300,
            managed: state.isManaged)
    }

    // MARK: Marker

    private func refuseForeign() throws {
        if case .foreign(let owner) = state {
            throw Self.foreignError(profile: profile.id, owner: owner, home: client.home)
        }
    }

    private static func foreignError(profile: ProfileID, owner: String, home: URL) -> ObserverError {
        .isolationViolation(
            "the brain in \(home.path) belongs to profile \(owner), not \(profile): "
                + "Observer will not write another profile's brain")
    }

    private func readMarker() -> Marker? {
        guard let data = FileManager.default.contents(atPath: markerURL.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let marker = try? decoder.decode(Marker.self, from: data), marker.createdBy == "observer" else { return nil }
        return marker
    }

    private func writeMarker(_ marker: Marker) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try writeAtomically(try encoder.encode(marker), to: markerURL)
    }
}

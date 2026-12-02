import Foundation
import ObserverTestSupport
import Testing

@testable import ObserverCognee
@testable import ObserverCore

/// A registry with the Cognee engine only.
let cogneeOnly = BrainEngines([CogneeBackend()])

private func profile(
    _ id: String = "work", url: String? = "http://127.0.0.1:8000", dataset: String? = "observer", apiKeyFile: String? = nil
) throws -> Profile {
    Profile(
        id: try ProfileID(id), name: id, brain: CogneeBackend.connection(url: url, dataset: dataset, apiKeyFile: apiKeyFile))
}

private let meeting = BrainPage(
    slug: "meetings/2026-01-02-roadmap-abc123",
    markdown: "---\ntype: meeting\ntitle: \"Roadmap\"\n---\n# Roadmap\n\nAlice met Bob about the roadmap.\n")

@Suite struct CogneeEngineTests {
    let root = TempRoot()

    @Test func settingsAreNormalisedAndChecked() throws {
        var config = ObserverConfig.defaults(paths: root.paths)
        let work = try ProfileID("work")
        try config.addProfile(id: work, name: "Work", paths: root.paths, engines: cogneeOnly) {
            try $0.set(key: "engine", value: "cognee", engines: cogneeOnly)
            try $0.set(key: "url", value: "http://localhost:8000/api/v1/", engines: cogneeOnly)
            try $0.set(key: "dataset", value: "work_notes-1", engines: cogneeOnly)
        }
        let saved = try #require(config.profile(work))
        #expect(saved.brain == CogneeBackend.connection(url: "http://localhost:8000", dataset: "work_notes-1"))
        #expect(cogneeOnly.isConnected(saved))
        #expect(cogneeOnly.settableKeys(for: saved) == ["name", "engine", "url", "dataset", "apiKeyFile"])

        var edited = saved
        #expect(throws: ObserverError.self) { try edited.set(key: "dataset", value: "two words", engines: cogneeOnly) }
        #expect(throws: ObserverError.self) { try edited.set(key: "dataset", value: "a.b", engines: cogneeOnly) }
        #expect(throws: ObserverError.self) { try edited.set(key: "url", value: "ftp://brain", engines: cogneeOnly) }
        #expect(throws: ObserverError.self) { try edited.set(key: "apiKeyFile", value: "key.txt", engines: cogneeOnly) }
        try edited.set(key: "apiKeyFile", value: "~/keys/cognee.txt", engines: cogneeOnly)
        #expect(edited.brain[CogneeBackend.apiKeyFileKey] == "~/keys/cognee.txt")
        // The API key file is optional; a URL without a dataset is half a connection.
        edited.brain[CogneeBackend.datasetKey] = nil
        config.profiles = config.profiles.map { $0.id == work ? edited : $0 }
        #expect(
            config.validate(paths: root.paths, engines: cogneeOnly, providers: .fake)
                == ["profile work: set both the server URL and the dataset, or neither"])
    }

    @Test func serverURLForms() throws {
        for text in ["http://127.0.0.1:8000", "http://127.0.0.1:8000/", "http://127.0.0.1:8000/api", "http://127.0.0.1:8000/api/v1/"] {
            #expect(try CogneeServer(text).description == "http://127.0.0.1:8000")
        }
        #expect(try CogneeServer("https://brain.example/cognee/api/v1").description == "https://brain.example/cognee")
        #expect(try CogneeServer("http://localhost:8000").identityKey == CogneeServer("http://127.0.0.1:8000/").identityKey)
        #expect(throws: ObserverError.self) { try CogneeServer("127.0.0.1:8000") }
        #expect(throws: ObserverError.self) { try CogneeServer("http://host:8000/?x=1") }
    }

    /// Two profiles may share a server but never a dataset on it.
    @Test func profilesCannotShareADataset() throws {
        let engine = CogneeBackend()
        let a = try profile("a", url: "http://localhost:8000", dataset: "work")
        let b = try profile("b", url: "http://127.0.0.1:8000/api/v1", dataset: "work")
        let c = try profile("c", url: "http://127.0.0.1:8000", dataset: "home")
        #expect(engine.issues([a, c]).isEmpty)
        let issues = engine.issues([a, b, c])
        #expect(issues.count == 1)
        #expect(issues.first?.hasPrefix("profiles a and b use the same Cognee dataset work") == true)
        // A hand-edited configuration is reported, not trusted.
        #expect(engine.issues([try profile("d", url: "brain", dataset: "x y")]).count == 2)
    }

    @Test func notConnectedProfilesWait() async throws {
        let engine = CogneeBackend(transport: FakeCogneeServer())
        let half = try profile(dataset: nil)
        #expect(throws: BrainNotConnected.self) { try engine.ingestor(for: half) }
        #expect(throws: BrainNotConnected.self) { try engine.searcher(for: half) }
        let check = await engine.check(half, timeout: 5)
        #expect(check.outcome == .notConfigured)
    }

    // MARK: Writing

    @Test func newPageIsAddedTaggedAndBuilt() async throws {
        let server = FakeCogneeServer()
        let ingestor = try CogneeBackend(transport: server).ingestor(for: try profile())
        let report = try await ingestor.ingest(meeting) { _ in }
        #expect(report.status == "added" && !report.noop)
        #expect(report.engine == "cognee")
        #expect(report.destination == "http://127.0.0.1:8000 dataset observer")
        #expect(report.revision == CogneeClient.contentHash(meeting.markdown))
        #expect(report.details["graph"] == "build started" && report.details["pipelineRunID"] == "run-1")
        #expect(server.paths == ["GET /api/v1/datasets", "POST /api/v1/add", "POST /api/v1/cognify"])
        let document = try #require(server.state.withLock { $0.documents["ds-1"]?.first })
        #expect(document.name == "meetings__2026-01-02-roadmap-abc123")
        #expect(document.content == meeting.markdown)
        #expect(document.metadata["observer_slug"] as? String == meeting.slug)
        #expect(document.metadata["node_set"] as? [String] == ["observer", meeting.slug])
    }

    @Test func identicalPageIsANoop() async throws {
        let server = FakeCogneeServer()
        let ingestor = try CogneeBackend(transport: server).ingestor(for: try profile())
        _ = try await ingestor.ingest(meeting) { _ in }
        let again = try await ingestor.ingest(meeting) { _ in }
        #expect(again.noop && again.status == "unchanged" && again.details["graph"] == "built")
        #expect(server.state.withLock { $0.builds } == 1)
        #expect(server.state.withLock { $0.documents["ds-1"]?.count } == 1)
    }

    /// A page whose earlier build failed is built again when it is sent again.
    @Test func identicalButUnbuiltPageIsBuiltAgain() async throws {
        let server = FakeCogneeServer()
        server.state.withLock { $0.buildsFail = true }
        let ingestor = try CogneeBackend(transport: server).ingestor(for: try profile())
        _ = try await ingestor.ingest(meeting) { _ in }
        server.state.withLock { $0.buildsFail = false }
        let again = try await ingestor.ingest(meeting) { _ in }
        #expect(again.noop && again.details["graph"] == "build started")
        #expect(server.state.withLock { $0.builds } == 2)
    }

    /// A changed page replaces its document in place instead of adding a second one.
    @Test func changedPageUpdatesItsDocument() async throws {
        let server = FakeCogneeServer()
        let ingestor = try CogneeBackend(transport: server).ingestor(for: try profile())
        let first = try await ingestor.ingest(meeting) { _ in }
        var changed = meeting
        changed.markdown += "Carol joined.\n"
        let report = try await ingestor.ingest(changed) { _ in }
        #expect(report.status == "updated" && !report.noop)
        #expect(report.details["update"] == "full_rebuild" && report.details["dataID"] == first.details["dataID"])
        let documents = try #require(server.state.withLock { $0.documents["ds-1"] })
        #expect(documents.count == 1 && documents[0].content == changed.markdown)
        #expect(server.paths.last == "PATCH /api/v1/update")
    }

    @Test func failedUpdateFailsTheWrite() async throws {
        let server = FakeCogneeServer()
        let ingestor = try CogneeBackend(transport: server).ingestor(for: try profile())
        _ = try await ingestor.ingest(meeting) { _ in }
        server.state.withLock { $0.failNextUpdate = true }
        var changed = meeting
        changed.markdown += "Carol joined.\n"
        await #expect(throws: CogneeError.updateFailed("LLM timed out")) { try await ingestor.ingest(changed) { _ in } }
    }

    /// Documents another tool added under the same name (without Observer's
    /// slug) are found by name; documents with another slug are not.
    @Test func findsItsDocumentBySlugThenName() async throws {
        let server = FakeCogneeServer()
        let client = try CogneeClient(profile: try profile(), transport: server)
        _ = try await client.add(slug: "notes/2026-01-01-a", markdown: "A")
        let datasetID = try #require(try await client.datasetID())
        #expect(try await client.item(slug: "notes/2026-01-01-a", datasetID: datasetID)?.name == "notes__2026-01-01-a")
        #expect(try await client.item(slug: "notes/2026-01-01-b", datasetID: datasetID) == nil)
        server.state.withLock {
            $0.documents[datasetID]!.append(.init(id: "other", name: "notes__2026-01-01-b", content: "B", metadata: [:]))
        }
        #expect(try await client.item(slug: "notes/2026-01-01-b", datasetID: datasetID)?.id == "other")
    }

    // MARK: Authentication

    @Test func apiKeyIsSentFromItsFile() async throws {
        let server = FakeCogneeServer()
        server.state.withLock { $0.requiredKey = "test-key-123" }
        let keyFile = try makeKeyFile(in: root)
        let engine = CogneeBackend(transport: server)
        _ = try await engine.ingestor(for: try profile(apiKeyFile: keyFile)).ingest(meeting) { _ in }
        #expect(server.state.withLock { $0.apiKeys.allSatisfy { $0 == "test-key-123" } })

        let check = await engine.check(try profile(), timeout: 5)
        guard case .failed(let message) = check.outcome else { Issue.record("expected a failure"); return }
        #expect(message.contains("requires authentication") && message.contains("API key file"))
        #expect(!message.contains("test-key-123"))
    }

    // MARK: Searching

    @Test func searchGivesOneHitPerDocument() async throws {
        let server = FakeCogneeServer()
        let client = try CogneeClient(profile: try profile(), transport: server)
        #expect(try await client.search("Alice", limit: 5).isEmpty)  // no dataset yet: no hits, no error
        #expect(try await client.search("   ", limit: 5).isEmpty)
        _ = try await client.add(slug: meeting.slug, markdown: meeting.markdown)
        let hits = try await client.search("Alice", limit: 5)
        #expect(
            hits == [
                BrainSearchHit(
                    slug: meeting.slug, title: "Roadmap", snippet: "# Roadmap Alice met Bob about the roadmap.",
                    type: "meeting")
            ])
    }

    /// Rows from other tools: the slug falls back to the first node-set tag,
    /// then to the document name; the wrapped (access control) shape is read too.
    @Test func searchReadsOtherRowsAndShapes() throws {
        let rows: [[String: Any]] = [
            [
                "text": "2026-01-01 [projects/example] (fact) Alice owns the roadmap.", "document_id": "d1",
                "document_name": "text_abc", "belongs_to_set": ["projects/example", "import"],
                "external_metadata": #"{"node_set": ["projects/example", "import"]}"#,
            ],
            ["text": "second chunk of d1", "document_id": "d1", "belongs_to_set": ["projects/example"]],
            ["text": "Plain text\nwith lines", "document_id": "d2", "document_name": "text_def"],
            ["no_text": true],
        ]
        let hits = CogneeClient.hits(from: [["search_result": rows, "dataset_name": "observer"]])
        #expect(hits.map(\.slug) == ["projects/example", "text_def"])
        #expect(hits[0].title == "projects/example" && hits[0].snippet.hasSuffix("Alice owns the roadmap."))
        #expect(hits[1].snippet == "Plain text with lines" && hits[1].type == nil)
        #expect(CogneeClient.hits(from: rows) == hits)
    }

    @Test func frontmatterParsing() {
        let (fields, body) = CogneeClient.frontmatter("---\ntype: meeting\ntitle: 'A: B'\n---\nbody")
        #expect(fields == ["type": "meeting", "title": "A: B"] && body == "\nbody")
        #expect(CogneeClient.frontmatter("---\nunterminated").fields.isEmpty)
    }

    // MARK: Checking

    @Test func checkReportsServerUserAndDataset() async throws {
        let server = FakeCogneeServer()
        let engine = CogneeBackend(transport: server)
        let before = await engine.check(try profile(), timeout: 5)
        #expect(before.outcome == .connected)
        #expect(before.summary == "Connected to http://127.0.0.1:8000 (Cognee 1.6.11), dataset observer as user@example.com")
        #expect(before.details.contains("dataset: observer (does not exist yet; the first page creates it)"))
        _ = try await engine.ingestor(for: try profile()).ingest(meeting) { _ in }
        let after = await engine.check(try profile(), timeout: 5)
        #expect(after.details.contains("dataset: observer (ds-1), 1 documents"))
        #expect(after.details.contains("last graph build: completed"))

        server.state.withLock { $0.unreachable = true }
        let down = await engine.check(try profile(), timeout: 5)
        guard case .failed(let message) = down.outcome else { Issue.record("expected a failure"); return }
        #expect(message.hasPrefix("Cognee server http://127.0.0.1:8000 is not reachable"))
    }
}

/// Against a real throwaway Cognee server, only when `OBSERVER_LIVE_COGNEE_URL`
/// is set, for example `OBSERVER_LIVE_COGNEE_URL=http://127.0.0.1:8000 swift test`
/// (`OBSERVER_LIVE_COGNEE_DATASET` names the dataset, by default
/// `observer-live-test`). Never point it at a memory you care about: it writes
/// a test page and builds its graph with the server's model, which can take
/// minutes.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OBSERVER_LIVE_COGNEE_URL"] != nil))
struct CogneeLiveServerTests {
    @Test func writesFindsAndRewritesAPage() async throws {
        let environment = ProcessInfo.processInfo.environment
        let profile = Profile(
            id: try ProfileID("live"), name: "live",
            brain: CogneeBackend.connection(
                url: environment["OBSERVER_LIVE_COGNEE_URL"],
                dataset: environment["OBSERVER_LIVE_COGNEE_DATASET"] ?? "observer-live-test"))
        let engine = CogneeBackend()
        #expect(await engine.check(profile, timeout: 10).outcome == .connected)
        let marker = UUID().uuidString.lowercased().prefix(8)
        let slug = "notes/2026-12-02-observer-live-test-\(marker)"
        let markdown = "---\ntype: note\ntitle: \"Live-testi \(marker)\"\n---\n\n# Live-testi \(marker)\n\nKvanttikurpitsan sinappiproosa \(marker).\n"
        let ingestor = try engine.ingestor(for: profile)
        let created = try await ingestor.ingest(BrainPage(slug: slug, markdown: markdown)) { _ in }
        #expect(created.status == "added" && created.details["graph"] == "build started")

        let client = try CogneeClient(profile: profile)
        let datasetID = try #require(created.details["datasetID"])
        let dataID = try #require(created.details["dataID"])
        for _ in 0..<180 where try await !client.isBuilt(dataID: dataID, datasetID: datasetID) {
            try await Task.sleep(for: .seconds(5))
        }
        let hits = try await engine.searcher(for: profile).search("sinappiproosa \(marker)", limit: 5)
        #expect(hits.contains { $0.slug == slug && $0.title == "Live-testi \(marker)" && $0.type == "note" })

        let again = try await ingestor.ingest(BrainPage(slug: slug, markdown: markdown)) { _ in }
        #expect(again.noop && again.details["graph"] == "built")
        let changed = try await ingestor.ingest(BrainPage(slug: slug, markdown: markdown + "\nLisäys.\n")) { _ in }
        #expect(changed.status == "updated" && changed.details["dataID"] == dataID)
        #expect(try await client.items(datasetID: datasetID).filter { $0.slug == slug }.count == 1)
    }
}

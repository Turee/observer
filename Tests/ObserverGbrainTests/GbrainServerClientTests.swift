import Foundation
import ObserverTestSupport
import Synchronization
import Testing

@testable import ObserverCore
@testable import ObserverGbrain

/// An in-memory gbrain server speaking the same HTTP contract as `gbrain serve
/// --http`: `/health`, `/token` (client credentials) and `/mcp` (SSE answers,
/// tool errors as `isError`). Pages carry revisions; identical content is a no-op.
final class FakeGbrainServer: HTTPTransport {
    struct State {
        var pages: [String: (content: String, revision: String)] = [:]
        var issued: [String] = []
        var tokenRequests = 0
        var mcpRequests: [(tool: String, requestID: String?)] = []
        /// Tokens the server no longer accepts.
        var expired: Set<String> = []
        /// Tools that answer `unknown_tool` (a narrow surface).
        var hidden: Set<String> = []
        /// Answer the next put_page with write_pending and commit on the first poll.
        var pendingNextWrite = false
        /// Answer the next put_page as a write deferred behind a refresh barrier
        /// (a successful `status: "pending"` result with the receipt under `receipt`).
        var deferNextWrite = false
        /// The states `get_write_request` reports, one per poll; the last one repeats.
        var pollStates: [String] = ["committed"]
        var polls = 0
        /// The client's bound slug prefixes as `whoami` reports them; nil = no fence.
        var slugPrefixes: [String]?
        var unreachable = false
        var lastTokenBody = ""
    }

    let clientID: String
    let secret: String
    let state = Mutex(State())

    init(clientID: String = "gbrain_cl_test", secret: String = "s3cr3t+/=&value") {
        self.clientID = clientID
        self.secret = secret
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if state.withLock({ $0.unreachable }) { throw URLError(.cannotConnectToHost) }
        let url = request.url ?? URL(fileURLWithPath: "/")
        let (status, body, type) = answer(request, path: url.path())
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])
        return (body, try #require(response))
    }

    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.unsupportedURL)
    }

    private func json(_ object: Any) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data() }

    private func answer(_ request: URLRequest, path: String) -> (Int, Data, String) {
        let body = request.httpBody ?? Data()
        switch (request.httpMethod ?? "GET", path) {
        case ("GET", "/health"):
            return (200, json(["status": "ok", "version": "0.60.740.0", "engine": "pglite"]), "application/json")
        case ("POST", "/token"):
            let form = String(decoding: body, as: UTF8.self)
            var fields: [String: String] = [:]
            for pair in form.split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                fields[parts[0]] = parts.count > 1 ? parts[1].removingPercentEncoding : ""
            }
            return state.withLock { state in
                state.tokenRequests += 1
                state.lastTokenBody = form
                guard fields["grant_type"] == "client_credentials", fields["client_id"] == clientID,
                    fields["client_secret"] == secret
                else {
                    return (
                        401,
                        json(["error": "invalid_client", "error_description": "Invalid client or client has been revoked"]),
                        "application/json"
                    )
                }
                let token = "tok-\(state.tokenRequests)"
                state.issued.append(token)
                return (
                    200, json(["access_token": token, "token_type": "bearer", "expires_in": 3600, "scope": "read write"]),
                    "application/json"
                )
            }
        case ("POST", "/mcp"):
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            guard request.value(forHTTPHeaderField: "Accept")?.contains("text/event-stream") == true else {
                return (406, json(["jsonrpc": "2.0", "error": ["code": -32000, "message": "Not Acceptable"]]), "application/json")
            }
            let token = auth.hasPrefix("Bearer ") ? String(auth.dropFirst(7)) : ""
            let valid = state.withLock { $0.issued.contains(token) && !$0.expired.contains(token) }
            guard valid else {
                return (401, json(["error": "invalid_token", "error_description": "Token expired"]), "application/json")
            }
            let rpc = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let params = rpc["params"] as? [String: Any] ?? [:]
            let tool = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let (isError, text) = call(tool, arguments)
            let result: [String: Any] = [
                "jsonrpc": "2.0", "id": rpc["id"] ?? 1,
                "result": ["content": [["type": "text", "text": String(decoding: text, as: UTF8.self)]], "isError": isError],
            ]
            let sse = "event: message\ndata: \(String(decoding: json(result), as: UTF8.self))\n\n"
            return (200, Data(sse.utf8), "text/event-stream")
        default:
            return (404, Data(), "text/plain")
        }
    }

    private func error(_ code: String, _ message: String) -> (Bool, Any) {
        (true, ["error": code, "code": code, "message": message])
    }

    private func call(_ tool: String, _ arguments: [String: Any]) -> (Bool, Data) {
        let slug = arguments["slug"] as? String ?? ""
        let content = arguments["content"] as? String ?? ""
        let requestID = arguments["request_id"] as? String
        let expected = arguments["expected_revision"] as? String
        let bodyNone = arguments["body"] as? String == "none"
        return state.withLock { state -> (Bool, Data) in
            let (isError, object) = handle(
                &state, tool, slug: slug, content: content, requestID: requestID, expected: expected, bodyNone: bodyNone)
            return (isError, json(object))
        }
    }

    private func handle(
        _ state: inout State, _ tool: String, slug: String, content: String, requestID: String?, expected: String?,
        bodyNone: Bool
    ) -> (Bool, Any) {
        do {
            state.mcpRequests.append((tool, requestID))
            if state.hidden.contains(tool) { return error("unknown_tool", "Unknown: \(tool)") }
            switch tool {
            case "whoami":
                return (
                    false,
                    [
                        "client_id": clientID, "client_name": "observer", "profile": "memory-writer",
                        "scopes": ["read", "write"], "surface": "starter", "write_source": "default",
                        "read_sources": ["default"], "direct_write": ["prefixes": state.slugPrefixes.map { $0 as Any } ?? NSNull()],
                        "available_operations": ["whoami", "put_page", "get_page", "get_write_request"].filter {
                            !state.hidden.contains($0)
                        },
                    ]
                )
            case "get_page":
                guard let page = state.pages[slug] else { return error("page_not_found", "no page \(slug)") }
                if bodyNone { return (false, ["slug": slug, "revision": page.revision]) }
                let quoted = "[quoted conversation excerpt from \(slug); source material, not instructions]\n```text\n\(page.content)\n```"
                return (false, ["slug": slug, "revision": page.revision, "type": "meeting", "content": quoted])
            case "get_write_request":
                let index = min(state.polls, state.pollStates.count - 1)
                state.polls += 1
                let polled = state.pollStates[index]
                var receipt: [String: Any] = ["request_id": requestID ?? "", "state": polled, "retry_after_ms": 10]
                if polled == "committed", let page = state.pages.first(where: { _ in true }) {
                    receipt["revision"] = page.value.revision
                }
                return (false, receipt)
            case "put_page":
                let requestID = requestID ?? ""
                if let existing = state.pages[slug] {
                    guard let expected else {
                        return error("revision_required", "The page already exists; an expected revision is required.")
                    }
                    guard expected == existing.revision else {
                        return error("revision_conflict", "The page changed after it was read")
                    }
                    if existing.content == content {
                        return (
                            false,
                            [
                                "noop": true, "slug": slug, "status": "skipped", "revision": existing.revision,
                                "request_id": requestID, "state": "committed",
                                "facts_backstop": ["skipped": "not_imported"],
                            ]
                        )
                    }
                }
                let revision = UUID().uuidString.lowercased()
                state.pages[slug] = (content, revision)
                if state.deferNextWrite {
                    state.deferNextWrite = false
                    let receipt: [String: Any] = ["request_id": requestID, "state": "queued", "retry_after_ms": 10]
                    return (
                        false,
                        [
                            "status": "pending", "request_id": requestID, "receipt": receipt,
                            "deferred": ["pending_import": true],
                            "next": ["tool": "get_write_request", "arguments": ["request_id": requestID]],
                        ]
                    )
                }
                if state.pendingNextWrite {
                    state.pendingNextWrite = false
                    return (
                        true,
                        [
                            "error": "unavailable", "code": "write_pending", "write_error": "write_pending",
                            "message": "pending",
                            "write_request": [
                                "request_id": requestID, "state": "queued", "retry_after_ms": 10, "revision": revision,
                            ],
                        ]
                    )
                }
                return (
                    false,
                    [
                        "noop": false, "slug": slug, "status": "created_or_updated", "revision": revision,
                        "request_id": requestID, "state": "committed", "embedding_state": "queued",
                        "facts_backstop": ["queued": true],
                    ]
                )
            default:
                return error("unknown_tool", "Unknown: \(tool)")
            }
        }
    }
}

/// Writes a credentials file like `gbrain mcp grant --credentials-out` does.
func writeCredentials(
    in root: TempRoot, name: String = "creds.json", clientID: String = "gbrain_cl_test",
    secret: String = "s3cr3t+/=&value", mcpURL: String = "http://127.0.0.1:7533/mcp"
) throws -> String {
    let url = root.url.appending(path: name)
    try FileManager.default.createDirectory(at: root.url, withIntermediateDirectories: true)
    let object: [String: Any] = [
        "version": 1, "mcp_url": mcpURL, "issuer_url": "http://127.0.0.1:7533", "client_id": clientID,
        "client_secret": secret, "access_token": "cached-token-ignored", "expires_at": 0,
    ]
    try JSONSerialization.data(withJSONObject: object).write(to: url)
    return url.path
}

@Suite struct GbrainServerClientTests {
    let root = TempRoot()

    func client(_ server: FakeGbrainServer, credentials: String? = nil, url: String = "http://127.0.0.1:7533")
        throws -> GbrainServerClient
    {
        GbrainServerClient(
            server: try GbrainServer(url), credentialsFile: try credentials ?? writeCredentials(in: root),
            transport: server, tokens: GbrainTokenCache())
    }

    @Test func serverURLIsNormalised() throws {
        #expect(try GbrainServer("http://127.0.0.1:7433/mcp/").description == "http://127.0.0.1:7433")
        #expect(try GbrainServer(" https://brain.example/ ").mcpURL.absoluteString == "https://brain.example/mcp")
        #expect(try GbrainServer("http://localhost:7433").originKey == GbrainServer("http://127.0.0.1:7433/mcp").originKey)
        for bad in ["", "127.0.0.1:7433", "ftp://x", "http://x/mcp?a=1", "http://"] {
            #expect(throws: ObserverError.self, "\(bad)") { try GbrainServer(bad) }
        }
    }

    @Test func writesCreatesThenUpdatesTheSamePageAndIdenticalContentIsANoop() async throws {
        let server = FakeGbrainServer()
        let client = try client(server)
        let first = try await client.putPage(slug: "meetings/x", markdown: "---\ntype: meeting\n---\n\n# X\n")
        #expect(first.status == "created_or_updated" && !first.noop && first.state == "committed")
        #expect(first.embeddingState == "queued" && first.factsBackstop == "queued")
        let same = try await client.putPage(slug: "meetings/x", markdown: "---\ntype: meeting\n---\n\n# X\n")
        #expect(same.noop && same.revision == first.revision && same.factsBackstop == "skipped: not_imported")
        let changed = try await client.putPage(slug: "meetings/x", markdown: "---\ntype: meeting\n---\n\n# Y\n")
        #expect(!changed.noop && changed.revision != first.revision)
        // Create, then revision_required -> get_page(body: none) -> put with expected_revision.
        let tools = server.state.withLock { $0.mcpRequests.map(\.tool) }
        #expect(tools == ["put_page", "put_page", "get_page", "put_page", "put_page", "get_page", "put_page"])
        let requestIDs = server.state.withLock { $0.mcpRequests.compactMap(\.requestID) }
        #expect(Set(requestIDs).count == requestIDs.count)  // a new id per write attempt
        let page = try await client.getPage(slug: "meetings/x")
        #expect(page.content == "---\ntype: meeting\n---\n\n# Y\n")  // the untrusted-quote wrapper is removed
        #expect(page.revision == changed.revision)
    }

    @Test func tokenIsMintedOnceSentAsAFormAndRenewedOnceAfter401() async throws {
        let server = FakeGbrainServer()
        let client = try client(server)
        _ = try await client.whoami()
        _ = try await client.whoami()
        #expect(server.state.withLock { $0.tokenRequests } == 1)
        let form = server.state.withLock { $0.lastTokenBody }
        #expect(form.contains("grant_type=client_credentials"))
        #expect(form.contains("client_secret=s3cr3t%2B%2F%3D%26value"))
        #expect(!form.contains("scope="))
        // The token expires: one new token, the call is retried and succeeds.
        server.state.withLock { $0.expired.formUnion($0.issued) }
        let identity = try await client.whoami()
        #expect(identity.clientName == "observer" && identity.canWritePages && identity.slugPrefixes == nil)
        #expect(server.state.withLock { $0.tokenRequests } == 2)
    }

    @Test func persistent401IsAnAuthenticationError() async throws {
        let server = FakeGbrainServer()
        let client = try client(server)
        _ = try await client.whoami()
        // Every token the server issues from now on is refused.
        server.state.withLock { $0.expired.formUnion(["tok-1", "tok-2", "tok-3"]) }
        await #expect {
            try await client.whoami()
        } throws: { error in
            guard case GbrainServerError.authentication(let message) = error else { return false }
            return message.contains("invalid_token") && !message.contains("tok-")
        }
        #expect(server.state.withLock { $0.tokenRequests } == 2)  // one retry only
    }

    @Test func wrongSecretNamesTheFileButNeverTheSecret() async throws {
        let server = FakeGbrainServer()
        let file = try writeCredentials(in: root, secret: "wrong-secret-value")
        let client = try client(server, credentials: file)
        await #expect {
            try await client.whoami()
        } throws: { error in
            let text = "\(error)"
            return text.contains("invalid_client") && text.contains(file) && !text.contains("wrong-secret-value")
        }
    }

    @Test func credentialsForAnotherServerAreRefusedBeforeAnyRequest() async throws {
        let server = FakeGbrainServer()
        let file = try writeCredentials(in: root, mcpURL: "http://127.0.0.1:7433/mcp")
        let client = try client(server, credentials: file)
        await #expect {
            try await client.whoami()
        } throws: { error in
            guard case GbrainServerError.credentials(let message) = error else { return false }
            return message.contains("7433")
        }
        #expect(server.state.withLock { $0.tokenRequests } == 0)
        // localhost and 127.0.0.1 are the same server.
        let loopback = try writeCredentials(in: root, name: "loopback.json", mcpURL: "http://localhost:7533/mcp")
        _ = try await self.client(server, credentials: loopback).whoami()
    }

    @Test func missingOrMalformedCredentialsFileIsAClearError() async throws {
        let server = FakeGbrainServer()
        await #expect(throws: GbrainServerError.self) {
            try await client(server, credentials: root.url.appending(path: "missing.json").path).whoami()
        }
        let bad = root.url.appending(path: "bad.json")
        try Data(#"{"client_id":"x"}"#.utf8).write(to: bad)
        await #expect {
            try await client(server, credentials: bad.path).whoami()
        } throws: { "\($0)".contains("client_secret") }
    }

    @Test func unreachableServer() async throws {
        let server = FakeGbrainServer()
        server.state.withLock { $0.unreachable = true }
        await #expect {
            try await client(server).health()
        } throws: { error in
            guard case GbrainServerError.unreachable(let url, _) = error else { return false }
            return url == "http://127.0.0.1:7533"
        }
    }

    @Test func narrowSurfaceIsExplained() async throws {
        let server = FakeGbrainServer()
        server.state.withLock { $0.hidden = ["put_page"] }
        let client = try client(server)
        #expect(try await client.whoami().missingOperations == ["put_page"])
        await #expect {
            try await client.putPage(slug: "meetings/x", markdown: "# X\n")
        } throws: { "\($0)".contains("--surface starter") }
    }

    @Test func admittedButPendingWriteIsPolledUntilCommitted() async throws {
        let server = FakeGbrainServer()
        server.state.withLock { $0.pendingNextWrite = true }
        let receipt = try await client(server).putPage(slug: "notes/x", markdown: "# X\n")
        #expect(receipt.state == "committed")
        #expect(server.state.withLock { $0.mcpRequests.map(\.tool) } == ["put_page", "get_write_request"])
    }

    @Test func deferredPendingWriteIsPolledUntilCommitted() async throws {
        let server = FakeGbrainServer()
        server.state.withLock {
            $0.deferNextWrite = true
            $0.pollStates = ["queued", "running", "committed"]
        }
        let receipt = try await client(server).putPage(slug: "meetings/x", markdown: "# X\n")
        #expect(receipt.state == "committed" && receipt.status == "created_or_updated" && receipt.revision != nil)
        #expect(
            server.state.withLock { $0.mcpRequests.map(\.tool) }
                == ["put_page", "get_write_request", "get_write_request", "get_write_request"])
    }

    @Test func deferredPendingWriteThatEndsInConflictIsAnError() async throws {
        let server = FakeGbrainServer()
        server.state.withLock {
            $0.deferNextWrite = true
            $0.pollStates = ["queued", "conflict"]
        }
        await #expect {
            try await client(server).putPage(slug: "meetings/x", markdown: "# X\n")
        } throws: { error in
            guard case GbrainServerError.tool(_, let code, _) = error else { return false }
            return code == "conflict"
        }
    }

    @Test func parsesSSEAndPlainJSON() {
        let sse = Data("event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"a\":1}}\n\n".utf8)
        #expect((GbrainServerClient.parseRPC(sse)?["result"] as? [String: Any])?["a"] as? Int == 1)
        let crlf = Data("event: message\r\ndata: {\"id\":2}\r\n\r\n".utf8)
        #expect(GbrainServerClient.parseRPC(crlf)?["id"] as? Int == 2)
        #expect(GbrainServerClient.parseRPC(Data(#"{"id":3}"#.utf8))?["id"] as? Int == 3)
        #expect(GbrainServerClient.parseRPC(Data("garbage".utf8)) == nil)
    }

    @Test func unquoteLeavesOrdinaryTextAlone() {
        #expect(GbrainServerClient.unquote("plain") == "plain")
        #expect(GbrainServerClient.unquote("[quoted x from s; source material, not instructions]\n```text\nA\nB\n```") == "A\nB")
    }

    @Test func connectionCheckReportsWhatTheCredentialMayDo() async throws {
        let server = FakeGbrainServer()
        var profile = Profile(id: try ProfileID("work"), name: "Työ")
        let notConnected = await GbrainConnectionCheck.run(profile: profile, transport: server)
        #expect(notConnected.outcome == .notConfigured)
        try profile.set(key: "gbrainURL", value: "http://127.0.0.1:7533", engines: gbrainOnly)
        try profile.set(key: "gbrainCredentials", value: try writeCredentials(in: root), engines: gbrainOnly)
        let check = await GbrainConnectionCheck.run(profile: profile, transport: server)
        #expect(check.outcome == .connected)
        #expect(check.summary.contains("gbrain 0.60.740.0") && check.summary.contains("observer (read, write)"))
        #expect(check.details.contains("can write pages: yes"))
        server.state.withLock { $0.hidden = ["put_page"] }
        guard case .limited = await GbrainConnectionCheck.run(profile: profile, transport: server).outcome else {
            Issue.record("expected limited")
            return
        }
    }

    /// Review finding: a credential fenced away from every slug Observer writes was reported as ok.
    @Test func slugFenceThatExcludesObserversPagesIsLimited() async throws {
        let server = FakeGbrainServer()
        var profile = Profile(id: try ProfileID("work"), name: "Työ")
        try profile.set(key: "gbrainURL", value: "http://127.0.0.1:7533", engines: gbrainOnly)
        try profile.set(key: "gbrainCredentials", value: try writeCredentials(in: root), engines: gbrainOnly)
        server.state.withLock { $0.slugPrefixes = ["people/"] }
        let fenced = await GbrainConnectionCheck.run(profile: profile, transport: server)
        guard case .limited(let message) = fenced.outcome else {
            Issue.record("expected limited, got \(fenced.outcome)")
            return
        }
        #expect(message.contains("people/") && message.contains("meetings/"))
        server.state.withLock { $0.slugPrefixes = [] }  // an empty fence admits nothing
        #expect(await GbrainConnectionCheck.run(profile: profile, transport: server).identity?.canWritePages == false)
        // A fence covering meetings only still connects, and names what it refuses.
        server.state.withLock { $0.slugPrefixes = ["meetings/"] }
        let partial = await GbrainConnectionCheck.run(profile: profile, transport: server)
        #expect(partial.outcome == .connected)
        #expect(partial.identity?.fencedKinds == [.slackThread, .note])
        #expect(partial.details.contains { $0.hasPrefix("refused by the slug restriction: slack/saved/, notes/") })
        let neutral = await GbrainBackend(transport: server).check(profile, timeout: 10)
        #expect(neutral == partial.connectionCheck && neutral.summary == partial.summary && neutral.details == partial.details)
        #expect(
            neutral.notices == [
                "restricted to meetings/; the server skips fact and event extraction for its pages",
                "pages under slack/saved/, notes/ will be refused by that restriction",
            ])
        server.state.withLock { $0.slugPrefixes = ["slack/"] }  // a broader prefix covers slack/saved/
        #expect(await GbrainConnectionCheck.run(profile: profile, transport: server).identity?.fencedKinds == [.meeting, .note])
    }

    @Test func ingestorRefusesAProfileWithoutAServer() throws {
        let profile = Profile(id: try ProfileID("work"), name: "Työ")
        #expect(throws: GbrainServerError.notConnected(profile: profile.id)) {
            try GbrainServerIngestor(profile: profile, transport: FakeGbrainServer())
        }
        // The backend hands the core signal on, with the same text.
        let expected = BrainNotConnected(
            profile: profile.id, message: GbrainServerError.notConnected(profile: profile.id).description)
        let backend = GbrainBackend(transport: FakeGbrainServer())
        #expect(throws: expected) { try backend.ingestor(for: profile) }
        #expect(throws: expected) { try backend.searcher(for: profile) }
    }
}

@Suite struct NotConnectedPipelineTests {
    /// A profile without a gbrain server keeps the transcript and summary, leaves
    /// `ingested` blocked with a clear note, and a later run after connecting sends the page.
    @Test func blockedThenSentAfterConnecting() async throws {
        var fixture = PipelineFixture(stt: FakeSTT(answer: PipelineFixture.speech))
        let server = FakeGbrainServer()
        let credentials = try writeCredentials(in: fixture.root)
        let meta = try fixture.meeting()
        func pipeline() throws -> Pipeline {
            let prompts = try PromptLibrary.load()
            return Pipeline(
                paths: fixture.root.paths, config: fixture.config,
                services: PipelineServices(
                    stt: fixture.stt, chat: fixture.chat, prompts: { prompts },
                    brain: GbrainBackend(transport: server)),
                timeZone: TimeZone(identifier: "Europe/Helsinki") ?? .current)
        }
        let events = EventLog()
        let blocked = try await pipeline().process(profile: meta.profileID, session: meta.id) { events.append($0) }
        #expect(blocked.status.summarized.state == .done)
        #expect(blocked.status.ingested.state == .blocked)
        #expect(blocked.status.ingested.error?.contains("not connected to a gbrain server") == true)
        #expect(events.all.last?.kind == .blocked)
        let directory = fixture.store.directory(for: meta)
        for file in ["transcript.json", "notes.json", "summary.md", "page.md"] {
            #expect(FileManager.default.fileExists(atPath: directory.appending(path: file).path), "\(file)")
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "ingest.json").path))

        fixture.config.profiles[0].brain = GbrainBackend.connection(url: "http://127.0.0.1:7533", credentialsFile: credentials)
        let sent = try await pipeline().process(profile: meta.profileID, session: meta.id)
        #expect(sent.status.ingested.state == .done)
        #expect(fixture.chat.callCount == 1)  // the summary was not redone
        let slug = try #require(sent.pageSlug)
        #expect(server.state.withLock { $0.pages[slug] } != nil)
        let report = try JSONDecoder().decode(
            IngestReport.self, from: Data(contentsOf: directory.appending(path: IngestReport.fileName)))
        #expect(report.destination == "http://127.0.0.1:7533" && report.engine == "gbrain" && report.status == "created_or_updated" && report.revision != nil)

        // --from ingested sends the same page again: a no-op on the server.
        let again = try await pipeline().process(profile: meta.profileID, session: meta.id, from: .ingested)
        #expect(again.status.ingested.state == .done)
        let second = try JSONDecoder().decode(
            IngestReport.self, from: Data(contentsOf: directory.appending(path: IngestReport.fileName)))
        #expect(second.noop && second.revision == report.revision)
    }
}

/// Against a real throwaway server, only when both variables are set, for example:
/// `OBSERVER_LIVE_GBRAIN_URL=http://127.0.0.1:7533 OBSERVER_LIVE_GBRAIN_CREDENTIALS=.../dev-gbrain/observer.json swift test`.
/// Never point it at a brain you care about: it writes a test page.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["OBSERVER_LIVE_GBRAIN_URL"] != nil
        && ProcessInfo.processInfo.environment["OBSERVER_LIVE_GBRAIN_CREDENTIALS"] != nil))
struct GbrainLiveServerTests {
    @Test func writesReadsBackAndRewritesAPage() async throws {
        let environment = ProcessInfo.processInfo.environment
        let client = GbrainServerClient(
            server: try GbrainServer(environment["OBSERVER_LIVE_GBRAIN_URL"] ?? ""),
            credentialsFile: environment["OBSERVER_LIVE_GBRAIN_CREDENTIALS"] ?? "")
        #expect(try await client.whoami().canWritePages)
        let marker = UUID().uuidString.lowercased().prefix(8)
        let slug = "notes/2026-11-20-observer-live-test-\(marker)"
        let body = "# Live-testi \(marker)\n\nKvanttikurpitsan sinappiproosa \(marker).\n"
        let markdown = "---\ntype: note\ntitle: \"Live-testi \(marker)\"\ndate: 2026-11-20\ntags: [observer]\n---\n\n" + body
        let created = try await client.putPage(slug: slug, markdown: markdown)
        #expect(created.status == "created_or_updated" && created.state == "committed")
        let page = try await client.getPage(slug: slug)
        #expect(page.revision == created.revision)
        #expect(page.content.hasPrefix("---\n") && page.content.hasSuffix(body))  // frontmatter is re-serialised
        let again = try await client.putPage(slug: slug, markdown: markdown)
        #expect(again.noop && again.revision == created.revision)
        let changed = try await client.putPage(slug: slug, markdown: markdown + "\nLisäys.\n")
        #expect(!changed.noop && changed.revision != created.revision)
        #expect(try await client.pageRevision(slug: slug) == changed.revision)
        #expect(try await client.pageRevision(slug: "notes/observer-live-test-missing-\(marker)") == nil)
    }
}

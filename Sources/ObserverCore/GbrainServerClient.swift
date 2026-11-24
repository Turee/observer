import Foundation
import Synchronization

/// The address of a gbrain server (`gbrain serve --http`) a profile writes to.
///
/// Built from what the user types: `http://127.0.0.1:7433`, with or without a
/// trailing `/` or `/mcp`. Every endpoint Observer uses hangs off ``baseURL``:
/// `/health` (no authentication), `/token` (OAuth client credentials) and
/// `/mcp` (stateless MCP over HTTP).
public struct GbrainServer: Sendable, Equatable, CustomStringConvertible {
    /// The server's base URL, without a trailing `/` or `/mcp`.
    public let baseURL: URL

    /// Parses a server URL. Throws ``ObserverError/invalidValue(_:)`` unless it
    /// is an `http` or `https` URL with a host and no query or fragment.
    public init(_ text: String) throws {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed.lowercased().hasSuffix("/mcp") { trimmed.removeLast(4) }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
            let host = url.host(), !host.isEmpty, url.query() == nil, url.fragment() == nil
        else {
            throw ObserverError.invalidValue("gbrain server URL must be http(s)://host[:port]: \(text)")
        }
        baseURL = url
    }

    public var mcpURL: URL { baseURL.appending(path: "mcp") }
    public var tokenURL: URL { baseURL.appending(path: "token") }
    public var healthURL: URL { baseURL.appending(path: "health") }
    public var description: String { baseURL.absoluteString }

    /// Scheme, host and port, with the loopback names `localhost`, `127.0.0.1`
    /// and `::1` treated as one host, so a credential granted for
    /// `http://localhost:7433/mcp` matches a profile that says `http://127.0.0.1:7433`.
    var originKey: String { Self.originKey(baseURL) }

    static func originKey(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        var host = (url.host() ?? "").lowercased()
        if ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) { host = "loopback" }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    /// A normalised form for comparing two configured server URLs.
    public var identityKey: String { originKey + baseURL.path().lowercased() }
}

/// The machine credential a profile uses, read from the file that
/// `gbrain mcp grant ... --credentials-out FILE` writes.
///
/// Only `client_id`, `client_secret` and `mcp_url` are used; the cached
/// `access_token` in the file is ignored (Observer always mints its own). The
/// secret is read at the point of use, never logged, and never part of a
/// description or error message.
struct GbrainCredentials: Sendable, CustomStringConvertible {
    let path: String
    let clientID: String
    let clientSecret: String
    let mcpURL: URL?

    var description: String { "gbrain credentials \(clientID) from \(path)" }

    /// Reads and validates the credentials file at `path` (a leading `~` is expanded).
    static func load(_ path: String) throws -> GbrainCredentials {
        let resolved = expandTilde(path)
        guard let data = FileManager.default.contents(atPath: resolved) else {
            throw GbrainServerError.credentials("the credentials file \(resolved) is missing or not readable")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GbrainServerError.credentials("the credentials file \(resolved) is not JSON")
        }
        guard let clientID = object["client_id"] as? String, !clientID.isEmpty,
            let secret = object["client_secret"] as? String, !secret.isEmpty
        else {
            throw GbrainServerError.credentials(
                "the credentials file \(resolved) has no client_id and client_secret "
                    + "(write it with `gbrain mcp grant ... --harness generic --credentials-out FILE`)")
        }
        let mcpURL = (object["mcp_url"] as? String).flatMap(URL.init(string:))
        return GbrainCredentials(path: resolved, clientID: clientID, clientSecret: secret, mcpURL: mcpURL)
    }

    /// The credential's server as a comparable origin (see ``GbrainServer/originKey``).
    var serverOriginKey: String? { mcpURL.map(GbrainServer.originKey) }
}

/// What can go wrong when talking to a gbrain server. Messages never contain
/// a secret or a token.
public enum GbrainServerError: Error, Equatable, CustomStringConvertible, LocalizedError {
    /// The profile has no server URL or credentials file configured.
    case notConnected(profile: ProfileID)
    /// The credentials file is missing, unreadable, malformed or for another server.
    case credentials(String)
    /// The server could not be reached.
    case unreachable(url: String, detail: String)
    /// The server refused the credential or the token.
    case authentication(String)
    /// A tool call failed; `code` is gbrain's error code (for example `unknown_tool`).
    case tool(name: String, code: String, message: String)
    /// The server answered something Observer does not understand.
    case protocolError(String)

    public var description: String {
        switch self {
        case .notConnected(let profile):
            "profile \(profile) is not connected to a gbrain server: set its server URL and credentials file "
                + "(observer profiles set \(profile) --gbrain-url URL --gbrain-credentials FILE, or Settings › Profiles), "
                + "then retry"
        case .credentials(let message): message
        case .unreachable(let url, let detail): "gbrain server \(url) is not reachable (\(detail))"
        case .authentication(let message): message
        case .tool(let name, let code, let message):
            if code == "unknown_tool" || code == "unknown_operation" {
                "the gbrain server does not offer \(name) to this client (\(message)); "
                    + "the server must run with `--surface starter` or `--surface full`, not `verbs`"
            } else {
                "gbrain \(name) failed: \(code): \(message)"
            }
        case .protocolError(let message): "unexpected answer from the gbrain server: \(message)"
        }
    }

    public var errorDescription: String? { description }
}

/// Access tokens minted with client credentials, kept in memory only (never on
/// disk) and shared by every client in the process, keyed by token endpoint
/// and client id.
public final class GbrainTokenCache: Sendable {
    public static let shared = GbrainTokenCache()
    private let tokens = Mutex<[String: (token: String, expires: Date)]>([:])

    public init() {}

    func token(for key: String, now: Date = Date()) -> String? {
        tokens.withLock { table in
            guard let entry = table[key], entry.expires > now else { return nil }
            return entry.token
        }
    }

    func store(_ token: String, expires: Date, for key: String) {
        tokens.withLock { $0[key] = (token, expires) }
    }

    func invalidate(_ key: String) {
        _ = tokens.withLock { $0.removeValue(forKey: key) }
    }
}

/// What the server's `whoami` says about the credential.
public struct GbrainIdentity: Sendable, Equatable {
    public var clientID: String
    public var clientName: String?
    /// The grant profile, for example `memory-writer`.
    public var grantProfile: String?
    public var scopes: [String]
    /// The server's tool surface ceiling (`verbs`, `starter`, `full`).
    public var surface: String?
    public var writeSource: String?
    public var readSources: [String]
    /// Slug prefixes the client may write under; nil = no restriction.
    public var slugPrefixes: [String]?
    /// Operations this client can call on this server.
    public var availableOperations: [String]

    public init(
        clientID: String, clientName: String? = nil, grantProfile: String? = nil, scopes: [String] = [],
        surface: String? = nil, writeSource: String? = nil, readSources: [String] = [], slugPrefixes: [String]? = nil,
        availableOperations: [String] = []
    ) {
        self.clientID = clientID
        self.clientName = clientName
        self.grantProfile = grantProfile
        self.scopes = scopes
        self.surface = surface
        self.writeSource = writeSource
        self.readSources = readSources
        self.slugPrefixes = slugPrefixes
        self.availableOperations = availableOperations
    }

    /// The operations Observer needs: `put_page` to write and `get_page` to find a page's revision.
    public static let requiredOperations = ["put_page", "get_page"]

    /// Required operations this credential cannot call on this server.
    public var missingOperations: [String] { Self.requiredOperations.filter { !availableOperations.contains($0) } }
    /// True when the credential may call the operations Observer needs and its
    /// slug fence (if any) admits at least one kind of page Observer writes.
    public var canWritePages: Bool { missingOperations.isEmpty && !fencedKinds.elementsEqual(SessionKind.allCases) }

    /// Session kinds whose pages the credential's slug fence refuses. The
    /// server admits a slug when it starts with one of the bound prefixes (an
    /// empty list admits nothing); no fence admits everything.
    public var fencedKinds: [SessionKind] {
        guard let prefixes = slugPrefixes else { return [] }
        return SessionKind.allCases.filter { kind in
            let root = PageRenderer.slugRoot(for: kind)
            return !prefixes.contains { !$0.isEmpty && root.hasPrefix($0) }
        }
    }

    init(json: [String: Any]) {
        clientID = json["client_id"] as? String ?? ""
        clientName = json["client_name"] as? String
        grantProfile = json["profile"] as? String
        scopes = json["scopes"] as? [String] ?? []
        surface = json["surface"] as? String
        writeSource = json["write_source"] as? String
        readSources = json["read_sources"] as? [String] ?? []
        slugPrefixes = (json["direct_write"] as? [String: Any])?["prefixes"] as? [String]
        availableOperations = json["available_operations"] as? [String] ?? []
    }
}

/// `GET /health` of a gbrain server.
public struct GbrainHealth: Sendable, Equatable {
    public var status: String
    public var version: String?
    public var engine: String?

    public init(status: String, version: String? = nil, engine: String? = nil) {
        self.status = status
        self.version = version
        self.engine = engine
    }
}

/// The outcome of writing a page.
public struct GbrainWriteReceipt: Sendable, Equatable {
    public var slug: String
    /// `created_or_updated`, or `skipped` for identical content.
    public var status: String?
    /// True when the content was identical and nothing changed.
    public var noop: Bool
    public var revision: String?
    public var requestID: String
    /// The write request's state, `committed` once durable.
    public var state: String?
    /// The server's embedding state for the page, for example `queued`.
    public var embeddingState: String?
    /// What the server's fact extraction does with the page, for example `queued` or `skipped: not_imported`.
    public var factsBackstop: String?
}

/// A narrow client for one gbrain server: OAuth client credentials, then
/// stateless MCP `tools/call` over HTTP. It writes a page (reading only the
/// page's current revision) and asks the server what the credential may do.
/// Nothing else.
///
/// - Tokens come from `POST /token` (`grant_type=client_credentials`), are
///   cached in memory until shortly before they expire (``GbrainTokenCache``),
///   and are minted once more and the call retried once when the server answers
///   401.
/// - Every MCP request is one JSON-RPC object, `Accept: application/json,
///   text/event-stream`; the answer is an SSE frame whose last `data:` line is
///   the JSON-RPC response. No session id and no `initialize` are needed.
/// - Tool errors come back as `result.isError` with a JSON text; they become
///   ``GbrainServerError/tool(name:code:message:)``.
public struct GbrainServerClient: Sendable {
    public let server: GbrainServer
    public let credentialsFile: String
    private let transport: any HTTPTransport
    private let timeout: TimeInterval
    private let tokens: GbrainTokenCache

    /// - Parameters:
    ///   - credentialsFile: path of the JSON file from `gbrain mcp grant --credentials-out`; read on every token request.
    ///   - timeout: seconds allowed for each HTTP request.
    public init(
        server: GbrainServer, credentialsFile: String, transport: any HTTPTransport = URLSessionTransport(),
        timeout: TimeInterval = 60, tokens: GbrainTokenCache = .shared
    ) {
        self.server = server
        self.credentialsFile = credentialsFile
        self.transport = transport
        self.timeout = timeout
        self.tokens = tokens
    }

    /// The client for a connected profile; throws ``GbrainServerError/notConnected(profile:)`` otherwise.
    /// - Parameter timeout: seconds allowed for each HTTP request.
    public init(profile: Profile, transport: any HTTPTransport = URLSessionTransport(), timeout: TimeInterval = 60) throws {
        guard let url = profile.gbrainURL, let file = profile.gbrainCredentialsFile else {
            throw GbrainServerError.notConnected(profile: profile.id)
        }
        self.init(server: try GbrainServer(url), credentialsFile: file, transport: transport, timeout: timeout)
    }

    // MARK: Calls

    /// `GET /health` (no authentication).
    public func health() async throws -> GbrainHealth {
        var request = URLRequest(url: server.healthURL, timeoutInterval: min(timeout, 10))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await send(request)
        guard response.isSuccess, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let status = object["status"] as? String
        else {
            throw GbrainServerError.protocolError("GET /health answered HTTP \(response.statusCode)")
        }
        return GbrainHealth(status: status, version: object["version"] as? String, engine: object["engine"] as? String)
    }

    /// `whoami`: who the credential is and what it may call on this server.
    public func whoami() async throws -> GbrainIdentity {
        GbrainIdentity(json: try await callTool("whoami", [:]) as? [String: Any] ?? [:])
    }

    /// Writes `markdown` (complete, with frontmatter) as the page `slug`,
    /// replacing what is there. Identical content is a no-op on the server.
    ///
    /// First a create without a revision; if the page exists
    /// (`revision_required`), its current revision is read and the write is
    /// sent again with it (a `revision_conflict` from a concurrent writer
    /// repeats that, at most three times). A write the server admits but has not
    /// committed yet is polled with `get_write_request` until it settles.
    public func putPage(slug: String, markdown: String) async throws -> GbrainWriteReceipt {
        var expectedRevision: String?
        for attempt in 1...4 {
            let requestID = UUID().uuidString.lowercased()
            var arguments: [String: Any] = ["slug": slug, "content": markdown, "request_id": requestID]
            if let expectedRevision { arguments["expected_revision"] = expectedRevision }
            do {
                let result = try await callTool("put_page", arguments) as? [String: Any] ?? [:]
                return try await settle(result, slug: slug, requestID: requestID)
            } catch GbrainServerError.tool(_, let code, let message)
                where (code == "revision_required" || code == "revision_conflict") && attempt < 4
            {
                guard let revision = try await pageRevision(slug: slug) else {
                    throw GbrainServerError.tool(name: "put_page", code: code, message: message)
                }
                expectedRevision = revision
            } catch ToolFailure.pending(let receipt) {
                let object = (try? JSONSerialization.jsonObject(with: receipt)) as? [String: Any] ?? [:]
                return try await settle(object, slug: slug, requestID: requestID)
            }
        }
        throw GbrainServerError.tool(name: "put_page", code: "revision_conflict", message: "the page kept changing")
    }

    /// The page's current revision, or nil when it does not exist.
    public func pageRevision(slug: String) async throws -> String? {
        do {
            let page = try await callTool("get_page", ["slug": slug, "body": "none"]) as? [String: Any]
            return page?["revision"] as? String
        } catch GbrainServerError.tool(_, let code, _) where code == "page_not_found" || code == "not_found" {
            return nil
        }
    }

    // MARK: Write settlement

    /// A write the server admitted but has not committed; carries its receipt as JSON.
    private enum ToolFailure: Error { case pending(Data) }

    /// Turns a put_page answer into a receipt, polling `get_write_request`
    /// while the write request is not terminal.
    ///
    /// The server reports an uncommitted write in three shapes: a top-level
    /// `state`, a `write_request` receipt (a `write_pending` error), or a
    /// successful `status: "pending"` answer whose receipt is under `receipt`
    /// (a write deferred behind a refresh barrier). A pending answer, or any
    /// answer that names a state, yields a receipt only once the state is
    /// `committed`; any other final state, or no final state within 120 s,
    /// throws, so the caller never records an uncommitted write as done.
    private func settle(_ first: [String: Any], slug: String, requestID: String) async throws -> GbrainWriteReceipt {
        var result = first
        // Lift the nested receipt's fields (state, revision, retry_after_ms) without overriding top-level ones.
        for key in ["receipt", "write_request"] {
            if let nested = result[key] as? [String: Any] { result.merge(nested) { current, _ in current } }
        }
        let deferred = (result["status"] as? String) == "pending"
        if deferred {
            // The pending status describes the admission, not the outcome.
            result["status"] = nil
            if result["state"] == nil { result["state"] = "queued" }
        }
        let deadline = Date().addingTimeInterval(120)
        let terminal: Set<String> = ["committed", "conflict", "failed", "cancelled"]
        while let state = result["state"] as? String, !terminal.contains(state) {
            guard Date() < deadline else {
                throw GbrainServerError.tool(
                    name: "put_page", code: "write_pending",
                    message: "the server accepted the write but had not committed it after 120 s (state \(state))")
            }
            let wait = (result["retry_after_ms"] as? Int) ?? 1000
            try await Task.sleep(for: .milliseconds(min(max(wait, 250), 10_000)))
            let receipt = try await callTool("get_write_request", ["request_id": requestID]) as? [String: Any] ?? [:]
            guard receipt["state"] is String else {
                throw GbrainServerError.protocolError("get_write_request: the receipt has no state")
            }
            result.merge(receipt) { _, new in new }
        }
        if let state = result["state"] as? String, state != "committed" {
            throw GbrainServerError.tool(name: "put_page", code: state, message: "the write ended as \(state)")
        }
        if deferred, result["status"] == nil {
            result["status"] = "created_or_updated"
        }
        var facts: String?
        if let backstop = result["facts_backstop"] as? [String: Any] {
            if backstop["queued"] as? Bool == true {
                facts = "queued"
            } else if let skipped = backstop["skipped"] {
                facts = "skipped: \(skipped)"
            }
        }
        return GbrainWriteReceipt(
            slug: result["slug"] as? String ?? slug, status: result["status"] as? String,
            noop: result["noop"] as? Bool ?? false, revision: result["revision"] as? String,
            requestID: result["request_id"] as? String ?? requestID, state: result["state"] as? String,
            embeddingState: result["embedding_state"] as? String, factsBackstop: facts)
    }

    // MARK: MCP

    /// Calls a tool and returns its result: the JSON in `content[0].text`
    /// (an object or array), or the text itself when it is not JSON.
    func callTool(_ name: String, _ arguments: [String: Any]) async throws -> Any {
        let body: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments],
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        let response = try await postMCP(payload)
        if let error = response["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "JSON-RPC error"
            throw GbrainServerError.protocolError("\(name): \(message)")
        }
        guard let result = response["result"] as? [String: Any] else {
            throw GbrainServerError.protocolError("\(name): no result")
        }
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        let parsed = (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) ?? text
        if result["isError"] as? Bool == true {
            let object = parsed as? [String: Any] ?? [:]
            if let receipt = object["write_request"] as? [String: Any],
                (object["code"] as? String) == "write_pending" || (object["write_error"] as? String) == "write_pending"
            {
                throw ToolFailure.pending((try? JSONSerialization.data(withJSONObject: receipt)) ?? Data())
            }
            let code = object["code"] as? String ?? object["error"] as? String ?? "error"
            let message = object["message"] as? String ?? (parsed as? String) ?? "failed"
            throw GbrainServerError.tool(name: name, code: code, message: message)
        }
        return parsed
    }

    /// POSTs one JSON-RPC request to `/mcp` with a bearer token; on 401 mints a
    /// new token and tries once more.
    private func postMCP(_ payload: Data) async throws -> [String: Any] {
        let credentials = try loadCredentials()
        var retried = false
        while true {
            let token = try await accessToken(credentials, fresh: retried)
            var request = URLRequest(url: server.mcpURL, timeoutInterval: timeout)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.httpBody = payload
            let (data, response) = try await send(request)
            if response.statusCode == 401 || response.statusCode == 403 {
                tokens.invalidate(cacheKey(credentials))
                if response.statusCode == 401, !retried {
                    retried = true
                    continue
                }
                let (code, detail) = Self.oauthError(data)
                throw GbrainServerError.authentication(
                    "the gbrain server refused the token for client \(credentials.clientID) "
                        + "(HTTP \(response.statusCode) \(code): \(detail))")
            }
            guard response.isSuccess else {
                throw GbrainServerError.protocolError("POST /mcp answered HTTP \(response.statusCode): \(bodySnippet(data, limit: 300))")
            }
            guard let object = Self.parseRPC(data) else {
                throw GbrainServerError.protocolError("POST /mcp answer is not a JSON-RPC response")
            }
            return object
        }
    }

    /// The JSON-RPC response in an SSE stream (the last `data:` line) or in a plain JSON body.
    static func parseRPC(_ data: Data) -> [String: Any]? {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return object }
        // "\r\n" is one Character in Swift, so normalise line ends before splitting.
        let text = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var last: String?
        var current: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("data:") {
                current.append(String(line.dropFirst(5).drop(while: { $0 == " " })))
            } else if line.isEmpty, !current.isEmpty {
                last = current.joined(separator: "\n")
                current = []
            }
        }
        if !current.isEmpty { last = current.joined(separator: "\n") }
        guard let last else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any]
    }

    // MARK: OAuth

    private func loadCredentials() throws -> GbrainCredentials {
        let credentials = try GbrainCredentials.load(credentialsFile)
        if let origin = credentials.serverOriginKey, origin != server.originKey {
            throw GbrainServerError.credentials(
                "the credentials in \(credentials.path) were issued for \(credentials.mcpURL?.absoluteString ?? "?"), "
                    + "not for \(server): use the credential granted on this server")
        }
        return credentials
    }

    private func cacheKey(_ credentials: GbrainCredentials) -> String {
        "\(server.tokenURL.absoluteString)|\(credentials.clientID)"
    }

    /// A cached token, or a new one from `POST /token` (cached until 60 s before it expires).
    private func accessToken(_ credentials: GbrainCredentials, fresh: Bool) async throws -> String {
        let key = cacheKey(credentials)
        if !fresh, let token = tokens.token(for: key) { return token }
        var request = URLRequest(url: server.tokenURL, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // No scope parameter: the server issues the grant's scopes (asking for more
        // returns a token with none).
        request.httpBody = Data(
            Self.formEncode([
                ("grant_type", "client_credentials"), ("client_id", credentials.clientID),
                ("client_secret", credentials.clientSecret),
            ]).utf8)
        let (data, response) = try await send(request)
        guard response.isSuccess else {
            let (code, detail) = Self.oauthError(data)
            if response.statusCode == 401 || response.statusCode == 400 || response.statusCode == 403 {
                throw GbrainServerError.authentication(
                    "the gbrain server \(server) rejected the credential in \(credentials.path) (\(code): \(detail)); "
                        + "it may have been revoked or granted on another server")
            }
            throw GbrainServerError.protocolError("POST /token answered HTTP \(response.statusCode) (\(code))")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let token = object["access_token"] as? String, !token.isEmpty
        else {
            throw GbrainServerError.protocolError("POST /token returned no access_token")
        }
        let lifetime = (object["expires_in"] as? Double) ?? 3600
        tokens.store(token, expires: Date().addingTimeInterval(max(lifetime - 60, lifetime / 2)), for: key)
        return token
    }

    /// `error` and `error_description` of an OAuth error body (never a token).
    static func oauthError(_ data: Data) -> (code: String, detail: String) {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = object?["error"] as? String ?? "error"
        let detail = object?["error_description"] as? String ?? object?["message"] as? String ?? "no detail"
        return (code, String(detail.prefix(300)))
    }

    static func formEncode(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return pairs.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&")
    }

    // MARK: Transport

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch let error as URLError {
            throw GbrainServerError.unreachable(url: server.description, detail: error.localizedDescription)
        } catch let error as ModelClientError {
            throw GbrainServerError.unreachable(url: server.description, detail: error.description)
        }
    }
}

/// The result of checking a profile's gbrain connection, with the server's
/// health and the credential's identity. ``GbrainBackend`` hands it to
/// `observer profiles check`, `observer doctor`, the Settings window and the
/// health panel as a ``BrainConnectionCheck`` (``connectionCheck``).
public struct GbrainConnectionCheck: Sendable, Equatable {
    /// How the check ended: ``BrainConnectionCheck/Outcome/notConfigured`` when
    /// no server URL or credentials file is configured, `limited` when the
    /// credential works but cannot write pages on this server.
    public typealias Outcome = BrainConnectionCheck.Outcome

    public var profile: ProfileID
    public var server: String?
    public var outcome: Outcome
    public var health: GbrainHealth?
    public var identity: GbrainIdentity?

    public init(
        profile: ProfileID, server: String?, outcome: Outcome, health: GbrainHealth? = nil,
        identity: GbrainIdentity? = nil
    ) {
        self.profile = profile
        self.server = server
        self.outcome = outcome
        self.health = health
        self.identity = identity
    }

    /// One line for the UI and the CLI.
    public var summary: String {
        switch outcome {
        case .notConfigured: return "Not connected to a gbrain server"
        case .failed(let message): return message
        case .limited(let message): return message
        case .connected:
            var parts = ["Connected to \(server ?? "?")"]
            if let version = health?.version { parts[0] += " (gbrain \(version))" }
            if let identity {
                parts.append(
                    "as \(identity.clientName ?? identity.clientID)"
                        + (identity.scopes.isEmpty ? "" : " (\(identity.scopes.joined(separator: ", ")))"))
            }
            return parts.joined(separator: " ")
        }
    }

    /// Details of what the credential may do, one fact per line (no secrets).
    public var details: [String] {
        guard let identity else { return [] }
        var lines = [
            "client: \(identity.clientName ?? "-") (\(identity.clientID))",
            "grant profile: \(identity.grantProfile ?? "-")",
            "scopes: \(identity.scopes.joined(separator: ", "))",
            "server surface: \(identity.surface ?? "-")",
            "writes to source: \(identity.writeSource ?? "-"); reads from: \(identity.readSources.joined(separator: ", "))",
            "can write pages: \(identity.canWritePages ? "yes" : "no (\(Self.writeBlocker(identity)))")",
        ]
        if let prefixes = identity.slugPrefixes {
            lines.append(
                "slug restriction: \(prefixes.isEmpty ? "(none allowed)" : prefixes.joined(separator: ", ")) "
                    + "(the server then skips fact and event extraction for these pages)")
            let fenced = identity.fencedKinds
            if !fenced.isEmpty, identity.canWritePages {
                lines.append(
                    "refused by the slug restriction: "
                        + fenced.map { PageRenderer.slugRoot(for: $0) }.joined(separator: ", "))
            }
        } else {
            lines.append("slug restriction: none")
        }
        if !identity.availableOperations.isEmpty {
            lines.append("operations: \(identity.availableOperations.sorted().joined(separator: ", "))")
        }
        return lines
    }

    /// What `observer doctor` reports even when the check passed: the
    /// credential's slug restriction, and the kinds of page it refuses.
    public var notices: [String] {
        guard let identity, let prefixes = identity.slugPrefixes else { return [] }
        var lines = [
            "restricted to \(prefixes.joined(separator: ", ")); the server skips fact and event extraction for its pages"
        ]
        let fenced = identity.fencedKinds.map { PageRenderer.slugRoot(for: $0) }
        if !fenced.isEmpty, identity.canWritePages {
            lines.append("pages under \(fenced.joined(separator: ", ")) will be refused by that restriction")
        }
        return lines
    }

    /// This result as plain values, for the backend-neutral consumers.
    public var connectionCheck: BrainConnectionCheck {
        BrainConnectionCheck(
            profile: profile, server: server, outcome: outcome, summary: summary, details: details, notices: notices)
    }

    /// Why the credential cannot write Observer's pages, completing "this credential …".
    static func writeBlocker(_ identity: GbrainIdentity) -> String {
        if !identity.missingOperations.isEmpty {
            return "cannot call \(identity.missingOperations.joined(separator: ", ")) there "
                + "(server surface \(identity.surface ?? "?"); it needs --surface starter or full)"
        }
        let roots = SessionKind.allCases.map { PageRenderer.slugRoot(for: $0) }.joined(separator: ", ")
        return "may only write under \((identity.slugPrefixes ?? []).joined(separator: ", ")), "
            + "and Observer writes under \(roots) (grant it without --bound-slug-prefixes, or with prefixes that cover these)"
    }

    /// Seconds a connection check allows each request (``BrainConnectionCheck/defaultTimeout``).
    public static let defaultTimeout: TimeInterval = BrainConnectionCheck.defaultTimeout

    /// Checks a profile's connection: health, then `whoami` with the credential.
    /// - Parameter timeout: seconds allowed for each HTTP request (the token request and `whoami` each get it).
    public static func run(
        profile: Profile, transport: any HTTPTransport = URLSessionTransport(), timeout: TimeInterval = defaultTimeout
    ) async -> GbrainConnectionCheck {
        var check = GbrainConnectionCheck(profile: profile.id, server: profile.gbrainURL, outcome: .notConfigured)
        let client: GbrainServerClient
        do {
            client = try GbrainServerClient(profile: profile, transport: transport, timeout: timeout)
        } catch GbrainServerError.notConnected {
            return check
        } catch {
            check.outcome = .failed("\(error)")
            return check
        }
        check.server = client.server.description
        do {
            check.health = try await client.health()
            let identity = try await client.whoami()
            check.identity = identity
            check.outcome =
                identity.canWritePages
                ? .connected
                : .limited("Connected to \(client.server), but this credential \(writeBlocker(identity))")
        } catch {
            check.outcome = .failed("\(error)")
        }
        return check
    }
}

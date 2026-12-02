import CryptoKit
import Foundation
import ObserverCore

/// What can go wrong when talking to a Cognee server. Messages never contain
/// an API key.
public enum CogneeError: Error, Equatable, CustomStringConvertible, LocalizedError {
    /// The profile has no server URL or dataset configured.
    case notConnected(profile: ProfileID)
    /// The API key file is missing, unreadable or empty.
    case apiKey(String)
    /// The server could not be reached.
    case unreachable(url: String, detail: String)
    /// The server wants a credential, or refused the one sent.
    case authentication(String)
    /// A request failed; `operation` says which, for example `add`.
    case request(operation: String, status: Int, detail: String)
    /// Updating a changed page failed on the server (`status: "failed"`).
    case updateFailed(String)
    /// The server answered something Observer does not understand.
    case protocolError(String)

    public var description: String {
        switch self {
        case .notConnected(let profile):
            "profile \(profile) is not connected to a Cognee server: set its server URL and dataset "
                + "(observer profiles set \(profile) engine cognee, then --setting url=URL --setting dataset=NAME, "
                + "or Settings › Profiles), then retry"
        case .apiKey(let message): message
        case .unreachable(let url, let detail): "Cognee server \(url) is not reachable (\(detail))"
        case .authentication(let message): message
        case .request(let operation, let status, let detail): "Cognee \(operation) failed: HTTP \(status): \(detail)"
        case .updateFailed(let message): "Cognee could not update the page: \(message)"
        case .protocolError(let message): "unexpected answer from the Cognee server: \(message)"
        }
    }

    public var errorDescription: String? { description }
}

/// `GET /health` of a Cognee server.
public struct CogneeHealth: Sendable, Equatable {
    /// For example `ready`.
    public var status: String
    /// For example `healthy`.
    public var health: String?
    public var version: String?

    public init(status: String, health: String? = nil, version: String? = nil) {
        self.status = status
        self.health = health
        self.version = version
    }
}

/// One document (a "data item") in a dataset, as `GET /datasets/{id}/data` lists it.
public struct CogneeItem: Sendable, Equatable {
    public var id: String
    /// The uploaded file's name without its extension.
    public var name: String
    /// MD5 of the stored content, lower case hex.
    public var contentHash: String?
    /// The slug Observer stored with the document (``CogneeClient/slugKey``), if it wrote it.
    public var slug: String?

    public init(id: String, name: String, contentHash: String? = nil, slug: String? = nil) {
        self.id = id
        self.name = name
        self.contentHash = contentHash
        self.slug = slug
    }
}

/// The outcome of `PATCH /update`.
public struct CogneeUpdateResult: Sendable, Equatable {
    /// `incremental`, `unchanged`, `full_rebuild` or `failed`.
    public var status: String
    public var pipelineRunID: String?
    public var seconds: Double?
}

/// A narrow client for one dataset on one Cognee REST API server. It writes a
/// page as one document, finds that document again by its slug, starts the
/// graph build, searches the dataset's chunks and asks who it is. Nothing else.
///
/// - Authentication: with an API key file, every request carries the key as
///   `X-Api-Key` (read from the file for each request, never kept). Without
///   one, requests go unauthenticated, which a server with
///   `REQUIRE_AUTHENTICATION=false` accepts.
/// - A page is uploaded as the file `<slug with / as __>.md` (Cognee names the
///   document after the file, without the extension), tagged with the node set
///   `["observer", slug]` and the metadata `{"observer_slug": slug}`.
public struct CogneeClient: Sendable {
    public let server: CogneeServer
    public let dataset: String
    public let apiKeyFile: String?
    private let transport: any HTTPTransport
    private let timeout: TimeInterval

    /// The node-set tag on every document Observer writes.
    public static let nodeSetTag = "observer"
    /// The metadata key holding a document's slug.
    public static let slugKey = "observer_slug"
    /// Seconds allowed for `PATCH /update`, which rebuilds the document's part of the graph before it answers.
    public static let updateTimeout: TimeInterval = 1800

    /// - Parameter timeout: seconds allowed for each HTTP request (except an update, see ``updateTimeout``).
    public init(
        server: CogneeServer, dataset: String, apiKeyFile: String? = nil,
        transport: any HTTPTransport = URLSessionTransport(), timeout: TimeInterval = 120
    ) {
        self.server = server
        self.dataset = dataset
        self.apiKeyFile = apiKeyFile
        self.transport = transport
        self.timeout = timeout
    }

    /// The client for a connected profile; throws ``CogneeError/notConnected(profile:)`` otherwise.
    public init(profile: Profile, transport: any HTTPTransport = URLSessionTransport(), timeout: TimeInterval = 120) throws {
        guard let url = profile.brain[CogneeBackend.urlKey], let dataset = profile.brain[CogneeBackend.datasetKey] else {
            throw CogneeError.notConnected(profile: profile.id)
        }
        self.init(
            server: try CogneeServer(url), dataset: try CogneeDataset.validate(dataset),
            apiKeyFile: profile.brain[CogneeBackend.apiKeyFileKey], transport: transport, timeout: timeout)
    }

    /// Where pages go, for messages and reports: `<server> dataset <name>`.
    public var destination: String { "\(server) dataset \(dataset)" }

    /// The file name a page is uploaded as: `meetings/2026-01-02-x` → `meetings__2026-01-02-x.md`.
    public static func fileName(for slug: String) -> String {
        slug.replacingOccurrences(of: "/", with: "__") + ".md"
    }

    /// MD5 of `text` as UTF-8, lower case hex: the hash Cognee records as a document's `contentHash`.
    public static func contentHash(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Calls

    /// `GET /health` (no authentication).
    public func health() async throws -> CogneeHealth {
        let data = try await call(get(server.healthURL, timeout: min(timeout, 10)), "health")
        guard let object = Self.object(data), let status = object["status"] as? String else {
            throw CogneeError.protocolError("GET /health did not answer a status")
        }
        return CogneeHealth(status: status, health: object["health"] as? String, version: object["version"] as? String)
    }

    /// `GET /auth/me`: the e-mail of the user the requests act as.
    public func currentUser() async throws -> String? {
        Self.object(try await call(get(server.api("auth/me")), "auth/me"))?["email"] as? String
    }

    /// The id of ``dataset``; nil when it does not exist yet (the first write creates it).
    public func datasetID() async throws -> String? {
        let data = try await call(get(server.api("datasets")), "list datasets")
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            throw CogneeError.protocolError("GET /datasets did not answer a list")
        }
        return rows.first { $0["name"] as? String == dataset }?["id"] as? String
    }

    /// Every document in the dataset, page by page.
    public func items(datasetID: String) async throws -> [CogneeItem] {
        let pageSize = 1000
        var items: [CogneeItem] = []
        while true {
            let url = server.api("datasets/\(datasetID)/data").appending(queryItems: [
                URLQueryItem(name: "limit", value: "\(pageSize)"), URLQueryItem(name: "offset", value: "\(items.count)"),
            ])
            let data = try await call(get(url), "list documents")
            guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                throw CogneeError.protocolError("GET /datasets/{id}/data did not answer a list")
            }
            items += rows.compactMap { row in
                guard let id = row["id"] as? String, let name = row["name"] as? String else { return nil }
                let metadata = row["externalMetadata"] as? [String: Any]
                return CogneeItem(
                    id: id, name: name, contentHash: (row["contentHash"] as? String)?.lowercased(),
                    slug: metadata?[Self.slugKey] as? String)
            }
            if rows.count < pageSize { return items }
        }
    }

    /// The document Observer wrote for `slug`, found by its stored slug or, failing
    /// that, by its name; nil when there is none.
    public func item(slug: String, datasetID: String) async throws -> CogneeItem? {
        let all = try await items(datasetID: datasetID)
        let name = String(Self.fileName(for: slug).dropLast(3))
        return all.first { $0.slug == slug } ?? all.first { $0.slug == nil && $0.name == name }
    }

    /// The number of documents in the dataset; nil when the server does not say.
    public func itemCount(datasetID: String) async throws -> Int? {
        Self.object(try await call(get(server.api("datasets/\(datasetID)/data/count")), "count documents"))?["count"] as? Int
    }

    /// The state of the dataset's last graph build, for example `DATASET_PROCESSING_COMPLETED`.
    public func buildStatus(datasetID: String) async throws -> String? {
        let url = server.api("datasets/status").appending(queryItems: [URLQueryItem(name: "dataset", value: datasetID)])
        return Self.object(try await call(get(url), "dataset status"))?[datasetID] as? String
    }

    /// True when the graph build has processed the document.
    public func isBuilt(dataID: String, datasetID: String) async throws -> Bool {
        let data = try await call(get(server.api("datasets/\(datasetID)/processing-status")), "processing status")
        let items = Self.object(data)?["items"] as? [[String: Any]] ?? []
        return items.first { $0["id"] as? String == dataID }?["completed"] as? Bool ?? false
    }

    /// `POST /add`: uploads a page as a new document (creating the dataset when
    /// needed) without building its graph. Returns the dataset's and the document's ids.
    public func add(slug: String, markdown: String) async throws -> (datasetID: String, dataID: String?) {
        var form = MultipartForm()
        form.file("data", fileName: Self.fileName(for: slug), contentType: "text/markdown", data: Data(markdown.utf8))
        form.field("datasetName", dataset)
        form.field("node_set", Self.nodeSetTag)
        form.field("node_set", slug)
        form.field("external_metadata", Self.json([[Self.slugKey: slug]]))
        let data = try await call(post(server.api("add"), form: form), "add")
        guard let object = Self.object(data), let datasetID = object["dataset_id"] as? String else {
            throw CogneeError.protocolError("POST /add did not name the dataset")
        }
        return (datasetID, (object["data_ids"] as? [String])?.first)
    }

    /// `PATCH /update`: replaces a document's content, keeping its id, node set
    /// and metadata. The server rebuilds the document's part of the graph before
    /// it answers, so this can take minutes. A `failed` rebuild throws ``CogneeError/updateFailed(_:)``.
    public func update(dataID: String, datasetID: String, slug: String, markdown: String) async throws -> CogneeUpdateResult {
        var form = MultipartForm()
        form.file("data", fileName: Self.fileName(for: slug), contentType: "text/markdown", data: Data(markdown.utf8))
        let url = server.api("update").appending(queryItems: [
            URLQueryItem(name: "data_id", value: dataID), URLQueryItem(name: "dataset_id", value: datasetID),
        ])
        var request = try post(url, form: form, timeout: Self.updateTimeout)
        request.httpMethod = "PATCH"
        let (data, response) = try await send(request)
        let object = Self.object(data)
        if let object, object["status"] as? String == "failed" {
            let error = object["error"] as? [String: Any]
            throw CogneeError.updateFailed(error?["message"] as? String ?? object["after_run_error"] as? String ?? "no reason given")
        }
        try Self.requireSuccess(data, response, "update")
        guard let object, let status = object["status"] as? String else {
            throw CogneeError.protocolError("PATCH /update did not answer a status")
        }
        return CogneeUpdateResult(
            status: status, pipelineRunID: object["pipeline_run_id"] as? String,
            seconds: (object["duration_seconds"] as? NSNumber)?.doubleValue)
    }

    /// `POST /cognify` in the background: starts building the graph for what the
    /// dataset holds and has not processed yet. Returns the pipeline run id.
    public func startBuild(datasetID: String) async throws -> String? {
        let body: [String: Any] = ["datasetIds": [datasetID], "runInBackground": true]
        let data = try await call(post(server.api("cognify"), json: body), "cognify")
        let runs = Self.object(data)
        return ((runs?[datasetID] ?? runs?.values.first) as? [String: Any])?["pipeline_run_id"] as? String
    }

    /// `POST /search` with `CHUNKS` (retrieval only, no LLM) in the dataset: the
    /// raw rows, best first. A dataset that does not exist yet has no rows.
    public func searchChunks(_ query: String, topK: Int) async throws -> Any {
        let body: [String: Any] = ["searchType": "CHUNKS", "datasets": [dataset], "query": query, "topK": topK]
        let (data, response) = try await send(try post(server.api("search"), json: body))
        if response.statusCode == 404, Self.detail(data).contains("DatasetNotFound") { return [Any]() }
        try Self.requireSuccess(data, response, "search")
        guard let result = try? JSONSerialization.jsonObject(with: data) else {
            throw CogneeError.protocolError("POST /search did not answer JSON")
        }
        return result
    }

    // MARK: Requests

    private func get(_ url: URL, timeout: TimeInterval? = nil) throws -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout ?? self.timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        try authorize(&request)
        return request
    }

    private func post(_ url: URL, json: Any) throws -> URLRequest {
        var request = try get(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        return request
    }

    private func post(_ url: URL, form: MultipartForm, timeout: TimeInterval? = nil) throws -> URLRequest {
        var request = try get(url, timeout: timeout)
        request.httpMethod = "POST"
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.finished
        return request
    }

    /// Adds `X-Api-Key` when the profile names an API key file.
    private func authorize(_ request: inout URLRequest) throws {
        guard let apiKeyFile else { return }
        do {
            request.setValue(try KeyFile.read(apiKeyFile), forHTTPHeaderField: "X-Api-Key")
        } catch {
            throw CogneeError.apiKey("the Cognee API key file: \(error)")
        }
    }

    /// Sends `request` and returns the body of a 2xx answer.
    private func call(_ request: URLRequest, _ operation: String) async throws -> Data {
        let (data, response) = try await send(request)
        try Self.requireSuccess(data, response, operation)
        return data
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.send(request)
        } catch let error as URLError {
            throw CogneeError.unreachable(url: server.description, detail: error.localizedDescription)
        } catch let error as ModelClientError {
            throw CogneeError.unreachable(url: server.description, detail: error.description)
        }
        if response.statusCode == 401 || response.statusCode == 403 {
            throw CogneeError.authentication(authenticationMessage(response.statusCode, Self.detail(data)))
        }
        return (data, response)
    }

    private func authenticationMessage(_ status: Int, _ detail: String) -> String {
        let reason = detail.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(detail)"
        if let apiKeyFile {
            return "the Cognee server \(server) refused the API key in \(apiKeyFile) (\(reason))"
        }
        return "the Cognee server \(server) requires authentication (\(reason)); "
            + "create an API key there and set the profile's API key file"
    }

    private static func requireSuccess(_ data: Data, _ response: HTTPURLResponse, _ operation: String) throws {
        guard response.isSuccess else {
            throw CogneeError.request(operation: operation, status: response.statusCode, detail: detail(data))
        }
    }

    /// The reason in an error body (`{"error", "detail"}` or FastAPI's `{"detail"}`), else the body itself, shortened.
    static func detail(_ data: Data) -> String {
        if let object = object(data) {
            let parts = [object["error"], object["detail"]].compactMap { value -> String? in
                switch value {
                case let text as String: text
                case let value?: (try? JSONSerialization.data(withJSONObject: value)).map { String(decoding: $0, as: UTF8.self) }
                case nil: nil
                }
            }
            if !parts.isEmpty { return String(parts.joined(separator: ": ").prefix(500)) }
        }
        return bodySnippet(data)
    }

    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func json(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
            ?? "[]"
    }
}

/// A `multipart/form-data` body.
struct MultipartForm {
    let boundary = "observer-\(UUID().uuidString)"
    private(set) var body = Data()

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    mutating func field(_ name: String, _ value: String) {
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
    }

    mutating func file(_ name: String, fileName: String, contentType: String, data: Data) {
        append(
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(fileName)\"\r\n"
                + "Content-Type: \(contentType)\r\n\r\n")
        body.append(data)
        append("\r\n")
    }

    /// The body with its closing boundary.
    var finished: Data {
        var copy = body
        copy.append(Data("--\(boundary)--\r\n".utf8))
        return copy
    }

    private mutating func append(_ text: String) { body.append(Data(text.utf8)) }
}

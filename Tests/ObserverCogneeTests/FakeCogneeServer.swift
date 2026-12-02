import Foundation
import ObserverCognee
import ObserverCore
import Synchronization
import Testing

/// An in-memory Cognee REST API server with the behaviour the real one
/// (1.6.11) showed: a document is named after its file without the extension,
/// adding changed content under the same name makes a second document,
/// `PATCH /update` replaces a document in place and answers once its graph is
/// rebuilt, and a background `cognify` marks every document built.
final class FakeCogneeServer: HTTPTransport {
    struct Document {
        var id: String
        var name: String
        var content: String
        var metadata: [String: Any]
        var built = false
    }

    struct State {
        var datasets: [String: String] = [:]  // name -> id
        var documents: [String: [Document]] = [:]  // dataset id -> documents
        var requests: [(method: String, path: String)] = []
        var apiKeys: [String?] = []
        /// When set, every request but /health needs this X-Api-Key.
        var requiredKey: String?
        var unreachable = false
        /// Answer the next update with `status: "failed"`.
        var failNextUpdate = false
        /// Leave documents unbuilt when a build is started.
        var buildsFail = false
        var builds = 0
        /// The rows /search answers; nil = the dataset's documents as chunks.
        var searchRows: Any?
        /// Wrap search rows as `[{"search_result": rows}]` (access control on).
        var wrapSearch = false
    }

    let state = Mutex<State>(State())

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try answer(request)
    }

    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.httpBody = try Data(contentsOf: file)
        return try answer(request)
    }

    /// The requests sent, as `METHOD /path`.
    var paths: [String] { state.withLock { $0.requests.map { "\($0.method) \($0.path)" } } }

    private func answer(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let method = request.httpMethod ?? "GET"
        let path = url.path()
        let query = Dictionary(
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { $1 })
        let key = request.value(forHTTPHeaderField: "X-Api-Key")
        return try state.withLock { state -> (Data, HTTPURLResponse) in
            if state.unreachable { throw URLError(.cannotConnectToHost) }
            state.requests.append((method, path))
            state.apiKeys.append(key)
            func reply(_ status: Int, _ value: Any) throws -> (Data, HTTPURLResponse) {
                let data = try JSONSerialization.data(withJSONObject: value)
                return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            if path != "/health", let required = state.requiredKey, key != required {
                return try reply(401, ["detail": "Unauthorized"])
            }
            switch (method, path) {
            case ("GET", "/health"):
                return try reply(200, ["status": "ready", "health": "healthy", "version": "1.6.11"])
            case ("GET", "/api/v1/auth/me"):
                return try reply(200, ["email": "user@example.com"])
            case ("GET", "/api/v1/datasets"):
                return try reply(200, state.datasets.map { ["id": $0.value, "name": $0.key, "ownerId": "u"] })
            case ("GET", "/api/v1/datasets/status"):
                let id = query["dataset"] ?? ""
                return try reply(200, [id: "DATASET_PROCESSING_COMPLETED"])
            case ("POST", "/api/v1/add"):
                let form = Self.parseForm(request.httpBody ?? Data())
                let name = try #require(form.fields["datasetName"]?.first)
                let id = state.datasets[name] ?? "ds-\(state.datasets.count + 1)"
                state.datasets[name] = id
                let file = try #require(form.file)
                let stem = String(file.name.dropLast(3))
                if let same = state.documents[id, default: []].first(where: { $0.name == stem && $0.content == file.content }) {
                    return try reply(200, ["status": "PipelineRunCompleted", "dataset_id": id, "data_ids": [same.id]])
                }
                var metadata: [String: Any] = ["node_set": form.fields["node_set"] ?? []]
                if let json = form.fields["external_metadata"]?.first,
                    let first = (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])?.first
                {
                    metadata.merge(first) { $1 }
                }
                let document = Document(
                    id: "doc-\(state.documents.values.joined().count + 1)", name: stem, content: file.content,
                    metadata: metadata)
                state.documents[id, default: []].append(document)
                return try reply(200, ["status": "PipelineRunCompleted", "dataset_id": id, "data_ids": [document.id]])
            case ("PATCH", "/api/v1/update"):
                let datasetID = query["dataset_id"] ?? "", dataID = query["data_id"] ?? ""
                guard let index = state.documents[datasetID]?.firstIndex(where: { $0.id == dataID }) else {
                    return try reply(404, ["error": "not found"])
                }
                if state.failNextUpdate {
                    state.failNextUpdate = false
                    return try reply(500, ["status": "failed", "error": ["error_class": "X", "message": "LLM timed out"]])
                }
                let file = try #require(Self.parseForm(request.httpBody ?? Data()).file)
                state.documents[datasetID]![index].content = file.content
                state.documents[datasetID]![index].built = true
                return try reply(
                    200, ["status": "full_rebuild", "data_id": dataID, "dataset_id": datasetID, "duration_seconds": 3.5,
                          "pipeline_run_id": "run-update"])
            case ("POST", "/api/v1/cognify"):
                let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
                let id = try #require((body["datasetIds"] as? [String])?.first)
                state.builds += 1
                if !state.buildsFail {
                    for index in state.documents[id, default: []].indices { state.documents[id]![index].built = true }
                }
                return try reply(200, [id: ["status": "PipelineRunStarted", "pipeline_run_id": "run-\(state.builds)"]])
            case ("POST", "/api/v1/search"):
                let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
                let name = (body["datasets"] as? [String])?.first ?? ""
                guard let id = state.datasets[name] else {
                    return try reply(404, ["detail": "Dataset(s) not found: '\(name)'. [DatasetNotFoundError]"])
                }
                let rows =
                    state.searchRows
                    ?? state.documents[id, default: []].map { document -> [String: Any] in
                        let metadata = (try? JSONSerialization.data(withJSONObject: document.metadata))
                            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                        return [
                            "id": "chunk-\(document.id)", "text": document.content, "document_id": document.id,
                            "document_name": document.name, "external_metadata": metadata,
                            "belongs_to_set": document.metadata["node_set"] ?? [],
                        ]
                    }
                return try reply(200, state.wrapSearch ? [["search_result": rows, "dataset_name": name]] : rows)
            default:
                let parts = path.split(separator: "/").map(String.init)
                if method == "GET", parts.count >= 5, parts[0...2] == ["api", "v1", "datasets"] {
                    let documents = state.documents[parts[3], default: []]
                    switch parts.dropFirst(4).joined(separator: "/") {
                    case "data":
                        let offset = Int(query["offset"] ?? "0") ?? 0, limit = Int(query["limit"] ?? "100") ?? 100
                        return try reply(
                            200,
                            documents.dropFirst(offset).prefix(limit).map {
                                [
                                    "id": $0.id, "name": $0.name, "externalMetadata": $0.metadata,
                                    "contentHash": CogneeClient.contentHash($0.content).uppercased(),
                                ] as [String: Any]
                            })
                    case "data/count": return try reply(200, ["count": documents.count])
                    case "processing-status":
                        return try reply(200, ["items": documents.map { ["id": $0.id, "completed": $0.built] }])
                    default: break
                    }
                }
                return try reply(404, ["detail": "Not Found"])
            }
        }
    }

    /// The form fields (by name, in order) and the one uploaded file of a multipart body.
    static func parseForm(_ body: Data) -> (fields: [String: [String]], file: (name: String, content: String)?) {
        let text = String(decoding: body, as: UTF8.self)
        guard let boundary = text.split(separator: "\r\n", maxSplits: 1).first else { return ([:], nil) }
        var fields: [String: [String]] = [:]
        var file: (String, String)?
        for part in text.components(separatedBy: String(boundary)).dropFirst() {
            guard let split = part.range(of: "\r\n\r\n") else { continue }
            let headers = part[..<split.lowerBound]
            var value = String(part[split.upperBound...])
            if value.hasSuffix("\r\n") { value.removeLast() }  // "\r\n" is one Character
            guard let name = headers.firstMatch(of: /name="([^"]+)"/)?.1 else { continue }
            if let fileName = headers.firstMatch(of: /filename="([^"]+)"/)?.1 {
                file = (String(fileName), value)
            } else {
                fields[String(name), default: []].append(value)
            }
        }
        return (fields, file)
    }
}

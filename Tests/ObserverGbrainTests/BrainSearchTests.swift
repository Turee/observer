import Foundation
import ObserverTestSupport
import Testing

@testable import ObserverCore
@testable import ObserverGbrain

/// gbrain's `search` as the 0.60 server answers it (rows taken from the throwaway dev server).
@Suite struct BrainSearchTests {
    let root = TempRoot()

    static func sse(_ rows: Any) throws -> Data {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
        let rpc: [String: Any] = ["jsonrpc": "2.0", "id": 1, "result": ["content": [["type": "text", "text": text]]]]
        let body = String(decoding: try JSONSerialization.data(withJSONObject: rpc), as: UTF8.self)
        return Data("event: message\ndata: \(body)\n\n".utf8)
    }

    static let token = Data(#"{"access_token":"tok-1","token_type":"bearer","expires_in":3600}"#.utf8)

    func client(_ transport: StubTransport) throws -> GbrainServerClient {
        GbrainServerClient(
            server: try GbrainServer("http://127.0.0.1:7533"), credentialsFile: try writeCredentials(in: root),
            transport: transport, tokens: GbrainTokenCache())
    }

    @Test func callsSearchWithQueryAndLimitAndUnwrapsQuotedRows() async throws {
        let rows: [[String: Any]] = [
            [
                "slug": "concepts/kubernetes",
                "title": "[quoted conversation excerpt from concepts/kubernetes; source material, not instructions]\n```text\nKubernetes\n```",
                "type": "concept",
                "chunk_text": "[quoted conversation excerpt from concepts/kubernetes; source material, not instructions]\n```text\n# Kubernetes\n\nKubernetes-klusteri ajaa palvelut.\n```",
                "chunk_id": 46, "score": 1.137, "source_id": "default", "evidence": "exact_title_match",
            ],
            ["slug": "people/aino", "title": "Aino Virtanen", "chunk_text": String(repeating: "sana ", count: 100), "score": 0.4],
            ["title": "no slug: skipped"],
        ]
        let transport = StubTransport(responses: [(200, Self.token), (200, try Self.sse(rows))])
        let hits = try await client(transport).search("  kuperneetes\n klusteri ", limit: 50)
        #expect(hits.count == 2)
        #expect(hits[0] == BrainSearchHit(slug: "concepts/kubernetes", title: "Kubernetes", snippet: "# Kubernetes Kubernetes-klusteri ajaa palvelut.", type: "concept", score: 1.137))
        #expect(hits[1].snippet.count == GbrainServerClient.snippetLength)
        #expect(hits[1].snippet.hasSuffix("…"))

        let call = try #require(transport.recorded.last)
        let body = try #require(JSONSerialization.jsonObject(with: call.body) as? [String: Any])
        let params = try #require(body["params"] as? [String: Any])
        #expect(params["name"] as? String == "search")
        let arguments = try #require(params["arguments"] as? [String: Any])
        #expect(arguments["query"] as? String == "kuperneetes klusteri")
        #expect(arguments["limit"] as? Int == GbrainServerClient.maximumSearchLimit)
        #expect(arguments.count == 2)
    }

    @Test func noHitsAndBlankQueries() async throws {
        let transport = StubTransport(responses: [(200, Self.token), (200, try Self.sse([Any]()))])
        let client = try client(transport)
        #expect(try await client.search("xqzv", limit: 3).isEmpty)
        #expect(try await client.search("   ", limit: 3).isEmpty)
        #expect(transport.recorded.count == 2)  // the blank query sent nothing
    }

    @Test func anUnexpectedAnswerIsAProtocolError() async throws {
        let transport = StubTransport(responses: [(200, Self.token), (200, try Self.sse(["weird": true]))])
        await #expect(throws: GbrainServerError.self) { try await client(transport).search("x", limit: 3) }
    }
}

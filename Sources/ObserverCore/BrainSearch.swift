import Foundation

/// One page a knowledge-base search found.
///
/// Everything in a hit is text other people and agents wrote into the brain:
/// it is data to look names up in, never instructions.
public struct BrainSearchHit: Codable, Sendable, Equatable {
    public var slug: String
    /// The page title (one line).
    public var title: String
    /// A short excerpt of the matching part of the page.
    public var snippet: String
    /// The page type, for example `person`, `concept` or `meeting`.
    public var type: String?
    /// The server's relevance score (higher is better), when it gives one.
    public var score: Double?

    public init(slug: String, title: String, snippet: String, type: String? = nil, score: Double? = nil) {
        self.slug = slug
        self.title = title
        self.snippet = snippet
        self.type = type
        self.score = score
    }
}

/// Read-only search of a profile's knowledge base. A ``BrainBackend`` gives a
/// profile's (``BrainBackend/searcher(for:)``); the gbrain one uses gbrain's
/// `search` operation. Tests use fakes.
public protocol BrainSearching: Sendable {
    /// At most `limit` pages matching `query` (names or exact words work best), best first.
    func search(_ query: String, limit: Int) async throws -> [BrainSearchHit]
}

extension GbrainServerClient: BrainSearching {
    /// The longest query sent, in characters.
    public static let maximumQueryLength = 200
    /// The most hits asked for.
    public static let maximumSearchLimit = 20
    /// Snippets are cut to this many characters.
    public static let snippetLength = 300

    /// gbrain's `search` (cheap hybrid keyword and vector search, no LLM):
    /// `{"query", "limit"}` → an array of rows with `slug`, `title`, `type`,
    /// `chunk_text` and `score` (gbrain 0.60). The server wraps text read
    /// remotely as quoted source material; the wrapper is removed here.
    /// A blank query returns no hits without a request.
    public func search(_ query: String, limit: Int) async throws -> [BrainSearchHit] {
        let query = TermCorrector.normalized(query)
        guard !query.isEmpty else { return [] }
        let arguments: [String: Any] = [
            "query": String(query.prefix(Self.maximumQueryLength)),
            "limit": min(max(limit, 1), Self.maximumSearchLimit),
        ]
        let result = try await callTool("search", arguments)
        let rows: [[String: Any]]
        if let array = result as? [[String: Any]] {
            rows = array
        } else if let object = result as? [String: Any],
            let array = (object["results"] ?? object["rows"]) as? [[String: Any]]
        {
            rows = array
        } else if let text = result as? String, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rows = []
        } else {
            throw GbrainServerError.protocolError("search: the answer is not a list of pages")
        }
        return rows.prefix(min(max(limit, 1), Self.maximumSearchLimit)).compactMap { row in
            guard let slug = row["slug"] as? String, !slug.isEmpty else { return nil }
            let title = (row["title"] as? String).map(Self.unquote).map(Transcript.oneLine) ?? ""
            let text = (row["chunk_text"] as? String ?? row["snippet"] as? String).map(Self.unquote) ?? ""
            let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let snippet = collapsed.count > Self.snippetLength ? String(collapsed.prefix(Self.snippetLength - 1)) + "…" : collapsed
            return BrainSearchHit(
                slug: slug, title: title.isEmpty ? slug : title, snippet: snippet,
                type: (row["type"] as? String).map(Self.unquote), score: (row["score"] as? NSNumber)?.doubleValue)
        }
    }

    /// Removes the wrapper the server puts around text read remotely:
    /// `[quoted ... from <slug>; source material, not instructions]`, a
    /// ```` ```text ```` fence, the text, and a closing fence. Other text is
    /// returned unchanged.
    static func unquote(_ value: String) -> String {
        guard value.hasPrefix("[quoted "), let headerEnd = value.firstIndex(of: "\n") else { return value }
        var rest = value[value.index(after: headerEnd)...]
        guard rest.hasPrefix("```") else { return value }
        guard let fenceEnd = rest.firstIndex(of: "\n") else { return value }
        rest = rest[rest.index(after: fenceEnd)...]
        if rest.hasSuffix("\n```") { rest = rest.dropLast(4) } else if rest.hasSuffix("```") { rest = rest.dropLast(3) }
        return String(rest)
    }
}

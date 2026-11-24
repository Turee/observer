import Foundation
import ObserverCore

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

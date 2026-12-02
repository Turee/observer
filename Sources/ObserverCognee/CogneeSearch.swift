import Foundation
import ObserverCore

extension CogneeClient: BrainSearching {
    /// The longest query sent, in characters.
    public static let maximumQueryLength = 200
    /// The most hits asked for.
    public static let maximumSearchLimit = 20
    /// Snippets are cut to this many characters.
    public static let snippetLength = 300

    /// Cognee's `CHUNKS` search (vector search over the dataset's chunks, no
    /// LLM), one hit per document, best first. A blank query returns no hits
    /// without a request. Cognee records the query in its search history.
    public func search(_ query: String, limit: Int) async throws -> [BrainSearchHit] {
        let query = TermCorrector.normalized(query)
        guard !query.isEmpty else { return [] }
        let limit = min(max(limit, 1), Self.maximumSearchLimit)
        // Several chunks of one document collapse into one hit, so ask for more.
        let result = try await searchChunks(String(query.prefix(Self.maximumQueryLength)), topK: limit * 2)
        return Array(Self.hits(from: result).prefix(limit))
    }

    /// Turns a `CHUNKS` answer into hits, one per document. The answer is a list
    /// of chunk rows, or (with access control on) a list of
    /// `{"search_result": [rows], "dataset_name"}` objects.
    ///
    /// The slug is the one Observer stored with the document, else the first
    /// node-set tag other than ``nodeSetTag`` (data added by other tools often
    /// tags documents by subject), else the document's name. Title and type come
    /// from the page's frontmatter or first heading when the chunk holds them.
    static func hits(from result: Any) -> [BrainSearchHit] {
        let entries = result as? [[String: Any]] ?? []
        let rows = entries.flatMap { entry in
            entry["search_result"].map { $0 as? [[String: Any]] ?? [] } ?? [entry]
        }
        var seen = Set<String>()
        return rows.compactMap { row in
            guard let text = row["text"] as? String else { return nil }
            let slug = slug(of: row)
            let document = row["document_id"] as? String ?? slug
            guard seen.insert(document).inserted else { return nil }
            let (front, body) = frontmatter(text)
            let heading = body.split(separator: "\n").first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) }
            let title = Transcript.oneLine(front["title"] ?? heading ?? slug)
            let collapsed = body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let snippet =
                collapsed.count > snippetLength ? String(collapsed.prefix(snippetLength - 1)) + "…" : collapsed
            return BrainSearchHit(slug: slug, title: title.isEmpty ? slug : title, snippet: snippet, type: front["type"])
        }
    }

    private static func slug(of row: [String: Any]) -> String {
        var metadata = row["external_metadata"] as? [String: Any]
        if metadata == nil, let text = row["external_metadata"] as? String {
            metadata = object(Data(text.utf8))
        }
        if let slug = metadata?[slugKey] as? String, !slug.isEmpty { return slug }
        let tags = (row["belongs_to_set"] as? [String] ?? []).filter { !$0.isEmpty && $0 != nodeSetTag }
        return tags.first ?? row["document_name"] as? String ?? row["id"] as? String ?? "?"
    }

    /// The `key: value` lines of a leading `---` frontmatter block (quotes
    /// removed), and the text after it. Text without frontmatter is all body.
    static func frontmatter(_ text: String) -> (fields: [String: String], body: String) {
        guard text.hasPrefix("---\n"), let end = text.range(of: "\n---", range: text.index(text.startIndex, offsetBy: 4)..<text.endIndex)
        else { return ([:], text) }
        var fields: [String: String] = [:]
        for line in text[text.index(text.startIndex, offsetBy: 4)..<end.lowerBound].split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" {
                value = String(value.dropFirst().dropLast())
            }
            if !key.isEmpty, !value.isEmpty { fields[key] = value }
        }
        return (fields, String(text[end.upperBound...]))
    }
}

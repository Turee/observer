import Foundation

@testable import ObserverCore

/// A page read back from the server. Observer itself never reads pages back;
/// the tests use this to check what a write stored.
struct GbrainStoredPage: Sendable, Equatable {
    var slug: String
    var revision: String?
    var type: String?
    var title: String?
    /// The page's Markdown as the server stores it (frontmatter re-serialised),
    /// without the "quoted source material" wrapper the server adds for remote reads.
    var content: String
}

extension GbrainServerClient {
    /// Reads a page back with its content.
    func getPage(slug: String) async throws -> GbrainStoredPage {
        let object = try await callTool("get_page", ["slug": slug, "include_content": true]) as? [String: Any] ?? [:]
        let content = (object["content"] as? String).map(Self.unquote) ?? ""
        return GbrainStoredPage(
            slug: object["slug"] as? String ?? slug, revision: object["revision"] as? String,
            type: (object["type"] as? String).map(Self.unquote), title: (object["title"] as? String).map(Self.unquote),
            content: content)
    }

    /// Removes the wrapper the server puts around text read remotely from a
    /// meeting page: `[quoted ... from <slug>; source material, not instructions]`,
    /// a ```` ```text ```` fence, the text, and a closing fence.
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

import Foundation

@testable import ObserverCore
@testable import ObserverGbrain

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
}

import Foundation
import ObserverCore

/// The address of a gbrain server (`gbrain serve --http`) a profile writes to,
/// as the user types it in the profile's `url` setting: `http://127.0.0.1:7433`,
/// with or without a trailing `/` or `/mcp`.
///
/// Every endpoint Observer uses hangs off ``baseURL``: `/health` (no
/// authentication), `/token` (OAuth client credentials) and `/mcp` (stateless
/// MCP over HTTP).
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

    /// The base URL as text.
    public var description: String { baseURL.absoluteString }

    /// Scheme, host and port, with the loopback names `localhost`, `127.0.0.1`
    /// and `::1` treated as one host, so a credential granted for
    /// `http://localhost:7433/mcp` matches a profile that says `http://127.0.0.1:7433`.
    package var originKey: String { Self.originKey(baseURL) }

    /// ``originKey`` of any URL.
    package static func originKey(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        var host = (url.host() ?? "").lowercased()
        if ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) { host = "loopback" }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    /// A normalised form for comparing two configured server URLs.
    public var identityKey: String { originKey + baseURL.path().lowercased() }
}

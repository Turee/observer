import Foundation
import ObserverCore

/// The address of a Cognee REST API server (`cognee` started as an API
/// server, by default on port 8000) as the user types it in the profile's
/// `url` setting: `http://127.0.0.1:8000`, with or without a trailing `/`,
/// `/api` or `/api/v1`.
///
/// Every endpoint Observer uses hangs off ``baseURL``: `/health` and the REST
/// API under `/api/v1`. The MCP server (`cognee-mcp`) is a different process
/// and is not what this URL names.
public struct CogneeServer: Sendable, Equatable, CustomStringConvertible {
    /// The server's base URL, without a trailing `/`, `/api` or `/api/v1`.
    public let baseURL: URL

    /// Parses a server URL. Throws ``ObserverError/invalidValue(_:)`` unless it
    /// is an `http` or `https` URL with a host and no query or fragment.
    public init(_ text: String) throws {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed.lowercased().hasSuffix("/api/v1") { trimmed.removeLast(3) }
        if trimmed.lowercased().hasSuffix("/api") { trimmed.removeLast(4) }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
            let host = url.host(), !host.isEmpty, url.query() == nil, url.fragment() == nil
        else {
            throw ObserverError.invalidValue("Cognee server URL must be http(s)://host[:port]: \(text)")
        }
        baseURL = url
    }

    /// The base URL as text.
    public var description: String { baseURL.absoluteString }

    /// `GET /health` (no authentication).
    public var healthURL: URL { baseURL.appending(path: "health") }

    /// The REST API endpoint `path` (relative to `/api/v1`).
    public func api(_ path: String) -> URL { baseURL.appending(path: "api/v1").appending(path: path) }

    /// Scheme, host, port and path, with the loopback names `localhost`,
    /// `127.0.0.1` and `::1` treated as one host, for comparing two configured
    /// server URLs.
    public var identityKey: String {
        let scheme = baseURL.scheme?.lowercased() ?? ""
        var host = (baseURL.host() ?? "").lowercased()
        if ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) { host = "loopback" }
        let port = baseURL.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)" + baseURL.path().lowercased()
    }
}

/// The name of the Cognee dataset a profile writes to and searches.
public enum CogneeDataset {
    /// Checks a dataset name: letters, digits, `_` and `-` only (Cognee refuses
    /// spaces and dots, and Observer keeps names it can put in a file name).
    /// Throws ``ObserverError/invalidValue(_:)``.
    public static func validate(_ name: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        guard !name.isEmpty, name.unicodeScalars.allSatisfy(allowed.contains) else {
            throw ObserverError.invalidValue(
                "a Cognee dataset name may hold only letters, digits, _ and -: \(name)")
        }
        return name
    }
}

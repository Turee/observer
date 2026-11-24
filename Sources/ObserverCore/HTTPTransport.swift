import Foundation

/// Sends HTTP requests for the model clients. The production implementation is
/// ``URLSessionTransport``; tests inject a stub so no network is needed.
public protocol HTTPTransport: Sendable {
    /// Sends `request` (with its body, if any) and returns the body and response.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Sends `request` with the body streamed from `file`, so large uploads are not held in memory.
    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse)
}

/// ``HTTPTransport`` on an ephemeral `URLSession`: no cookies, no cache, no credential storage.
/// Each request's own `timeoutInterval` is honoured as both the idle and the total limit.
public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        // Per-request timeouts are set on each URLRequest; this caps the whole transfer.
        configuration.timeoutIntervalForResource = 4 * 3600
        session = URLSession(configuration: configuration)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await withTotalTimeout(request.timeoutInterval) {
            try await session.data(for: request)
        }
        return (data, try Self.http(response))
    }

    public func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await withTotalTimeout(request.timeoutInterval) {
            try await session.upload(for: request, fromFile: file)
        }
        return (data, try Self.http(response))
    }

    private static func http(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw ModelClientError.invalidResponse("not an HTTP response") }
        return http
    }
}

/// Errors from the speech-to-text and chat clients.
public enum ModelClientError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case keyFile(String)
    case http(status: Int, body: String)
    case invalidResponse(String)
    case timedOut(seconds: Double)

    public var description: String {
        switch self {
        case .keyFile(let message): message
        case .http(let status, let body): "HTTP \(status): \(body)"
        case .invalidResponse(let message): "invalid response: \(message)"
        case .timedOut(let seconds): "no answer within \(Int(seconds)) s"
        }
    }

    public var errorDescription: String? { description }
}

/// Reads API keys from key files at the point of use. Keys are never cached,
/// logged or included in error messages.
public enum KeyFile {
    /// Returns the trimmed contents of the key file at `path` (a leading `~` is expanded).
    /// Throws when the file is missing, unreadable or empty; the message names only the path.
    public static func read(_ path: String) throws -> String {
        let resolved = expandTilde(path)
        guard let data = FileManager.default.contents(atPath: resolved) else {
            throw ModelClientError.keyFile("key file \(resolved) is not readable")
        }
        let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ModelClientError.keyFile("key file \(resolved) is empty") }
        return key
    }
}

/// Runs `operation` and fails with ``ModelClientError/timedOut(seconds:)`` when it
/// takes longer than `seconds` in total (URLSession's own timeout is an idle timeout).
func withTotalTimeout<T: Sendable>(
    _ seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw ModelClientError.timedOut(seconds: seconds)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw ModelClientError.timedOut(seconds: seconds) }
        return first
    }
}

extension HTTPURLResponse {
    /// True for a 2xx status.
    package var isSuccess: Bool { (200..<300).contains(statusCode) }
}

/// Shortens a response body for an error message.
package func bodySnippet(_ data: Data, limit: Int = 500) -> String {
    let text = String(decoding: data.prefix(limit * 4), as: UTF8.self)
    return text.count > limit ? String(text.prefix(limit)) + "…" : text
}

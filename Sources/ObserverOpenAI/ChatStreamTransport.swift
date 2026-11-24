import Foundation
import ObserverCore

/// Sends a streaming chat request and returns the response body line by line.
/// The production implementation is ``URLSessionChatStreamTransport``; tests
/// inject a scripted one so no network is needed.
public protocol ChatStreamTransport: Sendable {
    /// Sends `request` and returns the response head and the lines of its body as they arrive.
    func open(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, any Error>)
}

/// ``ChatStreamTransport`` on an ephemeral `URLSession`: no cookies, no cache, no credential storage.
/// The request's `timeoutInterval` is the idle limit between chunks.
public struct URLSessionChatStreamTransport: ChatStreamTransport {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    public init() {}

    public func open(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, any Error>) {
        let (bytes, response) = try await Self.session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ModelClientError.invalidResponse("not an HTTP response")
        }
        let lines = AsyncThrowingStream<String, any Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (http, lines)
    }
}

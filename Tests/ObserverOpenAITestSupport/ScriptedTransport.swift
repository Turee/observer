import Foundation
import ObserverOpenAI
import Synchronization
import Testing

/// Replies to each request with the next scripted response and records what was sent.
package final class ScriptedTransport: ChatStreamTransport {
    /// One scripted response: its status and the lines of its body.
    package struct Reply {
        /// The HTTP status.
        package var status = 200
        /// The body, line by line.
        package var lines: [String]

        /// A reply with `status` and `lines`.
        package init(status: Int = 200, lines: [String]) {
            self.status = status
            self.lines = lines
        }
    }

    private let state: Mutex<(replies: [Reply], requests: [URLRequest])>
    /// How long each reply takes to start.
    package let delay: Duration

    /// Answers requests with `replies` in order, then with HTTP 500.
    package init(_ replies: [Reply], delay: Duration = .zero) {
        state = Mutex((replies, []))
        self.delay = delay
    }

    /// The requests sent so far.
    package var requests: [URLRequest] { state.withLock { $0.requests } }

    /// The JSON body of request `index`.
    package func body(_ index: Int) throws -> [String: Any] {
        let data = try #require(requests[index].httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// Records `request` and answers with the next reply.
    package func open(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, any Error>) {
        let reply = state.withLock { state -> Reply in
            state.requests.append(request)
            return state.replies.isEmpty ? Reply(status: 500, lines: ["no reply scripted"]) : state.replies.removeFirst()
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil))
        return (
            response,
            AsyncThrowingStream { continuation in
                for line in reply.lines { continuation.yield(line) }
                continuation.finish()
            }
        )
    }
}

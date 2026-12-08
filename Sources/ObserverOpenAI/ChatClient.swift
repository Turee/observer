import Foundation
import ObserverCore

/// Client for an OpenAI-compatible `POST <baseURL>/chat/completions` endpoint,
/// using the request shape verified against a Qwen3 chat model: temperature 0.2,
/// top_p 0.8, `chat_template_kwargs.enable_thinking = false` (such models think
/// by default, which would consume the whole token budget) and a strict
/// `json_schema` response format. The Bearer key is read from
/// `config.apiKeyFile` for each request and never stored; without a key file
/// the request carries no Authorization header.
public struct ChatClient: ChatCompleting {
    public let config: ChatEndpoint
    private let transport: any HTTPTransport

    public init(config: ChatEndpoint, transport: any HTTPTransport = URLSessionTransport()) {
        self.config = config
        self.transport = transport
    }

    public var modelName: String { config.model }

    public func complete(_ request: ChatRequest) async throws -> ChatResponse {
        guard let base = URL(string: config.baseURL) else {
            throw ObserverError.invalidValue("llm.baseURL is not a URL: \(config.baseURL)")
        }
        var urlRequest = URLRequest(url: base.appending(path: "chat/completions"), timeoutInterval: request.timeout)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try urlRequest.setBearerKey(fromFile: config.apiKeyFile)
        urlRequest.httpBody = try Self.requestBody(request, model: config.model)
        let started = Date()
        let (data, response) = try await transport.send(urlRequest)
        guard response.isSuccess else { throw ModelClientError.http(status: response.statusCode, body: bodySnippet(data)) }
        var parsed = try Self.parseResponse(data)
        parsed.wallSeconds = Date().timeIntervalSince(started)
        return parsed
    }

    /// The JSON body for `request` (exposed for tests).
    public static func requestBody(_ request: ChatRequest, model: String) throws -> Data {
        guard let schema = try JSONSerialization.jsonObject(with: request.schema) as? [String: Any] else {
            throw ObserverError.invalidValue("the response schema is not a JSON object")
        }
        let body: [String: Any] = [
            "model": model,
            "messages": request.messages.map { ["role": $0.role, "content": $0.content] },
            "temperature": 0.2,
            "top_p": 0.8,
            "max_tokens": request.maxTokens,
            "stream": false,
            "chat_template_kwargs": ["enable_thinking": false],
            "response_format": [
                "type": "json_schema",
                "json_schema": ["name": request.schemaName, "strict": true, "schema": schema],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    public static func parseResponse(_ data: Data) throws -> ChatResponse {
        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { var content: String? }
                var message: Message?
                var finish_reason: String?
            }
            struct Usage: Decodable {
                var prompt_tokens: Int?
                var completion_tokens: Int?
            }
            var choices: [Choice]?
            var usage: Usage?
        }
        let response: Response
        do {
            response = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw ModelClientError.invalidResponse("chat completion is not JSON: \(bodySnippet(data))")
        }
        guard let choice = response.choices?.first else {
            throw ModelClientError.invalidResponse("chat completion has no choices: \(bodySnippet(data))")
        }
        return ChatResponse(
            content: choice.message?.content, finishReason: choice.finish_reason,
            promptTokens: response.usage?.prompt_tokens, completionTokens: response.usage?.completion_tokens)
    }
}

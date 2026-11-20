import Foundation

public struct ChatMessage: Codable, Sendable, Equatable {
    public var role: String
    public var content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }

    public static func system(_ content: String) -> ChatMessage { ChatMessage(role: "system", content: content) }
    public static func user(_ content: String) -> ChatMessage { ChatMessage(role: "user", content: content) }
}

/// One structured-output chat completion request.
public struct ChatRequest: Sendable {
    public var messages: [ChatMessage]
    /// JSON schema the answer must follow (sent strict, so the server enforces it by grammar).
    public var schema: Data
    public var schemaName: String
    public var maxTokens: Int
    public var timeout: TimeInterval

    public init(
        messages: [ChatMessage], schema: Data, schemaName: String = "observer_notes", maxTokens: Int = 8192,
        timeout: TimeInterval? = nil
    ) {
        self.messages = messages
        self.schema = schema
        self.schemaName = schemaName
        self.maxTokens = maxTokens
        self.timeout = timeout ?? Self.timeout(promptCharacters: messages.reduce(0) { $0 + $1.content.count })
    }

    /// Single calls of ordinary size get 15 minutes (the shared server may queue);
    /// very long prompts (more than about 60k tokens) get 30 minutes.
    public static func timeout(promptCharacters: Int) -> TimeInterval {
        promptCharacters > 240_000 ? 1800 : 900
    }
}

public struct ChatResponse: Sendable, Equatable {
    public var content: String?
    /// `stop` for a complete answer; `length` means it was cut off at `max_tokens`.
    public var finishReason: String?
    public var promptTokens: Int?
    public var completionTokens: Int?
    public var wallSeconds: Double

    public init(
        content: String?, finishReason: String?, promptTokens: Int? = nil, completionTokens: Int? = nil,
        wallSeconds: Double = 0
    ) {
        self.content = content
        self.finishReason = finishReason
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.wallSeconds = wallSeconds
    }
}

/// Answers chat completion requests. ``ChatClient`` is the HTTP implementation.
public protocol ChatCompleting: Sendable {
    var modelName: String { get }
    func complete(_ request: ChatRequest) async throws -> ChatResponse
}

/// Client for an OpenAI-compatible `POST <baseURL>/chat/completions` endpoint,
/// using the request shape verified against qwen3.8-flash-next: temperature 0.2,
/// top_p 0.8, `chat_template_kwargs.enable_thinking = false` (thinking is on by
/// default and would consume the whole token budget) and a strict
/// `json_schema` response format. The Bearer key is read from
/// `config.apiKeyFile` for each request and never stored.
public struct ChatClient: ChatCompleting {
    public let config: LLMConfig
    private let transport: any HTTPTransport

    public init(config: LLMConfig, transport: any HTTPTransport = URLSessionTransport()) {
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
        urlRequest.setValue("Bearer \(try KeyFile.read(config.apiKeyFile))", forHTTPHeaderField: "Authorization")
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

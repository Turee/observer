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

/// Answers chat completion requests. The HTTP implementation for OpenAI-compatible servers is in ObserverOpenAI.
public protocol ChatCompleting: Sendable {
    var modelName: String { get }
    func complete(_ request: ChatRequest) async throws -> ChatResponse
}

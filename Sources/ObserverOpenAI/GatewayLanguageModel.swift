import Foundation
import FoundationModels
import ObserverCore

/// The configured chat model as a FoundationModels `LanguageModel`, so a
/// `LanguageModelSession` (sessions, tools, streaming, structured output) runs
/// on the same OpenAI-compatible endpoint the pipeline uses.
///
/// Modelled on `ChatCompletionsLanguageModel` in apple/foundation-models-utilities,
/// which cannot be used as it is: it sends no extra body fields, and
/// a Qwen3 chat model thinks by default unless
/// `chat_template_kwargs.enable_thinking` is false (a four-step tool loop took
/// 7 to 21 s with thinking and about 4 s without). This one also reads the
/// Bearer key from `config.apiKeyFile` for each request and never stores it
/// (no Authorization header without a key file).
public struct GatewayLanguageModel: LanguageModel {
    public var config: ChatEndpoint
    /// Lets the model think before it answers. Slower; off by default.
    public var thinking: Bool
    /// The longest wait for the next chunk of an answer, in seconds.
    public var idleTimeout: TimeInterval
    var transport: any ChatStreamTransport

    public init(
        config: ChatEndpoint, thinking: Bool = false, idleTimeout: TimeInterval = 300,
        transport: any ChatStreamTransport = URLSessionChatStreamTransport()
    ) {
        self.config = config
        self.thinking = thinking
        self.idleTimeout = idleTimeout
        self.transport = transport
    }

    public var capabilities: LanguageModelCapabilities {
        LanguageModelCapabilities(
            thinking ? [.toolCalling, .guidedGeneration, .reasoning] : [.toolCalling, .guidedGeneration])
    }

    public var executorConfiguration: Executor.Configuration {
        Executor.Configuration(config: config, thinking: thinking, idleTimeout: idleTimeout, transport: transport)
    }

    public struct Executor: LanguageModelExecutor {
        public typealias Model = GatewayLanguageModel

        public struct Configuration: Hashable, Sendable {
            let config: ChatEndpoint
            let thinking: Bool
            let idleTimeout: TimeInterval
            /// Not part of the identity: two configurations for the same endpoint are the same.
            let transport: any ChatStreamTransport

            public static func == (lhs: Configuration, rhs: Configuration) -> Bool {
                lhs.config == rhs.config && lhs.thinking == rhs.thinking && lhs.idleTimeout == rhs.idleTimeout
            }

            public func hash(into hasher: inout Hasher) {
                hasher.combine(config.baseURL)
                hasher.combine(config.model)
                hasher.combine(config.apiKeyFile)
                hasher.combine(thinking)
                hasher.combine(idleTimeout)
            }
        }

        private let configuration: Configuration

        public init(configuration: Configuration) {
            self.configuration = configuration
        }

        nonisolated(nonsending) public func respond(
            to request: LanguageModelExecutorGenerationRequest, model: GatewayLanguageModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            let config = configuration.config
            guard let base = URL(string: config.baseURL) else {
                throw ObserverError.invalidValue("llm.baseURL is not a URL: \(config.baseURL)")
            }
            var urlRequest = URLRequest(
                url: base.appending(path: "chat/completions"), timeoutInterval: configuration.idleTimeout)
            urlRequest.httpMethod = "POST"
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            try urlRequest.setBearerKey(fromFile: config.apiKeyFile)
            urlRequest.httpBody = try Self.requestBody(request, model: config.model, thinking: configuration.thinking)

            let (response, lines) = try await configuration.transport.open(urlRequest)
            guard (200..<300).contains(response.statusCode) else {
                var body = ""
                for try await line in lines where body.count < 500 { body += line }
                throw ModelClientError.http(status: response.statusCode, body: String(body.prefix(500)))
            }
            try await Self.forward(lines, into: channel, thinking: configuration.thinking)
        }

        // MARK: Request

        /// The JSON body for `request`.
        static func requestBody(
            _ request: LanguageModelExecutorGenerationRequest, model: String, thinking: Bool
        ) throws -> Data {
            // The pipeline's verified sampling settings, unless the caller chose others.
            var temperature = request.generationOptions.temperature ?? 0.2
            var topP = 0.8
            switch request.generationOptions.samplingMode?.kind {
            case .greedy: temperature = 0
            case .randomProbabilityThreshold(let threshold, _): topP = threshold
            default: break
            }
            let tools = request.enabledToolDefinitions.map {
                Wire.Tool(function: .init(name: $0.name, description: $0.description, parameters: $0.parameters))
            }
            let toolChoice: String? =
                switch request.generationOptions.toolCallingMode?.kind {
                case .required: "required"
                case .disallowed: "none"
                default: "auto"
                }
            let body = Wire.Request(
                model: model, messages: try messages(request.transcript), temperature: temperature, topP: topP,
                maxTokens: request.generationOptions.maximumResponseTokens,
                chatTemplateKwargs: ["enable_thinking": thinking],
                tools: tools.isEmpty ? nil : tools, toolChoice: tools.isEmpty ? nil : toolChoice,
                responseFormat: request.schema.map {
                    Wire.ResponseFormat(jsonSchema: .init(name: $0.name, schema: $0))
                })
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(body)
        }

        /// The transcript as chat messages. Earlier reasoning is not sent back: the model does not need it.
        static func messages(_ transcript: FoundationModels.Transcript) throws -> [Wire.Message] {
            var messages: [Wire.Message] = []
            for entry in transcript {
                switch entry {
                case .instructions(let instructions):
                    messages.append(.init(role: "system", content: try text(instructions.segments, in: entry)))
                case .prompt(let prompt):
                    messages.append(.init(role: "user", content: try text(prompt.segments, in: entry)))
                case .toolCalls(let calls):
                    messages.append(
                        .init(
                            role: "assistant",
                            toolCalls: calls.map {
                                Wire.ToolCall(
                                    id: $0.id, function: .init(name: $0.toolName, arguments: $0.arguments.jsonString))
                            }))
                case .toolOutput(let output):
                    messages.append(
                        .init(role: "tool", content: try text(output.segments, in: entry), toolCallID: output.id))
                case .response(let response):
                    let content = try text(response.segments, in: entry)
                    // A turn that only called tools leaves an empty response entry behind.
                    if !content.isEmpty { messages.append(.init(role: "assistant", content: content)) }
                case .reasoning:
                    continue
                default:
                    throw unsupported(entry, "this kind of transcript entry cannot be sent to the chat model")
                }
            }
            return messages
        }

        private static func text(_ segments: [FoundationModels.Transcript.Segment], in entry: FoundationModels.Transcript.Entry) throws -> String {
            try segments.map { segment in
                switch segment {
                case .text(let text): text.content
                case .structure(let structure): structure.content.jsonString
                default: throw unsupported(entry, "attachments cannot be sent to the chat model")
                }
            }.joined(separator: "\n")
        }

        private static func unsupported(_ entry: FoundationModels.Transcript.Entry, _ why: String) -> LanguageModelError {
            .unsupportedTranscriptContent(.init(unsupportedContent: [entry], debugDescription: why))
        }

        // MARK: Response

        /// Forwards the server-sent events in `lines` to the framework.
        static func forward(
            _ lines: AsyncThrowingStream<String, any Error>, into channel: LanguageModelExecutorGenerationChannel,
            thinking: Bool
        ) async throws {
            // One transcript entry per kind for this answer: the framework only
            // joins consecutive events of a kind, and kinds can interleave.
            let responseID = UUID().uuidString
            let reasoningID = UUID().uuidString
            let toolCallsID = UUID().uuidString
            // The first fragment of a tool call carries its id and name; later ones only arguments.
            var calls: [Int: (id: String, name: String)] = [:]
            var wroteText = false

            for try await line in lines {
                guard let chunk = try parse(line) else { continue }
                if let error = chunk.error {
                    throw ModelClientError.invalidResponse("the chat model failed: \(error.message ?? "no message")")
                }
                if let delta = chunk.choices?.first?.delta {
                    if thinking, let reasoning = delta.reasoningContent, !reasoning.isEmpty {
                        await channel.send(
                            .reasoning(entryID: reasoningID, action: .appendText(reasoning, tokenCount: 1)))
                    }
                    if let text = delta.content, !text.isEmpty {
                        wroteText = true
                        await channel.send(.response(entryID: responseID, action: .appendText(text, tokenCount: 1)))
                    }
                    for fragment in delta.toolCalls ?? [] {
                        let index = fragment.index ?? 0
                        let known = calls[index] ?? (id: "", name: "")
                        let call = (
                            id: known.id + (fragment.id ?? ""), name: known.name + (fragment.function?.name ?? "")
                        )
                        calls[index] = call
                        guard !call.id.isEmpty, !call.name.isEmpty else { continue }
                        await channel.send(
                            .toolCalls(
                                entryID: toolCallsID,
                                action: .toolCall(
                                    id: call.id, name: call.name,
                                    action: .appendArguments(fragment.function?.arguments ?? "", tokenCount: 1))))
                    }
                }
                if let usage = chunk.usage {
                    let input = LanguageModelExecutorGenerationChannel.Usage.Input(
                        totalTokenCount: usage.promptTokens ?? 0, cachedTokenCount: 0)
                    let output = LanguageModelExecutorGenerationChannel.Usage.Output(
                        totalTokenCount: usage.completionTokens ?? 0, reasoningTokenCount: 0)
                    // On the entry the answer has, so a turn of tool calls gets no empty response entry.
                    if calls.isEmpty || wroteText {
                        await channel.send(
                            .response(entryID: responseID, action: .updateUsage(input: input, output: output)))
                    } else {
                        await channel.send(
                            .toolCalls(entryID: toolCallsID, action: .updateUsage(input: input, output: output)))
                    }
                }
            }
        }

        /// The chunk in one line of the event stream; nil for blank lines, comments and the end marker.
        static func parse(_ line: String) throws -> Wire.Chunk? {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { return nil }
            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard !payload.isEmpty, payload != "[DONE]" else { return nil }
            do {
                return try JSONDecoder().decode(Wire.Chunk.self, from: Data(payload.utf8))
            } catch {
                throw ModelClientError.invalidResponse("a chat stream event is not JSON: \(payload.prefix(200))")
            }
        }
    }
}

/// The OpenAI chat completions wire format, as far as the agent uses it.
enum Wire {
    struct Request: Encodable {
        var model: String
        var messages: [Message]
        var temperature: Double
        var topP: Double
        var maxTokens: Int?
        var stream = true
        var streamOptions = ["include_usage": true]
        var chatTemplateKwargs: [String: Bool]
        var tools: [Tool]?
        var toolChoice: String?
        var responseFormat: ResponseFormat?

        enum CodingKeys: String, CodingKey {
            case model, messages, temperature, stream, tools
            case topP = "top_p"
            case maxTokens = "max_tokens"
            case streamOptions = "stream_options"
            case chatTemplateKwargs = "chat_template_kwargs"
            case toolChoice = "tool_choice"
            case responseFormat = "response_format"
        }
    }

    struct Message: Encodable {
        var role: String
        var content: String?
        var toolCalls: [ToolCall]?
        var toolCallID: String?

        enum CodingKeys: String, CodingKey {
            case role, content
            case toolCalls = "tool_calls"
            case toolCallID = "tool_call_id"
        }
    }

    struct ToolCall: Encodable {
        struct Function: Encodable {
            var name: String
            var arguments: String
        }
        var id: String
        var type = "function"
        var function: Function
    }

    struct Tool: Encodable {
        struct Function: Encodable {
            var name: String
            var description: String
            var parameters: GenerationSchema
        }
        var type = "function"
        var function: Function
    }

    struct ResponseFormat: Encodable {
        struct JSONSchema: Encodable {
            var name: String
            var strict = true
            var schema: GenerationSchema
        }
        var type = "json_schema"
        var jsonSchema: JSONSchema

        enum CodingKeys: String, CodingKey {
            case type
            case jsonSchema = "json_schema"
        }
    }

    struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                var content: String?
                var reasoningContent: String?
                var toolCalls: [ToolCallFragment]?

                enum CodingKeys: String, CodingKey {
                    case content
                    case reasoningContent = "reasoning_content"
                    case toolCalls = "tool_calls"
                }
            }
            var delta: Delta?
        }
        struct ToolCallFragment: Decodable {
            struct Function: Decodable {
                var name: String?
                var arguments: String?
            }
            var index: Int?
            var id: String?
            var function: Function?
        }
        struct Usage: Decodable {
            var promptTokens: Int?
            var completionTokens: Int?

            enum CodingKeys: String, CodingKey {
                case promptTokens = "prompt_tokens"
                case completionTokens = "completion_tokens"
            }
        }
        struct Failure: Decodable {
            var message: String?
        }
        var choices: [Choice]?
        var usage: Usage?
        var error: Failure?
    }
}

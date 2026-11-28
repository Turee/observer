import Foundation
import FoundationModels
import ObserverAgent
import ObserverCore

/// The chat provider for an OpenAI-compatible endpoint (`openai-compatible`):
/// ``ChatClient`` for summaries, ``ChatImageReader`` for images and
/// ``GatewayLanguageModel`` for the reviewer and the review chat, all on the
/// endpoint and model of ``ChatEndpoint``.
///
/// Every setting is optional: the base URL and the model have defaults, and
/// without a key file requests carry no Authorization header.
public struct OpenAIChatProvider: ChatProvider {
    private let transport: (any HTTPTransport)?

    /// - Parameter transport: the HTTP transport of the chat, the image reader
    ///   and the check; nil (the default) gives each its own ``URLSessionTransport``.
    public init(transport: (any HTTPTransport)? = nil) {
        self.transport = transport
    }

    /// ``ProviderConnection/legacyKind``: `llm` objects from before providers were named are this provider's.
    public var kind: String { ProviderConnection.legacyKind }

    public var name: String { "OpenAI-compatible endpoint" }

    public var settings: [ConnectionSetting] {
        [
            ConnectionSetting(
                key: OpenAISettings.baseURL, label: "Base URL", placeholder: ChatEndpoint.defaultBaseURL,
                help: "An OpenAI-compatible chat endpoint.", isRequired: false),
            ConnectionSetting(key: OpenAISettings.model, label: "Model", placeholder: ChatEndpoint.defaultModel, isRequired: false),
            ConnectionSetting(
                key: OpenAISettings.apiKeyFile, label: "Key file", placeholder: "none",
                help: "Observer reads the key from the key file each time it calls the endpoint; the key itself is "
                    + "never shown or stored. Leave it empty for a server that needs no key.",
                isFilePath: true, isRequired: false),
        ]
    }

    /// A base URL must be http(s) with a host.
    public func normalize(_ value: String, for setting: ConnectionSetting) throws -> String {
        try OpenAISettings.normalize(value, for: setting)
    }

    public func modelName(_ connection: ProviderConnection) -> String { ChatEndpoint(connection).model }

    public func chat(_ connection: ProviderConnection) throws -> any ChatCompleting {
        ChatClient(config: ChatEndpoint(connection), transport: makeTransport())
    }

    public func imageReader(_ connection: ProviderConnection) throws -> any ImageReading {
        ChatImageReader(config: ChatEndpoint(connection), transport: makeTransport())
    }

    public func languageModel(_ connection: ProviderConnection) throws -> any LanguageModel {
        GatewayLanguageModel(config: ChatEndpoint(connection))
    }

    /// `GET <baseURL>/models` with the key from the key file, if any.
    public func check(_ connection: ProviderConnection, timeout: TimeInterval) async -> ProviderCheck {
        let endpoint = ChatEndpoint(connection)
        return await EndpointCheck.run(
            baseURL: endpoint.baseURL, keyFile: endpoint.apiKeyFile, transport: makeTransport(), timeout: timeout)
    }

    private func makeTransport() -> any HTTPTransport { transport ?? URLSessionTransport() }
}

/// The speech-to-text provider for an OpenAI-compatible transcription endpoint
/// (`openai-compatible`): ``STTClient`` on the endpoint, model and language of
/// ``SpeechEndpoint``. Every setting is optional.
public struct OpenAISpeechProvider: SpeechProvider {
    private let transport: (any HTTPTransport)?

    /// - Parameter transport: the HTTP transport of the transcriber and the
    ///   check; nil (the default) gives each its own ``URLSessionTransport``.
    public init(transport: (any HTTPTransport)? = nil) {
        self.transport = transport
    }

    /// ``ProviderConnection/legacyKind``: `stt` objects from before providers were named are this provider's.
    public var kind: String { ProviderConnection.legacyKind }

    public var name: String { "OpenAI-compatible endpoint" }

    public var settings: [ConnectionSetting] {
        [
            ConnectionSetting(
                key: OpenAISettings.baseURL, label: "Base URL", placeholder: SpeechEndpoint.defaultBaseURL,
                help: "An OpenAI-compatible transcription endpoint that understands Finnish.", isRequired: false),
            ConnectionSetting(key: OpenAISettings.model, label: "Model", placeholder: SpeechEndpoint.defaultModel, isRequired: false),
            ConnectionSetting(
                key: OpenAISettings.language, label: "Language", placeholder: SpeechEndpoint.defaultLanguage, isRequired: false),
            ConnectionSetting(
                key: OpenAISettings.apiKeyFile, label: "Key file", placeholder: "none", help: "A key file is optional.",
                isFilePath: true, isRequired: false),
        ]
    }

    /// A base URL must be http(s) with a host.
    public func normalize(_ value: String, for setting: ConnectionSetting) throws -> String {
        try OpenAISettings.normalize(value, for: setting)
    }

    public func modelName(_ connection: ProviderConnection) -> String { SpeechEndpoint(connection).model }

    public func transcriber(_ connection: ProviderConnection) throws -> any SpeechTranscribing {
        STTClient(config: SpeechEndpoint(connection), transport: makeTransport())
    }

    /// `GET <baseURL>/models` with the key from the key file, if any.
    public func check(_ connection: ProviderConnection, timeout: TimeInterval) async -> ProviderCheck {
        let endpoint = SpeechEndpoint(connection)
        return await EndpointCheck.run(
            baseURL: endpoint.baseURL, keyFile: endpoint.apiKeyFile, transport: makeTransport(), timeout: timeout)
    }

    private func makeTransport() -> any HTTPTransport { transport ?? URLSessionTransport() }
}

extension OpenAISettings {
    /// A base URL must be http(s) with a host; other values are kept as they are.
    static func normalize(_ value: String, for setting: ConnectionSetting) throws -> String {
        guard setting.key == baseURL else { return value }
        guard let url = URL(string: value), let scheme = url.scheme, ["http", "https"].contains(scheme), url.host() != nil
        else {
            throw ObserverError.invalidValue("not an http(s) URL: \(value)")
        }
        return value
    }
}

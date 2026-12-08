import Foundation
import FoundationModels
import ObserverAgent
import ObserverCore

/// The chat provider for an OpenAI-compatible endpoint (`openai-compatible`):
/// ``ChatClient`` for summaries, ``ChatImageReader`` for images and
/// ``GatewayLanguageModel`` for the reviewer and the review chat, all on the
/// endpoint and model of ``ChatEndpoint``.
///
/// Only the model must be set, and it has no default: a model name is whatever
/// the user's endpoint serves. Without it the provider makes nothing and its
/// check fails, saying how to set it. It is not ``ConnectionSetting/isRequired``,
/// so a configuration without it can still be saved. The base URL has a
/// default, and without a key file requests carry no Authorization header.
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
            ConnectionSetting(
                key: OpenAISettings.model, label: "Model", placeholder: "not set", isRequired: false, isModel: true),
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

    public func modelName(_ connection: ProviderConnection) -> String { OpenAISettings.modelName(connection) }

    public func chat(_ connection: ProviderConnection) throws -> any ChatCompleting {
        ChatClient(config: try ChatEndpoint(connection), transport: makeTransport())
    }

    public func imageReader(_ connection: ProviderConnection) throws -> any ImageReading {
        ChatImageReader(config: try ChatEndpoint(connection), transport: makeTransport())
    }

    public func languageModel(_ connection: ProviderConnection) throws -> any LanguageModel {
        GatewayLanguageModel(config: try ChatEndpoint(connection))
    }

    /// `GET <baseURL>/models` with the key from the key file, if any; fails
    /// without asking when the model is not set.
    public func check(_ connection: ProviderConnection, timeout: TimeInterval) async -> ProviderCheck {
        await EndpointCheck.run(connection, role: .chat, defaultBaseURL: ChatEndpoint.defaultBaseURL, transport: makeTransport(), timeout: timeout)
    }

    /// The models `GET <baseURL>/models` lists; the model need not be set.
    public func models(_ connection: ProviderConnection, timeout: TimeInterval) async throws -> [String]? {
        try await EndpointCheck.models(
            baseURL: connection[OpenAISettings.baseURL] ?? ChatEndpoint.defaultBaseURL, keyFile: connection[OpenAISettings.apiKeyFile],
            transport: makeTransport(), timeout: timeout)
    }

    private func makeTransport() -> any HTTPTransport { transport ?? URLSessionTransport() }
}

/// The speech-to-text provider for an OpenAI-compatible transcription endpoint
/// (`openai-compatible`): ``STTClient`` on the endpoint, model and language of
/// ``SpeechEndpoint``. Only the model must be set, as with ``OpenAIChatProvider``.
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
            ConnectionSetting(
                key: OpenAISettings.model, label: "Model", placeholder: "not set", isRequired: false, isModel: true),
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

    public func modelName(_ connection: ProviderConnection) -> String { OpenAISettings.modelName(connection) }

    public func transcriber(_ connection: ProviderConnection) throws -> any SpeechTranscribing {
        STTClient(config: try SpeechEndpoint(connection), transport: makeTransport())
    }

    /// `GET <baseURL>/models` with the key from the key file, if any; fails
    /// without asking when the model is not set.
    public func check(_ connection: ProviderConnection, timeout: TimeInterval) async -> ProviderCheck {
        await EndpointCheck.run(connection, role: .speech, defaultBaseURL: SpeechEndpoint.defaultBaseURL, transport: makeTransport(), timeout: timeout)
    }

    /// The models `GET <baseURL>/models` lists; the model need not be set.
    public func models(_ connection: ProviderConnection, timeout: TimeInterval) async throws -> [String]? {
        try await EndpointCheck.models(
            baseURL: connection[OpenAISettings.baseURL] ?? SpeechEndpoint.defaultBaseURL, keyFile: connection[OpenAISettings.apiKeyFile],
            transport: makeTransport(), timeout: timeout)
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

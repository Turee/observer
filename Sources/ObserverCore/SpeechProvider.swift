import Foundation

/// A speech-to-text provider: an ``InferenceProvider`` that makes the
/// ``SpeechTranscribing`` the pipeline sends each track to. Register one in
/// `LiveInference.speechProviders` (ObserverLive) and an `stt` configuration
/// whose ``ProviderConnection/kind`` is its ``InferenceProvider/kind`` uses it.
public protocol SpeechProvider: InferenceProvider {
    /// The transcriber for these settings. Throws (``ObserverError/invalidValue(_:)``)
    /// when they cannot work, for example a required setting that is not set.
    func transcriber(_ connection: ProviderConnection) throws -> any SpeechTranscribing
}

/// The speech-to-text providers this build includes, and the transcriber for
/// the configured one.
public struct SpeechProviders: Sendable {
    /// The registered providers, the default first.
    public let all: [any SpeechProvider]
    /// Their descriptions, keys and checks.
    public let registry: ProviderRegistry

    /// A registry of `providers`; a provider whose kind is already listed is ignored.
    public init(_ providers: [any SpeechProvider]) {
        all = ProviderRegistry.firstOfEachKind(providers, kind: \.kind)
        registry = ProviderRegistry(role: .speech, all)
    }

    /// The configured provider's transcriber; one that throws
    /// ``ProviderUnavailable`` (or the provider's error) when the provider is
    /// not in this build or refuses the settings.
    public func transcriber(for connection: ProviderConnection) -> any SpeechTranscribing {
        guard let provider = all.first(where: { $0.kind == connection.kind }) else {
            return UnavailableProvider(
                error: ProviderUnavailable(message: registry.unknownMessage(connection)), modelName: connection.kind)
        }
        do {
            return try provider.transcriber(connection)
        } catch {
            return UnavailableProvider(error: error, modelName: provider.modelName(connection))
        }
    }
}

import Foundation
import FoundationModels
import ObserverCore

/// A chat provider: an ``InferenceProvider`` that makes, from one `llm`
/// configuration, everything Observer needs from a chat model. Register one in
/// `LiveInference.chatProviders` (ObserverLive) and an `llm` configuration
/// whose ``ProviderConnection/kind`` is its ``InferenceProvider/kind`` uses it.
///
/// The model must follow a strict JSON schema (summaries, ``ChatCompleting``),
/// take an image with text (``ImageReading``) and call tools with guided
/// generation (the transcript reviewer and the review chat run on
/// ``languageModel(_:)``, see ``ChatProviders``).
///
/// Each method throws (``ObserverError/invalidValue(_:)``) when the settings
/// cannot work, for example a required setting that is not set.
public protocol ChatProvider: InferenceProvider {
    /// The structured-output chat the summary uses.
    func chat(_ connection: ProviderConnection) throws -> any ChatCompleting
    /// The image reader a saved image goes to.
    func imageReader(_ connection: ProviderConnection) throws -> any ImageReading
    /// The model as a FoundationModels `LanguageModel`, with tool calling and
    /// guided generation, for the transcript reviewer and the review chat.
    func languageModel(_ connection: ProviderConnection) throws -> any LanguageModel
}

/// A transcript reviewer that also reports what it found, for
/// `observer review --dry-run`. ``TranscriptReviewer`` is one.
public protocol TranscriptReviewRunning: TranscriptReviewing {
    /// Reviews like ``TranscriptReviewing/review(_:in:progress:)`` and reports what it found.
    func run(_ request: ReviewRequest, in workspace: ReviewWorkspace, progress: @escaping @Sendable (String) -> Void)
        async throws -> ReviewReport
}

extension TranscriptReviewer: TranscriptReviewRunning {}

extension UnavailableProvider: TranscriptReviewRunning {
    /// Throws ``UnavailableProvider/error``.
    public func run(
        _ request: ReviewRequest, in workspace: ReviewWorkspace, progress: @escaping @Sendable (String) -> Void
    ) async throws -> ReviewReport { throw error }
}

/// The chat providers this build includes, and what the configured one makes:
/// the summary's chat, the image reader, the transcript reviewer and the review
/// chat, all on the same model.
///
/// When the configured provider is not in this build or refuses its settings,
/// each of them throws (``ProviderUnavailable`` or the provider's error) where
/// it is used, so the pipeline fails that stage and the chat fails that turn
/// with the reason.
public struct ChatProviders: Sendable {
    /// The registered providers, the default first.
    public let all: [any ChatProvider]
    /// Their descriptions, keys and checks.
    public let registry: ProviderRegistry

    /// A registry of `providers`; a provider whose kind is already listed is ignored.
    public init(_ providers: [any ChatProvider]) {
        var seen = Set<String>()
        all = providers.filter { seen.insert($0.kind).inserted }
        registry = ProviderRegistry(role: .chat, all.map { $0 })
    }

    /// The chat the summary uses.
    public func chat(for connection: ProviderConnection) -> any ChatCompleting {
        do {
            return try provider(for: connection).chat(connection)
        } catch {
            return unavailable(connection, error)
        }
    }

    /// The image reader.
    public func imageReader(for connection: ProviderConnection) -> any ImageReading {
        do {
            return try provider(for: connection).imageReader(connection)
        } catch {
            return unavailable(connection, error)
        }
    }

    /// The transcript reviewer on the provider's language model.
    public func reviewer(for connection: ProviderConnection) -> any TranscriptReviewRunning {
        do {
            let provider = try provider(for: connection)
            return Self.reviewer(try provider.languageModel(connection), modelName: provider.modelName(connection))
        } catch {
            return unavailable(connection, error)
        }
    }

    /// The review chat on the provider of `config.llm`, searching each
    /// profile's knowledge base in `brain`. When the provider cannot be used,
    /// every call of the chat throws the reason.
    public func reviewChat(paths: ObserverPaths, config: ObserverConfig, brain: any BrainBackend) -> any ReviewChatting {
        do {
            let model = try provider(for: config.llm).languageModel(config.llm)
            return Self.reviewChat(model, paths: paths, config: config, brain: brain)
        } catch {
            return UnavailableReviewChat(error: error)
        }
    }

    // Generic, so that the provider's `any LanguageModel` is opened into the generic types.
    private static func reviewer<Model: LanguageModel>(_ model: Model, modelName: String) -> any TranscriptReviewRunning {
        TranscriptReviewer(model: model, modelName: modelName)
    }

    private static func reviewChat<Model: LanguageModel>(
        _ model: Model, paths: ObserverPaths, config: ObserverConfig, brain: any BrainBackend
    ) -> any ReviewChatting {
        ReviewChat(paths: paths, config: config, model: model, brain: brain)
    }

    /// The provider `connection` names; throws ``ProviderUnavailable`` when this build does not include it.
    private func provider(for connection: ProviderConnection) throws -> any ChatProvider {
        guard let provider = all.first(where: { $0.kind == connection.kind }) else {
            throw ProviderUnavailable(message: registry.unknownMessage(connection))
        }
        return provider
    }

    private func unavailable(_ connection: ProviderConnection, _ error: any Error) -> UnavailableProvider {
        UnavailableProvider(error: error, modelName: registry.modelName(for: connection))
    }
}

/// The review chat when the chat provider cannot be used: every call throws ``error``.
struct UnavailableReviewChat: ReviewChatting {
    let error: any Error

    func thread(profile: ProfileID, session: SessionID) async throws -> ReviewChatThread { throw error }

    func send(_ text: String, profile: ProfileID, session: SessionID) -> AsyncThrowingStream<ReviewChatEvent, any Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }

    func delete(profile: ProfileID, session: SessionID) async throws -> ReviewChatThread { throw error }
}

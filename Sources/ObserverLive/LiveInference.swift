import ObserverAgent
import ObserverCore
import ObserverOpenAI

/// The inference providers the app and the CLI use, listed in one place so the
/// pipeline, the reviewer, the review chat, the Settings window, the health
/// panel, `observer config` and `observer doctor` all reach the same ones.
///
/// To add a provider, add its target to this target's dependencies in
/// Package.swift and the provider to ``chatProviders`` or ``speechProviders``;
/// see "Adding an inference provider" in the README.
public enum LiveInference {
    /// The registered chat providers (`llm`), the default first.
    static var chatProviders: [any ChatProvider] {
        [
            OpenAIChatProvider()
        ]
    }

    /// The registered speech-to-text providers (`stt`), the default first.
    static var speechProviders: [any SpeechProvider] {
        [
            OpenAISpeechProvider()
        ]
    }

    /// The chat providers, and what the configured one makes.
    public static func chat() -> ChatProviders { ChatProviders(chatProviders) }

    /// The speech-to-text providers, and the configured one's transcriber.
    public static func speech() -> SpeechProviders { SpeechProviders(speechProviders) }

    /// Both registries as the configuration, the Settings window and the health checks see them.
    public static func providers() -> InferenceProviders {
        InferenceProviders(chat: chat().registry, speech: speech().registry)
    }

    /// The transcript reviewer on the configured chat model (`llm`).
    public static func reviewer(config: ObserverConfig) -> any TranscriptReviewRunning {
        chat().reviewer(for: config.llm)
    }

    /// The review chat on the configured chat model, searching each profile's knowledge base (``LiveBrain/backend()``).
    public static func reviewChat(paths: ObserverPaths, config: ObserverConfig) -> any ReviewChatting {
        chat().reviewChat(paths: paths, config: config, brain: LiveBrain.backend())
    }
}

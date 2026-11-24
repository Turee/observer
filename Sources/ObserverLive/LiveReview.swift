import Foundation
import ObserverAgent
import ObserverCore
import ObserverGbrain
import ObserverOpenAI

extension PipelineServices {
    /// These services with the live reviewer (``TranscriptReviewer`` on the
    /// configured chat model, ``GatewayLanguageModel``) when
    /// `config.review.enabled` is true. The CLI and the app add it to
    /// ``liveWithDiarization(config:paths:)``.
    public func withReviewer(config: ObserverConfig) -> PipelineServices {
        var services = self
        if config.review.enabled { services.reviewer = TranscriptReviewer.live(config: config) }
        return services
    }
}

extension TranscriptReviewer where Model == GatewayLanguageModel {
    /// The reviewer on the configured chat model (`llm` in the configuration).
    public static func live(config: ObserverConfig) -> TranscriptReviewer<GatewayLanguageModel> {
        TranscriptReviewer(model: GatewayLanguageModel(config: config.llm), modelName: config.llm.model)
    }
}

extension ReviewChat where Model == GatewayLanguageModel {
    /// The chat on the configured chat model, searching each profile's gbrain server (``GbrainBackend``).
    public static func live(paths: ObserverPaths, config: ObserverConfig) -> ReviewChat<GatewayLanguageModel> {
        ReviewChat(paths: paths, config: config, model: GatewayLanguageModel(config: config.llm), brain: GbrainBackend())
    }
}

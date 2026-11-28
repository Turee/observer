import Foundation
import ObserverCore
import ObserverDiarization
import ObserverVision

extension PipelineServices {
    /// The configured providers (``LiveInference``): the speech-to-text
    /// provider's transcriber, the chat provider's chat for the summary and its
    /// image reader; the bundled prompts, ``LiveBrain/backend()`` as the
    /// knowledge base (``BrainNotConnected`` for a profile without a server)
    /// and Apple Vision text recognition (``VisionTextRecognizer``), without a
    /// diarizer (``liveWithDiarization(config:paths:)`` adds one) and without a
    /// reviewer (``withReviewer(config:)`` adds one).
    public static func live(config: ObserverConfig, paths: ObserverPaths) -> PipelineServices {
        let chat = LiveInference.chat()
        return PipelineServices(
            stt: LiveInference.speech().transcriber(for: config.stt), chat: chat.chat(for: config.llm),
            prompts: { try PromptLibrary.load() }, brain: LiveBrain.backend(), textRecognizer: VisionTextRecognizer(),
            imageReader: chat.imageReader(for: config.llm))
    }

    /// ``live(config:paths:)`` plus the local FluidAudio diarizer
    /// (``LocalSpeakerDiarizer``) when `config.diarization.enabled` is true.
    public static func liveWithDiarization(config: ObserverConfig, paths: ObserverPaths) -> PipelineServices {
        var services = PipelineServices.live(config: config, paths: paths)
        if config.diarization.enabled {
            services.diarizer = LocalSpeakerDiarizer(config: config.diarization, paths: paths)
        }
        return services
    }
}

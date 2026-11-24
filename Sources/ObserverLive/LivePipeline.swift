import Foundation
import ObserverCore
import ObserverDiarization
import ObserverOpenAI
import ObserverVision

extension PipelineServices {
    /// The configured endpoints: ``STTClient``, ``ChatClient``, the bundled prompts,
    /// ``LiveBrain/backend()`` as the knowledge base (``BrainNotConnected`` for a
    /// profile without a server), Apple Vision text recognition (``VisionTextRecognizer``)
    /// and the chat model as the image reader (``ChatImageReader``), without a
    /// diarizer (``liveWithDiarization(config:paths:)`` adds one) and without a
    /// reviewer (``withReviewer(config:)`` adds one).
    public static func live(config: ObserverConfig, paths: ObserverPaths) -> PipelineServices {
        PipelineServices(
            stt: STTClient(config: config.stt), chat: ChatClient(config: config.llm), prompts: { try PromptLibrary.load() },
            brain: LiveBrain.backend(), textRecognizer: VisionTextRecognizer(), imageReader: ChatImageReader(config: config.llm))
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

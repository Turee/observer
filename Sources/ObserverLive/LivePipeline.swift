import Foundation
import ObserverCore
import ObserverDiarization
import ObserverGbrain
import ObserverOpenAI

extension PipelineServices {
    /// The configured endpoints: ``STTClient``, ``ChatClient``, the bundled prompts,
    /// ``GbrainBackend`` as the knowledge base (``BrainNotConnected`` for a
    /// profile without a server), without a diarizer (``liveWithDiarization(config:paths:)``
    /// adds one) and without a reviewer (``withReviewer(config:)`` adds one).
    public static func live(config: ObserverConfig, paths: ObserverPaths) -> PipelineServices {
        PipelineServices(
            stt: STTClient(config: config.stt), chat: ChatClient(config: config.llm), prompts: { try PromptLibrary.load() },
            brain: GbrainBackend())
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

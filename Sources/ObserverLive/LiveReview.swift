import Foundation
import ObserverAgent
import ObserverCore

extension PipelineServices {
    /// These services with the live reviewer (``LiveInference/reviewer(config:)``,
    /// the transcript reviewer on the configured chat model) when
    /// `config.review.enabled` is true. The CLI and the app add it to
    /// ``liveWithDiarization(config:paths:)``.
    public func withReviewer(config: ObserverConfig) -> PipelineServices {
        var services = self
        if config.review.enabled { services.reviewer = LiveInference.reviewer(config: config) }
        return services
    }
}

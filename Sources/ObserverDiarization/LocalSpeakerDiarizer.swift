import Foundation
import ObserverCore

/// The diarizer the pipeline uses: FluidAudio on this machine, with models
/// loaded on first use and kept for the life of the process.
///
/// Models are read from ``DiarizationConfig/resolvedModelDirectory(paths:)``
/// (by default `<root>/models/diarization`, shared by all profiles). When they
/// are missing, the call fails with ``DiarizationError/modelsMissing(_:)`` (and
/// the pipeline transcribes the system track whole) unless
/// ``DiarizationConfig/autoDownload`` was turned on, in which case the first
/// call downloads them once from Hugging Face (about 21 MB); that is the only
/// network access. Calls are serialised by the actor: one diarization at a
/// time, because a single run already saturates the Neural Engine.
public actor LocalSpeakerDiarizer: SpeakerDiarizing {
    public nonisolated let engineName = SpeakerDiarizer.engineName
    /// Where the models are loaded from.
    public nonisolated let store: DiarizationModelStore
    private let autoDownload: Bool
    private let options: DiarizationOptions
    private var loaded: SpeakerDiarizer?

    /// - Parameters:
    ///   - store: model location.
    ///   - autoDownload: download missing models on first use instead of failing.
    public init(store: DiarizationModelStore, autoDownload: Bool = false, options: DiarizationOptions = DiarizationOptions()) {
        self.store = store
        self.autoDownload = autoDownload
        self.options = options
    }

    /// A diarizer configured from `config.diarization`.
    public init(config: DiarizationConfig, paths: ObserverPaths) {
        self.init(
            store: DiarizationModelStore(directory: config.resolvedModelDirectory(paths: paths)),
            autoDownload: config.autoDownload)
    }

    /// Loads the models (downloading them first when allowed and missing).
    /// Calling it again after a success does nothing.
    public func prepare() async throws {
        _ = try await diarizer()
    }

    public func diarize(wavURL: URL) async throws -> DiarizationOutput {
        try await diarizer().diarize(wavURL: wavURL)
    }

    private func diarizer() async throws -> SpeakerDiarizer {
        if let loaded { return loaded }
        if !store.isInstalled {
            guard autoDownload else { throw DiarizationError.modelsMissing(store.missingFiles) }
            try await store.download()
        }
        let diarizer = try SpeakerDiarizer(store: store, options: options)
        loaded = diarizer
        return diarizer
    }
}

extension PipelineServices {
    /// ``PipelineServices/live(config:paths:)`` plus the local FluidAudio
    /// diarizer when `config.diarization.enabled` is true.
    public static func liveWithDiarization(config: ObserverConfig, paths: ObserverPaths) -> PipelineServices {
        var services = PipelineServices.live(config: config, paths: paths)
        if config.diarization.enabled {
            services.diarizer = LocalSpeakerDiarizer(config: config.diarization, paths: paths)
        }
        return services
    }
}

import FluidAudio
import Foundation
import ObserverCore

/// Tuning knobs for ``SpeakerDiarizer``. The defaults are pyannote
/// community-1's except ``vbxFa``, ``minTurnSeconds``, ``minSpeakerSeconds``
/// and ``mergeSimilarity``, which were tuned on Finnish meetings; output
/// is always single-speaker (non-overlapping).
public struct DiarizationOptions: Sendable, Equatable {
    /// AHC cut distance between unit-normalised embeddings, in (0, 2].
    /// Larger values merge more and find fewer speakers.
    public var clusteringThreshold: Double = 0.6
    /// Segmentation window step as a fraction of the 10 s window, in (0, 1].
    /// Smaller values catch shorter turns and cost more time.
    public var segmentationStepRatio: Double = 0.2
    /// Turns shorter than this many seconds are dropped and get no embedding.
    /// FluidAudio's default is 1.0 s; 0.5 s keeps more short turns at no measured cost.
    public var minTurnSeconds: Double = 0.5
    /// VBx speaker-prior precision (pyannote's Fa; pyannote's default is 0.07).
    /// Larger values keep speakers with little speech as separate clusters but
    /// also create spurious tiny clusters, which ``minSpeakerSeconds`` folds back.
    public var vbxFa: Double = 0.2
    /// VBx speaker-prior recall (pyannote's Fb, default 0.8).
    public var vbxFb: Double = 0.8
    /// Speakers with less total speech than this are merged into the speaker
    /// whose embedding is most similar. Set to 0 to keep every cluster.
    /// 5 s left clusters of 8-9 s of noise as speakers of their own in a real
    /// meeting; someone who says less than 15 s is attributed to another voice.
    public var minSpeakerSeconds: Double = 15.0
    /// Clusters whose embeddings have at least this cosine similarity are merged
    /// into one speaker; nil keeps every cluster. ``vbxFa`` at 0.2 splits one
    /// voice into several clusters on real meetings: in the meeting this was
    /// set on (three remote speakers, found as six) the splits of one person
    /// scored 0.81 to 0.91 and different people 0.75 or less.
    public var mergeSimilarity: Double? = 0.8
    /// 10 s windows per segmentation model call, 1...32. Output is identical;
    /// peak memory grows by about 13 MB per window. FluidAudio defaults to 32;
    /// 8 cut the peak footprint of a 47 min recording from 1.1 GB to 0.7 GB
    /// for 35% more time (7 s to 10 s).
    public var segmentationBatchSize: Int = 8
    /// Known exact speaker count, or nil to detect it.
    public var speakerCount: Int?
    /// Lower bound on the detected speaker count, or nil.
    public var minSpeakers: Int?
    /// Upper bound on the detected speaker count, or nil.
    public var maxSpeakers: Int?

    /// Creates the default options.
    public init() {}

    var fluidConfig: OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig()
        config.clustering.threshold = clusteringThreshold
        config.clustering.warmStartFa = vbxFa
        config.clustering.warmStartFb = vbxFb
        config.clustering.numSpeakers = speakerCount
        config.clustering.minSpeakers = minSpeakers
        config.clustering.maxSpeakers = maxSpeakers
        config.segmentation.stepRatio = segmentationStepRatio
        config.segmentation.batchSize = segmentationBatchSize
        config.embedding.minSegmentDurationSeconds = minTurnSeconds
        config.postProcessing.exclusiveSegments = true
        return config
    }
}

/// Splits a recording into speaker turns, entirely on this machine.
///
/// Load the models once with ``init(models:options:)`` and reuse the value.
/// Each ``diarize(wavURL:)`` call builds its own FluidAudio pipeline, so
/// calls never share mutable state; still, run one at a time, because each
/// call already saturates the Neural Engine and needs a few hundred MB.
public struct SpeakerDiarizer: SpeakerDiarizing {
    /// FluidAudio version and model family, recorded in `diarization.json`.
    public static let engineName = "FluidAudio 0.18.4 offline pyannote community-1 (VBx)"

    public var engineName: String { Self.engineName }

    private let models: OfflineDiarizerModels
    private let options: DiarizationOptions

    /// Creates a diarizer from models loaded with
    /// ``DiarizationModelStore/loadOffline()``.
    public init(models: OfflineDiarizerModels, options: DiarizationOptions = DiarizationOptions()) {
        self.models = models
        self.options = options
    }

    /// Convenience: loads the models from `store` without network access.
    public init(store: DiarizationModelStore, options: DiarizationOptions = DiarizationOptions()) throws {
        self.init(models: try store.loadOffline(), options: options)
    }

    /// Diarizes an audio file of any format and sample rate Core Audio can read
    /// (it is resampled to 16 kHz mono internally).
    ///
    /// - Returns: non-overlapping turns numbered by first appearance and one
    ///   ``DiarizedSpeaker`` per speaker. Silence yields no turns.
    public func diarize(wavURL: URL) async throws -> DiarizationOutput {
        let manager = OfflineDiarizerManager(config: options.fluidConfig)
        manager.initialize(models: models)
        let start = Date()
        let result: DiarizationResult
        do {
            result = try await manager.process(wavURL)
        } catch let error as OfflineDiarizationError {
            if case .noSpeechDetected = error {
                return DiarizationOutput(turns: [], speakers: [], processingSeconds: Date().timeIntervalSince(start))
            }
            throw error
        }
        var output = TurnNormalizer.normalize(
            segments: result.segments.map {
                RawSegment(id: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
            },
            embeddings: result.speakerDatabase ?? [:],
            minSpeakerSeconds: options.minSpeakerSeconds,
            mergeSimilarity: options.mergeSimilarity
        )
        output.processingSeconds = Date().timeIntervalSince(start)
        return output
    }
}

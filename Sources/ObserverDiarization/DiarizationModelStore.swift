import CoreML
import FluidAudio
import Foundation

/// Locates, downloads and loads the Core ML models used for speaker diarization.
///
/// The models are FluidAudio's offline pyannote community-1 pipeline
/// (segmentation, filter-bank, WeSpeaker embedding and PLDA models) from the
/// Hugging Face repository `FluidInference/speaker-diarization-coreml`.
/// They live in `<directory>/speaker-diarization/` (about 21 MB).
///
/// Only ``download()`` touches the network. ``loadOffline()`` reads the files
/// with `MLModel(contentsOf:)` and never calls FluidAudio's downloader, so a
/// missing or damaged file fails with ``DiarizationError/modelsMissing(_:)``
/// instead of triggering a download.
public struct DiarizationModelStore: Sendable {
    /// Directory that holds the `speaker-diarization` model folder.
    public let directory: URL

    /// Name of the folder FluidAudio's downloader creates inside ``directory``.
    public static let repositoryFolder = "speaker-diarization"

    /// Files that must be present for ``loadOffline()`` to succeed.
    public static let requiredFiles = [
        "Segmentation.mlmodelc",
        "FBank.mlmodelc",
        "Embedding.mlmodelc",
        "PldaRho.mlmodelc",
        "plda-parameters.json",
    ]

    /// Creates a store rooted at `directory`.
    public init(directory: URL) {
        self.directory = directory
    }

    /// `~/Library/Application Support/Observer/models/diarization`.
    public static func defaultDirectory() -> URL {
        URL.applicationSupportDirectory
            .appending(path: "Observer/models/diarization", directoryHint: .isDirectory)
    }

    /// Folder that holds the model files.
    public var repositoryURL: URL {
        directory.appending(path: Self.repositoryFolder, directoryHint: .isDirectory)
    }

    /// Required files that are not on disk. Empty when the models are installed.
    public var missingFiles: [String] {
        Self.requiredFiles.filter {
            !FileManager.default.fileExists(atPath: repositoryURL.appending(path: $0).path)
        }
    }

    /// True when every required model file is on disk.
    public var isInstalled: Bool { missingFiles.isEmpty }

    /// Downloads any missing model files from Hugging Face into ``directory``.
    ///
    /// This is the only network call in the module. It is a no-op apart from
    /// a local revision check when the files are already present.
    public func download() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try await OfflineDiarizerModels.load(from: directory)
    }

    /// Loads the models from disk without any network access.
    ///
    /// The segmentation, embedding and PLDA models use all compute units; the
    /// filter-bank model runs on the CPU, as FluidAudio does.
    /// - Throws: ``DiarizationError/modelsMissing(_:)`` when files are absent.
    public func loadOffline() throws -> OfflineDiarizerModels {
        let missing = missingFiles
        guard missing.isEmpty else { throw DiarizationError.modelsMissing(missing) }
        let start = Date()
        let segmentation = try loadModel("Segmentation.mlmodelc", units: .all)
        let embedding = try loadModel("Embedding.mlmodelc", units: .all)
        let plda = try loadModel("PldaRho.mlmodelc", units: .all)
        let fbank = try loadModel("FBank.mlmodelc", units: .cpuOnly)
        let psi = try PLDAParameters.loadPsi(from: repositoryURL.appending(path: "plda-parameters.json"))
        return OfflineDiarizerModels(
            segmentationModel: segmentation,
            fbankModel: fbank,
            embeddingModel: embedding,
            pldaRhoModel: plda,
            pldaPsi: psi,
            compilationDuration: Date().timeIntervalSince(start)
        )
    }

    private func loadModel(_ name: String, units: MLComputeUnits) throws -> MLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        configuration.allowLowPrecisionAccumulationOnGPU = true
        return try MLModel(contentsOf: repositoryURL.appending(path: name), configuration: configuration)
    }
}

/// Reads the PLDA `psi` vector that FluidAudio's private loader also reads.
enum PLDAParameters {
    private struct File: Decodable {
        struct Tensor: Decodable { let data_base64: String }
        let tensors: [String: Tensor]
    }

    static func loadPsi(from url: URL) throws -> [Double] {
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        guard
            let base64 = file.tensors["psi"]?.data_base64,
            let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
            data.count >= MemoryLayout<Float>.size
        else { throw DiarizationError.modelsMissing(["plda-parameters.json (psi)"]) }
        var floats = [Float](repeating: 0, count: data.count / MemoryLayout<Float>.size)
        _ = floats.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return floats.map(Double.init)
    }
}

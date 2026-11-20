import Foundation
import Testing

@testable import ObserverDiarization
import ObserverCore

/// Model-backed tests run only when the environment names the models and a
/// recording with a known speaker count:
/// `OBSERVER_DIARIZATION_MODELS=<dir> OBSERVER_DIARIZATION_WAV=<file> OBSERVER_DIARIZATION_SPEAKERS=<n> swift test`
@Suite struct SpeakerDiarizerTests {
    private static let environment = ProcessInfo.processInfo.environment
    private static let configured =
        environment["OBSERVER_DIARIZATION_MODELS"] != nil && environment["OBSERVER_DIARIZATION_WAV"] != nil

    @Test func missingModelsFailWithoutDownloading() throws {
        let empty = FileManager.default.temporaryDirectory.appending(path: "no-models-\(UUID().uuidString)")
        let store = DiarizationModelStore(directory: empty)
        #expect(!store.isInstalled)
        #expect(throws: DiarizationError.modelsMissing(DiarizationModelStore.requiredFiles)) {
            _ = try store.loadOffline()
        }
        #expect(!FileManager.default.fileExists(atPath: empty.path))
    }

    @Test(.enabled(if: configured)) func diarizesARecordingWithTheExpectedSpeakerCount() async throws {
        let store = DiarizationModelStore(directory: URL(filePath: Self.environment["OBSERVER_DIARIZATION_MODELS"] ?? ""))
        let diarizer = try SpeakerDiarizer(store: store)
        let output = try await diarizer.diarize(wavURL: URL(filePath: Self.environment["OBSERVER_DIARIZATION_WAV"] ?? ""))
        if let expected = Self.environment["OBSERVER_DIARIZATION_SPEAKERS"].flatMap(Int.init) {
            #expect(output.speakers.count == expected)
        }
        #expect(!output.turns.isEmpty)
        #expect(zip(output.turns, output.turns.dropFirst()).allSatisfy { $0.end <= $1.start })
        #expect(output.speakers.allSatisfy { $0.embedding.count == 256 && $0.speechSeconds > 0 })
        let ranges = TranscriptionRangePlanner.ranges(from: output.turns)
        #expect(ranges.allSatisfy { $0.duration <= 28 && $0.duration >= 0.5 })
    }
}

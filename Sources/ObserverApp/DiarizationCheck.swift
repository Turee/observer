import Foundation
import ObserverCore
import ObserverDiarization

/// Headless check that speaker diarization works inside the app bundle:
/// `Observer --diarization-check --audio FILE --out REPORT`.
///
/// Uses `config.diarization` from `$OBSERVER_HOME` (so the model directory and
/// auto-download setting apply), diarizes the file and writes a key=value
/// report. Exit code 0 on success, 1 on a diarization error, 2 on bad arguments.
enum DiarizationCheck {
    static func run(arguments: [String]) async -> Int32 {
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        guard let audio = value("--audio") else {
            FileHandle.standardError.write(Data("usage: --diarization-check --audio FILE [--out FILE]\n".utf8))
            return 2
        }
        let paths = ObserverPaths.fromEnvironment()
        var report: [String: String] = ["bundle": Bundle.main.bundlePath, "audio": audio]
        var code: Int32 = 0
        do {
            let config = try ConfigStore(paths: paths).load()
            let diarizer = LocalSpeakerDiarizer(config: config.diarization, paths: paths)
            report["models"] = diarizer.store.repositoryURL.path
            let loadStart = Date()
            try await diarizer.prepare()
            report["modelLoadSeconds"] = String(format: "%.2f", Date().timeIntervalSince(loadStart))
            let output = try await diarizer.diarize(wavURL: URL(fileURLWithPath: audio))
            report["speakers"] = String(output.speakers.count)
            report["turns"] = String(output.turns.count)
            report["processingSeconds"] = String(format: "%.2f", output.processingSeconds)
            report["speechSeconds"] = output.speakers
                .map { String(format: "%@=%.1f", $0.label, $0.speechSeconds) }.joined(separator: ",")
            report["embeddingDimensions"] = String(output.speakers.first?.embedding.count ?? 0)
        } catch {
            report["error"] = "\(error)"
            code = 1
        }
        let text = report.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n") + "\n"
        if let out = value("--out") {
            do {
                try writeAtomically(Data(text.utf8), to: URL(fileURLWithPath: out))
            } catch {
                FileHandle.standardError.write(Data("cannot write \(out): \(error)\n".utf8))
                return 2
            }
        } else {
            print(text, terminator: "")
        }
        return code
    }
}

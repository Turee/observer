import Foundation

/// Settings for in-app speaker diarization of a meeting's system-audio track
/// (`diarization` in `config.json`). Missing or malformed fields decode with defaults.
public struct DiarizationConfig: Codable, Sendable, Equatable {
    /// Cosine similarity a speaker needs to match a voice print. Measured on
    /// Finnish speech: same speaker 0.85-0.99, different speakers at most 0.68.
    public static let defaultMatchThreshold = 0.75

    /// Diarize meetings before transcription (on by default). When false, the
    /// system track is transcribed whole and labelled "Muut".
    public var enabled: Bool
    /// Folder holding the `speaker-diarization` model folder; nil = `<root>/models/diarization`.
    public var modelDirectory: String?
    /// Download missing models (once, from Hugging Face) the first time a
    /// meeting is processed. Off by default: Hugging Face is not one of the
    /// configured endpoints, so the models are fetched only on request
    /// (`observer speakers models --download`). Without them the system track
    /// is transcribed whole, with a warning.
    public var autoDownload: Bool
    /// See ``defaultMatchThreshold``.
    public var matchThreshold: Double
    /// Speakers with less speech than this are never matched to a voice print
    /// (short embeddings are unreliable).
    public var minimumMatchSeconds: Double
    /// Naming a speaker with less speech than this relabels it but enrols no voice print.
    public var minimumEnrolSeconds: Double

    public init(
        enabled: Bool = true, modelDirectory: String? = nil, autoDownload: Bool = false,
        matchThreshold: Double = defaultMatchThreshold, minimumMatchSeconds: Double = 8,
        minimumEnrolSeconds: Double = 20
    ) {
        self.enabled = enabled
        self.modelDirectory = modelDirectory
        self.autoDownload = autoDownload
        self.matchThreshold = matchThreshold
        self.minimumMatchSeconds = minimumMatchSeconds
        self.minimumEnrolSeconds = minimumEnrolSeconds
    }

    /// The model folder: ``modelDirectory`` (with `~` expanded) or `<root>/models/diarization`.
    public func resolvedModelDirectory(paths: ObserverPaths) -> URL {
        if let modelDirectory {
            return URL(fileURLWithPath: expandTilde(modelDirectory), isDirectory: true)
        }
        return paths.modelsDirectory.appending(path: "diarization", directoryHint: .isDirectory)
    }

    enum CodingKeys: String, CodingKey {
        case enabled, modelDirectory, autoDownload, matchThreshold, minimumMatchSeconds, minimumEnrolSeconds
    }

    public init(from decoder: any Decoder) throws {
        let defaults = DiarizationConfig()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? defaults.enabled
        let directory = (try? container.decodeIfPresent(String.self, forKey: .modelDirectory)) ?? nil
        modelDirectory = (directory?.isEmpty ?? true) ? nil : directory
        autoDownload = (try? container.decodeIfPresent(Bool.self, forKey: .autoDownload)) ?? defaults.autoDownload
        matchThreshold = (try? container.decodeIfPresent(Double.self, forKey: .matchThreshold)) ?? defaults.matchThreshold
        minimumMatchSeconds =
            (try? container.decodeIfPresent(Double.self, forKey: .minimumMatchSeconds)) ?? defaults.minimumMatchSeconds
        minimumEnrolSeconds =
            (try? container.decodeIfPresent(Double.self, forKey: .minimumEnrolSeconds)) ?? defaults.minimumEnrolSeconds
    }

    /// Keys accepted by ``set(key:value:)``, without the `diarization.` prefix.
    public static let settableKeys = [
        "enabled", "modelDirectory", "autoDownload", "matchThreshold", "minimumMatchSeconds", "minimumEnrolSeconds",
    ]

    /// Sets one of ``settableKeys`` from text. An empty `modelDirectory` resets it to the default.
    public mutating func set(key: String, value: String) throws {
        func bool() throws -> Bool {
            switch value.lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: throw ObserverError.invalidValue("diarization.\(key) must be true or false")
            }
        }
        func number(_ range: ClosedRange<Double>) throws -> Double {
            guard let number = Double(value), range.contains(number) else {
                throw ObserverError.invalidValue(
                    "diarization.\(key) must be a number from \(range.lowerBound) to \(range.upperBound)")
            }
            return number
        }
        switch key {
        case "enabled": enabled = try bool()
        case "modelDirectory": modelDirectory = value.isEmpty ? nil : value
        case "autoDownload": autoDownload = try bool()
        case "matchThreshold": matchThreshold = try number(0...1)
        case "minimumMatchSeconds": minimumMatchSeconds = try number(0...3600)
        case "minimumEnrolSeconds": minimumEnrolSeconds = try number(0...3600)
        default:
            throw ObserverError.invalidValue("unknown key diarization.\(key)")
        }
    }

    /// Problems with the values; empty when valid.
    func validate() -> [String] {
        var issues: [String] = []
        if !(0...1).contains(matchThreshold) { issues.append("diarization.matchThreshold must be in 0...1") }
        if minimumMatchSeconds < 0 || minimumEnrolSeconds < 0 {
            issues.append("diarization minimum seconds must not be negative")
        }
        if let modelDirectory, !expandTilde(modelDirectory).hasPrefix("/") {
            issues.append("diarization.modelDirectory must be an absolute path: \(modelDirectory)")
        }
        return issues
    }
}

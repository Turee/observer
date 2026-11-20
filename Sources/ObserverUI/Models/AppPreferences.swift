import Foundation
import ObserverCore

/// App-only preferences, kept in `<root>/app-preferences.json` next to `config.json`
/// (not in user defaults, so a scratch `OBSERVER_HOME` keeps every run separate).
/// The file is written only when a value changes, never at launch.
public struct AppPreferences: Codable, Sendable, Equatable {
    public static let fileName = "app-preferences.json"

    /// Post a notification when a session finishes processing (off by default).
    public var notifyWhenProcessed: Bool
    /// What the last recording showed about system-audio access.
    public var systemAudio: SystemAudioObservation

    public init(notifyWhenProcessed: Bool = false, systemAudio: SystemAudioObservation = .none) {
        self.notifyWhenProcessed = notifyWhenProcessed
        self.systemAudio = systemAudio
    }

    enum CodingKeys: String, CodingKey { case notifyWhenProcessed, systemAudio }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        notifyWhenProcessed = (try? container.decodeIfPresent(Bool.self, forKey: .notifyWhenProcessed)) ?? false
        systemAudio = (try? container.decodeIfPresent(SystemAudioObservation.self, forKey: .systemAudio)) ?? .none
    }

    /// Reads the preferences; a missing or unreadable file gives the defaults.
    public static func load(paths: ObserverPaths) -> AppPreferences {
        let url = paths.root.appending(path: fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else { return AppPreferences() }
        return (try? JSONDecoder().decode(AppPreferences.self, from: data)) ?? AppPreferences()
    }

    public func save(paths: ObserverPaths) throws {
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writeAtomically(try encoder.encode(self), to: paths.root.appending(path: Self.fileName))
    }
}

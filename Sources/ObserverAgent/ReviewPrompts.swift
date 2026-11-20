import Foundation
import ObserverCore

/// The reviewer's and the chat's prompts, shipped as the package resource
/// `Observer_ObserverAgent.bundle/…/review` (`Sources/ObserverAgent/Resources/review`).
///
/// Found the same way as ObserverCore's ``PromptLibrary`` (see
/// ``PromptLibrary/resourceBundleCandidates(named:)``): `Contents/Resources` of
/// the app, next to the CLI, or next to a test bundle. Loading throws instead
/// of crashing when the bundle is missing.
public struct ReviewPrompts: Sendable {
    public static let bundleName = "Observer_ObserverAgent.bundle"

    /// One prompt file, `<rawValue>.txt`.
    public enum Name: String, Sendable, CaseIterable {
        /// Finds suspect terms in one part of the transcript.
        case suspectsSystem = "suspects.system"
        case suspectsUser = "suspects.user"
        /// Settles a batch of suspects with tools.
        case settleSystem = "settle.system"
        case settleUser = "settle.user"
        /// The review chat.
        case chatSystem = "chat.system"
    }

    /// The directory holding the prompt files.
    public let directory: URL
    private let texts: [Name: String]

    /// Loads from the first resource bundle found.
    public static func load() throws -> ReviewPrompts {
        let candidates = PromptLibrary.resourceBundleCandidates(named: bundleName)
        for candidate in candidates {
            for root in [
                candidate.appending(path: "Contents/Resources/review", directoryHint: .isDirectory),
                candidate.appending(path: "review", directoryHint: .isDirectory),
            ] where FileManager.default.fileExists(atPath: root.appending(path: "settle.system.txt").path) {
                return try ReviewPrompts(directory: root)
            }
        }
        throw ObserverError.notFound(
            "review prompts not found: no \(bundleName) in "
                + candidates.map { $0.deletingLastPathComponent().path }.joined(separator: ", "))
    }

    /// Loads every prompt from `directory` (for example the source folder while tuning prompts).
    public init(directory: URL) throws {
        self.directory = directory
        var texts: [Name: String] = [:]
        for name in Name.allCases {
            let url = directory.appending(path: "\(name.rawValue).txt")
            guard let data = FileManager.default.contents(atPath: url.path) else {
                throw ObserverError.notFound("prompt \(url.path) is missing")
            }
            texts[name] = String(decoding: data, as: UTF8.self)
        }
        self.texts = texts
    }

    /// The prompt with every `{{KEY}}` replaced by `values[KEY]`.
    public func text(_ name: Name, _ values: [String: String] = [:]) -> String {
        PromptLibrary.render(texts[name] ?? "", values).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

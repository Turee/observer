import Foundation
import ObserverCore
import Observation

/// "Save clipboard as thread": stores the clipboard text as a `slackThread`
/// session of the active profile, which is then queued for processing.
///
/// ``refresh()`` never reads the text unless macOS allows it silently; the text
/// is read in ``save()``, which runs only when the user clicks Save.
@MainActor
@Observable
public final class ClipboardModel {
    public private(set) var contents: ClipboardContents = .empty
    /// Optional title; the summary's title is used when it is empty.
    public var title = ""
    /// The result of the last save, for the panel.
    public private(set) var message: String?
    public private(set) var failed = false

    /// Called with the new session after a successful save.
    @ObservationIgnored public var onSaved: (@MainActor (SessionMeta) -> Void)?

    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private let paths: ObserverPaths
    @ObservationIgnored private let profile: @MainActor () -> ProfileID

    public init(services: AppServices, paths: ObserverPaths, profile: @escaping @MainActor () -> ProfileID) {
        self.services = services
        self.paths = paths
        self.profile = profile
    }

    public var hasText: Bool { contents != .empty }

    /// "1 240 characters, 210 words", "Text on the clipboard" or "No text on the clipboard".
    public var summary: String {
        switch contents {
        case .empty: "No text on the clipboard"
        case .text(let characters, let words):
            "\(Formatting.count(characters, "character")), \(Formatting.count(words, "word"))"
        case .textNotInspected: "Text on the clipboard (size shown after saving)"
        }
    }

    public func refresh() { contents = services.clipboard.peek() }

    /// Reads the clipboard and creates the session. Returns true on success.
    @discardableResult
    public func save() -> Bool {
        message = nil
        failed = false
        guard let text = services.clipboard.readText(),
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            fail("The clipboard holds no text")
            return false
        }
        do {
            let meta = try SessionImport.captureText(
                store: SessionStore(paths: paths), profile: profile(), kind: .slackThread,
                title: title.trimmingCharacters(in: .whitespacesAndNewlines), text: text, startedAt: services.now())
            let measured = Self.measure(text)
            if case .text(_, let words) = measured {
                message = "Saved \(Formatting.count(words, "word")); summarising in the background"
            }
            contents = measured
            title = ""
            onSaved?(meta)
            return true
        } catch {
            fail("Could not save: \(ProcessingQueue.describe(error))")
            return false
        }
    }

    public func dismissMessage() { message = nil }

    private func fail(_ text: String) {
        message = text
        failed = true
    }

    /// Character and word counts of `text`.
    public static func measure(_ text: String) -> ClipboardContents {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        return .text(characters: trimmed.count, words: trimmed.split(whereSeparator: \.isWhitespace).count)
    }
}

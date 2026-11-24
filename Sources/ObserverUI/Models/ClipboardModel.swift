import Foundation
import ObserverCore
import Observation

/// "Save clipboard as thread": stores the clipboard text as a `slackThread`
/// session of the active profile, which is then queued for processing. An
/// image on the clipboard is saved through the "Save Image" dialog
/// (``imageCapture``) as a `slackThread` too.
///
/// ``refresh()`` never reads the text unless macOS allows it silently, and never
/// reads an image; the text is read in ``save()``, which runs only when the user
/// clicks Save, and the image in ``startImageCapture()``, after the user clicked
/// "Save Image…". When the clipboard holds both text and an image, both can be
/// saved: the text row stays as it is and the image gets a row of its own.
@MainActor
@Observable
public final class ClipboardModel {
    public private(set) var contents: ClipboardContents = .empty
    /// Whether an image (or a copied file) is on the clipboard, from its types only.
    public private(set) var image: ClipboardImage = .none
    /// The "Save Image" dialog.
    public let imageCapture: ImageCaptureModel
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

    /// Saves into the profile `profile()` returns; `config()` is the current
    /// configuration, for what the "Save Image" dialog says about reading the image.
    public init(
        services: AppServices, paths: ObserverPaths, profile: @escaping @MainActor () -> ProfileID,
        config: @escaping @MainActor () -> ObserverConfig
    ) {
        self.services = services
        self.paths = paths
        self.profile = profile
        imageCapture = ImageCaptureModel(services: services, paths: paths, profile: profile, config: config)
        imageCapture.onSaved = { [unowned self] meta, size in
            failed = false
            message = "Saved the image (\(size.width) × \(size.height)); reading it in the background"
            onSaved?(meta)
        }
    }

    public var hasText: Bool { contents != .empty }

    /// True when the clipboard holds an image or a copied file that may be one.
    public var hasImage: Bool { image != .none }

    /// "1 240 characters, 210 words", "Text on the clipboard" or "No text on the
    /// clipboard"; "Image on the clipboard" when there is an image but no text.
    public var summary: String {
        switch contents {
        case .empty where image == .image: "Image on the clipboard"
        case .empty where image == .file: "A copied file on the clipboard"
        case .empty: "No text on the clipboard"
        case .text(let characters, let words):
            "\(Formatting.count(characters, "character")), \(Formatting.count(words, "word"))"
        case .textNotInspected: "Text on the clipboard (size shown after saving)"
        }
    }

    /// The line next to "Save Image…".
    public var imageLine: String {
        switch (hasText, image) {
        case (true, .file): "Also a copied file"
        case (true, _): "Also an image"
        case (false, .file): "Saved if the file is an image"
        case (false, _): "Saved as a thread, with a note"
        }
    }

    /// Looks at the clipboard's types (and the text, when macOS allows it silently).
    public func refresh() {
        contents = services.clipboard.peek()
        image = services.clipboard.peekImage()
    }

    /// Reads the image into the "Save Image" dialog. Call only after the user
    /// clicked "Save Image…": reading may show macOS's pasteboard-access alert.
    public func startImageCapture() {
        message = nil
        failed = false
        imageCapture.load(image)
    }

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

import CoreGraphics
import Foundation
import ObserverCore
import Observation

/// The "Save Image" dialog: the image on the clipboard, an optional title and
/// an optional note, saved as a `slackThread` session whose `transcribed`
/// stage reads the image (``SessionImport/captureImage(store:profile:kind:title:data:note:startedAt:)``).
///
/// The clipboard is read only in ``load(_:)``, which runs after the user clicked
/// "Save Image…" in the panel, so the panel itself never shows macOS's
/// pasteboard-access alert.
@MainActor
@Observable
public final class ImageCaptureModel {
    /// The image's bytes as read from the clipboard; nil before reading and after saving.
    public private(set) var image: Data?
    /// The image's pixel size, as displayed.
    public private(set) var size: SessionImage.Size?
    /// A preview of the image, at most ``previewPixels`` on its longer side.
    public private(set) var preview: CGImage?
    /// Optional title; the summary's title is used when it is empty.
    public var title = ""
    /// Optional context for reading the image, given to the chat model with it.
    public var note = ""
    /// Why the image could not be read or saved.
    public private(set) var error: String?
    /// True while ``save()`` converts and stores the image off the main thread.
    public private(set) var isSaving = false

    /// The preview's longer side in pixels (sharp at 2× in the dialog).
    public static let previewPixels = 1_000

    /// Called with the new session and the image's size after a successful save.
    @ObservationIgnored public var onSaved: (@MainActor (SessionMeta, SessionImage.Size) -> Void)?

    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private let paths: ObserverPaths
    @ObservationIgnored private let profile: @MainActor () -> ProfileID
    @ObservationIgnored private let config: @MainActor () -> ObserverConfig

    /// A dialog that saves into the profile `profile()` returns, read with the settings `config()` returns.
    public init(
        services: AppServices, paths: ObserverPaths, profile: @escaping @MainActor () -> ProfileID,
        config: @escaping @MainActor () -> ObserverConfig
    ) {
        self.services = services
        self.paths = paths
        self.profile = profile
        self.config = config
    }

    /// True when there is an image to save and no save is running.
    public var canSave: Bool { image != nil && !isSaving }

    /// "1280 × 720 pixels".
    public var sizeText: String? { size.map { "\($0.width) × \($0.height) pixels" } }

    /// Where the image goes when it is read, from the configuration.
    public var readingHint: String {
        let config = config()
        guard config.image.modelReading else {
            return "Its text is recognised on this Mac and saved as it is. The image is not sent anywhere."
        }
        return "Its text is recognised on this Mac, then the chat model \(services.health.providers.chat.modelName(for: config.llm)) reads the image with your note. The image is not sent to the memory engine."
    }

    /// Reads the image from the clipboard (call only after the user clicked).
    /// `expected` is what the panel saw, for the error when nothing usable is there.
    public func load(_ expected: ClipboardImage) {
        error = nil
        image = nil
        size = nil
        preview = nil
        // The header alone can be valid while the pixels cannot be decoded: no preview means no image.
        guard let data = services.clipboard.readImage(), let size = SessionImage.size(of: data),
            let preview = SessionImage.thumbnail(of: data, maxPixelSize: Self.previewPixels)
        else {
            error =
                expected == .file
                ? "The copied file is not an image. Copy a screenshot or an image file, then try again."
                : "The clipboard holds no image. Copy a screenshot or an image, then try again."
            return
        }
        image = data
        self.size = size
        self.preview = preview
    }

    /// Creates the session from the image, title and note. Converting and
    /// storing a large image runs off the main thread; meanwhile ``isSaving``
    /// is true and a second call returns false. Returns true on success; the
    /// dialog is then empty again. On failure ``error`` says why.
    @discardableResult
    public func save() async -> Bool {
        guard !isSaving else { return false }
        guard let image else {
            error = "The clipboard holds no image. Copy a screenshot or an image, then try again."
            return false
        }
        error = nil
        isSaving = true
        defer { isSaving = false }
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let store = SessionStore(paths: paths)
        let profile = profile()
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let startedAt = services.now()
        let size = size ?? SessionImage.Size(width: 0, height: 0)
        do {
            let meta = try await Task.detached(priority: .userInitiated) {
                try SessionImport.captureImage(
                    store: store, profile: profile, kind: .slackThread, title: title, data: image,
                    note: note.isEmpty ? nil : note, startedAt: startedAt)
            }.value
            discard()
            onSaved?(meta, size)
            return true
        } catch {
            self.error = "Could not save: \(ProcessingQueue.describe(error))"
            return false
        }
    }

    /// Forgets the image, the title, the note and any error (Cancel, or the dialog closed).
    public func discard() {
        image = nil
        size = nil
        preview = nil
        title = ""
        note = ""
        error = nil
    }
}

import AppKit
import CoreGraphics
import Foundation
import ObserverCore
import Testing

@testable import ObserverUI

/// A `width`×`height` PNG: white with a dark bar.
func testPNG(width: Int = 40, height: Int = 20) throws -> Data {
    let context = try #require(
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
    context.fill(CGRect(x: 2, y: 2, width: width / 2, height: height / 4))
    return try SessionImage.png(try #require(context.makeImage()))
}

@MainActor
@Suite struct ImageCaptureTests {
    @Test func anImageOnTheClipboardIsSeenWithoutReadingIt() throws {
        let harness = Harness(paths: try makeHome())
        harness.clipboard.image = try testPNG()
        let app = harness.app()
        app.clipboard.refresh()
        #expect(app.clipboard.image == .image)
        #expect(app.clipboard.hasImage)
        #expect(!app.clipboard.hasText)
        #expect(app.clipboard.summary == "Image on the clipboard")
        #expect(app.clipboard.imageLine == "Saved as a thread, with a note")
        #expect(harness.clipboard.imageReads == 0)
        #expect(app.clipboard.imageCapture.image == nil)

        harness.clipboard.image = nil
        harness.clipboard.fileCopied = true
        app.clipboard.refresh()
        #expect(app.clipboard.summary == "A copied file on the clipboard")
        #expect(app.clipboard.imageLine == "Saved if the file is an image")
        #expect(harness.clipboard.imageReads == 0)
    }

    @Test func textAloneLooksAsBefore() throws {
        let harness = Harness(paths: try makeHome())
        harness.clipboard.text = "yksi kaksi"
        let app = harness.app()
        app.clipboard.refresh()
        #expect(!app.clipboard.hasImage)
        #expect(app.clipboard.summary == "10 characters, 2 words")
        harness.clipboard.text = nil
        app.clipboard.refresh()
        #expect(app.clipboard.summary == "No text on the clipboard")
    }

    @Test func savesTheImageWithTitleAndNoteAndQueuesIt() async throws {
        let harness = Harness(paths: try makeHome())
        let png = try testPNG()
        harness.clipboard.image = png
        let app = harness.app()
        app.clipboard.refresh()
        app.clipboard.startImageCapture()
        let dialog = app.clipboard.imageCapture
        #expect(harness.clipboard.imageReads == 1)
        #expect(dialog.canSave)
        #expect(dialog.size == SessionImage.Size(width: 40, height: 20))
        #expect(dialog.sizeText == "40 × 20 pixels")
        #expect(dialog.preview?.width == 40)
        #expect(dialog.error == nil)
        dialog.title = "  Mökki "
        dialog.note = "  Mökkiporukan ketju. Ture olen minä.\n"
        #expect(await dialog.save())
        await app.queue.waitUntilIdle()

        let call = try #require(harness.processor.calls.first)
        let store = SessionStore(paths: harness.paths)
        let meta = try store.load(profile: call.profile, id: call.session)
        let directory = store.directory(for: meta)
        #expect(meta.kind == .slackThread)
        #expect(meta.title == "Mökki")
        #expect(try Data(contentsOf: directory.appending(path: SessionImage.fileName)) == png)
        #expect(SessionImage.note(in: directory) == "Mökkiporukan ketju. Ture olen minä.")
        #expect(app.clipboard.message == "Saved the image (40 × 20); reading it in the background")
        #expect(!app.clipboard.failed)
        // The dialog is empty again.
        #expect(dialog.image == nil && dialog.preview == nil && dialog.title.isEmpty && dialog.note.isEmpty)
        #expect(!dialog.canSave)
        #expect(app.sessions.first?.id == meta.id)
        #expect(app.sessions.first?.hasImage == true)
    }

    @Test func savesTheImageWithoutANote() async throws {
        let harness = Harness(paths: try makeHome())
        harness.clipboard.image = try testPNG()
        let app = harness.app()
        app.clipboard.refresh()
        app.clipboard.startImageCapture()
        app.clipboard.imageCapture.note = " \n "
        #expect(await app.clipboard.imageCapture.save())
        await app.queue.waitUntilIdle()

        let call = try #require(harness.processor.calls.first)
        let directory = SessionStore(paths: harness.paths).directory(profile: call.profile, id: call.session)
        #expect(SessionImage.exists(in: directory))
        #expect(SessionImage.note(in: directory) == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: SessionImage.noteFileName).path))
        let meta = try SessionStore(paths: harness.paths).load(profile: call.profile, id: call.session)
        #expect(meta.title.isEmpty)
    }

    @Test func noImageIsReportedInTheDialog() async throws {
        let harness = Harness(paths: try makeHome())
        let app = harness.app()
        app.clipboard.refresh()
        app.clipboard.startImageCapture()
        let dialog = app.clipboard.imageCapture
        #expect(!dialog.canSave)
        #expect(dialog.error == "The clipboard holds no image. Copy a screenshot or an image, then try again.")
        #expect(!(await dialog.save()))
        #expect(harness.processor.calls.isEmpty)

        // Data that is not an image, from a copied file.
        harness.clipboard.fileCopied = true
        harness.clipboard.image = Data("ei kuva".utf8)
        app.clipboard.refresh()
        app.clipboard.startImageCapture()
        #expect(!dialog.canSave)
        #expect(dialog.error == "The copied file is not an image. Copy a screenshot or an image file, then try again.")
        #expect(try SessionStore(paths: harness.paths).list(profile: app.config.activeProfileID).isEmpty)
    }

    @Test func aFailedSaveKeepsTheDialogAndSaysWhy() async throws {
        let harness = Harness(paths: try makeHome())
        harness.clipboard.image = try testPNG()
        let app = harness.app()
        app.clipboard.refresh()
        app.clipboard.startImageCapture()
        let dialog = app.clipboard.imageCapture
        dialog.note = "Muistiinpano"
        // A file where the sessions folder should be: the session cannot be created.
        let sessions = harness.paths.sessionsDirectory(app.config.activeProfileID)
        try FileManager.default.createDirectory(at: sessions.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: sessions)

        #expect(!(await dialog.save()))
        #expect(dialog.error?.hasPrefix("Could not save: ") == true)
        #expect(dialog.canSave)
        #expect(dialog.note == "Muistiinpano")
        #expect(app.clipboard.message == nil)
        #expect(harness.processor.calls.isEmpty)
    }

    @Test func textAndImageCanBothBeSaved() async throws {
        let harness = Harness(paths: try makeHome())
        let text = "[2026-11-17 08:15] Liisa: Keittiössä on vettä."
        harness.clipboard.text = text
        harness.clipboard.image = try testPNG()
        let app = harness.app()
        app.clipboard.refresh()
        #expect(app.clipboard.hasText && app.clipboard.hasImage)
        // The text keeps its own summary; the image gets a line of its own.
        #expect(app.clipboard.summary == "\(text.count) characters, 6 words")
        #expect(app.clipboard.imageLine == "Also an image")
        #expect(harness.clipboard.imageReads == 0)

        #expect(app.clipboard.save())
        app.clipboard.startImageCapture()
        #expect(await app.clipboard.imageCapture.save())
        await app.queue.waitUntilIdle()
        let store = SessionStore(paths: harness.paths)
        let saved = try harness.processor.calls.map { try store.load(profile: $0.profile, id: $0.session) }
        #expect(saved.count == 2)
        #expect(saved.allSatisfy { $0.kind == .slackThread })
        let directories = saved.map(store.directory(for:))
        #expect(directories.map(SessionImage.exists(in:)) == [false, true])
    }

    @Test func discardForgetsTheDialog() throws {
        let harness = Harness(paths: try makeHome())
        harness.clipboard.image = try testPNG()
        let app = harness.app()
        app.clipboard.startImageCapture()
        let dialog = app.clipboard.imageCapture
        dialog.title = "x"
        dialog.note = "y"
        dialog.discard()
        #expect(dialog.image == nil && dialog.title.isEmpty && dialog.note.isEmpty && dialog.error == nil)
    }

    @Test func readingHintNamesTheModelOrSaysNothingIsSent() throws {
        let paths = try makeHome()
        var config = try ConfigStore(paths: paths).load()
        config.llm["model"] = "kuvamalli-1"
        try ConfigStore(paths: paths).save(config)
        let harness = Harness(paths: paths)
        let app = harness.app()
        #expect(app.clipboard.imageCapture.readingHint.contains("the chat model kuvamalli-1 reads the image"))
        config.image.modelReading = false
        try app.save(config)
        #expect(app.clipboard.imageCapture.readingHint.contains("not sent anywhere"))
    }
}

@MainActor
@Suite struct ImageSessionUITests {
    private func meta(_ paths: ObserverPaths) throws -> SessionMeta {
        try SessionImport.captureImage(
            store: SessionStore(paths: paths), profile: try ProfileID("work"), kind: .slackThread, title: "Kuva",
            data: try testPNG(), note: "Mökkiporukka")
    }

    @Test func rowStatusTalksAboutReadingTheImage() throws {
        let paths = try makeHome()
        let meta = try meta(paths)
        let directory = SessionStore(paths: paths).directory(for: meta)
        let exists = { (name: String) in FileManager.default.fileExists(atPath: directory.appending(path: name).path) }
        let progress = ProcessingQueue.Progress(
            job: ProcessingJob(profile: meta.profileID, session: meta.id), stage: .transcribed, fraction: 0.3,
            message: "reading")
        let running = SessionRow.make(
            meta: meta, directory: directory, recordingID: nil, position: .running(progress), failure: nil,
            notesTitle: nil, fileExists: exists)
        #expect(running.hasImage)
        #expect(running.statusText == "Reading the image 30 %")
        #expect(!running.hasTranscript)

        let failed = SessionRow.make(
            meta: meta, directory: directory, recordingID: nil, position: nil,
            failure: .init(stage: .transcribed, message: "the chat model m could not read the image: HTTP 400"),
            notesTitle: nil, fileExists: exists)
        #expect(failed.statusText == "Reading the image failed")
        #expect(failed.canRetry)

        // A text session keeps its wording.
        var text = running
        text.hasImage = false
        #expect(text.statusText == "Transcribing 30 %")
        #expect(StageText.failed(.transcribed) == "Transcription failed")
    }

    @Test func detailShowsTheImageTheNoteAndTheRecord() throws {
        let paths = try makeHome()
        var meta = try meta(paths)
        let store = SessionStore(paths: paths)
        let directory = store.directory(for: meta)
        let harness = Harness(paths: paths)
        let app = harness.app()

        let detail = SessionDetailModel(app: app, profile: meta.profileID, session: meta.id, tab: .transcript)
        detail.load()
        #expect(detail.imageURL == directory.appending(path: SessionImage.fileName))
        #expect(detail.imagePreview != nil)
        #expect(detail.imageSize == SessionImage.Size(width: 40, height: 20))
        #expect(detail.imageNote == "Mökkiporukka")
        #expect(detail.recognizedText == nil)
        #expect(detail.sourceText == nil)
        #expect(detail.imageReading == nil)

        try Data("Matti 10:42\nMoi\n".utf8).write(to: directory.appending(path: SessionImage.recognizedTextFileName))
        try Data("[10:42] Matti: Moi\n".utf8).write(to: directory.appending(path: Pipeline.sourceFileName))
        meta.mark(.transcribed, .done, error: "2 word(s) recognised by Fake OCR; read by m (1.0 s)")
        try store.update(meta)
        detail.load()
        #expect(detail.recognizedText == "Matti 10:42\nMoi")
        #expect(detail.sourceText == "[10:42] Matti: Moi\n")
        #expect(detail.imageReading == "2 word(s) recognised by Fake OCR; read by m (1.0 s)")

        detail.openImage()
        #expect(harness.system.opened == [directory.appending(path: SessionImage.fileName).path])
    }

    @Test func aTextSessionHasNoImage() throws {
        let paths = try makeHome()
        let meta = try SessionImport.captureText(
            store: SessionStore(paths: paths), profile: try ProfileID("work"), kind: .slackThread, title: "",
            text: "[2026-11-17 08:15] Liisa: Moi")
        let harness = Harness(paths: paths)
        let detail = SessionDetailModel(app: harness.app(), profile: meta.profileID, session: meta.id)
        detail.load()
        #expect(detail.imageURL == nil && detail.imagePreview == nil && detail.imageNote == nil)
        detail.openImage()
        #expect(harness.system.opened.isEmpty)
    }
}

@MainActor
@Suite struct LiveClipboardImageTests {
    @Test func imagesAndFilesAreSeenFromTheTypesAndReadOnRequest() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let clipboard = LiveClipboard(pasteboard: pasteboard)
        #expect(clipboard.peekImage() == .none)
        #expect(clipboard.readImage() == nil)

        let png = try testPNG()
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        #expect(clipboard.peekImage() == .image)
        #expect(clipboard.readImage() == png)

        // A copied image file is read from the file, not from its icon.
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "observer-ui-clip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "kuva.png")
        try png.write(to: file)
        pasteboard.clearContents()
        pasteboard.setString(file.absoluteString, forType: .fileURL)
        pasteboard.setData(try testPNG(width: 8, height: 8), forType: .tiff)
        #expect(clipboard.peekImage() == .file)
        #expect(clipboard.readImage() == png)

        // A copied file that is not an image gives nothing, even with an icon on the pasteboard.
        let text = root.appending(path: "muistio.txt")
        try Data("moi".utf8).write(to: text)
        pasteboard.clearContents()
        pasteboard.setString(text.absoluteString, forType: .fileURL)
        pasteboard.setData(try testPNG(width: 8, height: 8), forType: .png)
        #expect(clipboard.peekImage() == .file)
        #expect(clipboard.readImage() == nil)
    }
}

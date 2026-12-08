import AppKit
import ObserverCore
import SwiftUI

/// `Observer --render-snapshots DIR [--renderer hosting|image]`: renders the
/// panel, Settings and a session window in representative states, in light and
/// dark appearance, to PNG files, using fake services and Finnish sample data.
///
/// The default renderer draws an off-screen `NSHostingView` into a bitmap
/// (`cacheDisplay`), which includes AppKit-backed controls (text fields, menus,
/// toggles, segmented pickers). `--renderer image` uses SwiftUI's
/// `ImageRenderer`, which draws those controls as placeholders on macOS.
/// Neither captures the screen, and nothing is shown on screen.
@MainActor
public enum SnapshotRenderer {
    public enum Engine: String, Sendable { case hosting, image }

    struct Shot {
        var name: String
        var view: AnyView
        var size: CGSize?
        /// The width when `size` is nil (the height then fits the content); the panel's by default.
        var width: CGFloat = 360
        /// Run before each rendering, for state a view resets when it goes away.
        var prepare: (@MainActor () -> Void)?
    }

    /// Renders every snapshot into `directory`; returns the file names written.
    public static func run(directory: URL, engine: Engine = .hosting) async throws -> [String] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = directory.appending(path: "sample-data")
        try? FileManager.default.removeItem(at: data)
        var written: [String] = []
        for shot in try await shots(data: data) {
            for dark in [false, true] {
                let name = "\(shot.name)-\(dark ? "dark" : "light").png"
                shot.prepare?()
                guard let png = render(shot, dark: dark, engine: engine) else {
                    throw ObserverError.io("could not render \(name)")
                }
                try png.write(to: directory.appending(path: name))
                written.append(name)
            }
        }
        return written
    }

    // MARK: States

    private static func shots(data: URL) async throws -> [Shot] {
        var shots: [Shot] = []
        let now = SampleData.now

        // Panel, idle: finished sessions only.
        let idle = try model(data.appending(path: "idle"), contents: [.done])
        idle.launch()
        shots.append(panel("panel-idle", idle))

        // Panel, a row asking whether to delete its session.
        let deleting = try model(data.appending(path: "delete"), contents: [.done])
        deleting.launch()
        var deleteShot = panel("panel-delete", deleting)
        // The panel drops the question when it closes, so it is asked again for each rendering.
        deleteShot.prepare = {
            if let first = deleting.sessions.first {
                deleting.rowRequest = .init(session: first.id, action: .deleteSession)
            }
        }
        shots.append(deleteShot)

        // Panel, recording: elapsed time, live levels and the quiet system-audio hint.
        let recordingRoot = data.appending(path: "recording")
        try SampleData.write(root: recordingRoot, contents: [.done])
        let recordingPaths = ObserverPaths(root: recordingRoot)
        let recording = AppModel(
            paths: recordingPaths,
            services: PreviewServices.make(
                paths: recordingPaths, now: now,
                levels: RecordingLevels(micPeak: 0.32, systemPeak: 0, systemAllZeroSeconds: 9)),
            autoTick: false)
        recording.launch()
        recording.recording.title = "Kuusamo-projektin viikkopalaveri"
        await recording.recording.start()
        recording.recording.tick()
        recording.reloadSessions()
        shots.append(panel("panel-recording", recording))

        // Panel, recording with sound on both tracks (the promo animation uses it).
        let liveRoot = data.appending(path: "recording-live")
        try SampleData.write(root: liveRoot, contents: [.done])
        let livePaths = ObserverPaths(root: liveRoot)
        let live = AppModel(
            paths: livePaths,
            services: PreviewServices.make(
                paths: livePaths, now: now,
                levels: RecordingLevels(micPeak: 0.32, systemPeak: 0.22, systemAllZeroSeconds: 0)),
            autoTick: false)
        live.launch()
        live.recording.title = "Kuusamo-projektin viikkopalaveri"
        await live.recording.start()
        live.recording.tick()
        live.reloadSessions()
        shots.append(panel("panel-recording-live", live))

        // Panel, processing: one session transcribing, one queued.
        let processing = try model(data.appending(path: "processing"), contents: [.done, .pending])
        processing.launch()
        try await Task.sleep(for: .milliseconds(200))
        processing.reloadSessions()
        shots.append(panel("panel-processing", processing))

        // Panel, failed: a summary that timed out, with retry.
        let failed = try model(data.appending(path: "failed"), contents: [.done, .failed])
        failed.launch()
        shots.append(panel("panel-failed", failed))

        // Panel, a meeting waiting for answers to its review's questions.
        let input = try model(data.appending(path: "input"), contents: [.done, .review])
        input.launch()
        shots.append(panel("panel-review", input))

        // Panel, microphone denied.
        let deniedRoot = data.appending(path: "denied")
        try SampleData.write(root: deniedRoot, contents: [.done])
        let deniedPaths = ObserverPaths(root: deniedRoot)
        let deniedServices = PreviewServices.make(paths: deniedPaths, now: now)
        (deniedServices.microphone as? PreviewMicrophone)?.status = .denied
        let denied = AppModel(paths: deniedPaths, services: deniedServices, autoTick: false)
        denied.launch()
        await denied.recording.start()
        shots.append(panel("panel-mic-denied", denied))

        // Panel, a screenshot on the clipboard (no text) while an earlier one is being read.
        let imageRoot = data.appending(path: "image")
        try SampleData.write(root: imageRoot, contents: [.done, .imagePending])
        let imagePaths = ObserverPaths(root: imageRoot)
        let imageApp = AppModel(
            paths: imagePaths,
            services: PreviewServices.make(
                paths: imagePaths, now: now, clipboard: PreviewClipboard(text: .empty, image: SampleImage.png())),
            autoTick: false)
        imageApp.launch()
        try await Task.sleep(for: .milliseconds(200))
        imageApp.reloadSessions()
        imageApp.clipboard.refresh()
        shots.append(panel("panel-clipboard-image", imageApp))

        // Panel, text and an image on the clipboard; a read screenshot among the sessions.
        let bothRoot = data.appending(path: "both")
        try SampleData.write(root: bothRoot, contents: [.done, .image])
        let bothPaths = ObserverPaths(root: bothRoot)
        let both = AppModel(
            paths: bothPaths,
            services: PreviewServices.make(
                paths: bothPaths, now: now, clipboard: PreviewClipboard(image: SampleImage.png())),
            autoTick: false)
        both.launch()
        both.clipboard.refresh()
        shots.append(panel("panel-clipboard-both", both))

        // The "Save Image" dialog: filled in, empty (the note's placeholder), and with nothing to save.
        // The dialog forgets its image when it goes away, so it is read again for each rendering.
        let dialog = imageApp.clipboard.imageCapture
        for (name, title, note) in [("image-dialog", "Mökin vesivuoto", SampleImage.note), ("image-dialog-empty", "", "")] {
            shots.append(
                Shot(
                    name: name, view: AnyView(ImageCaptureView(model: dialog)), width: 480,
                    prepare: {
                        imageApp.clipboard.startImageCapture()
                        dialog.title = title
                        dialog.note = note
                    }))
        }
        shots.append(
            Shot(
                name: "image-dialog-no-image", view: AnyView(ImageCaptureView(model: idle.clipboard.imageCapture)),
                width: 480, prepare: { idle.clipboard.startImageCapture() }))

        // Settings sections.
        for section in SettingsModel.Section.allCases {
            let settings = SettingsModel(app: idle)
            settings.section = section
            if section == .health { settings.health.show(SampleData.health, at: now) }
            if section == .endpoints {
                await settings.discoverModels(.chat)
                await settings.discoverModels(.speech)
            }
            if section == .profiles {
                settings.newProfile.name = "Sivuprojekti"
                await settings.checkConnection(SampleData.work)
            }
            shots.append(
                Shot(
                    name: "settings-\(section.rawValue.lowercased())", view: AnyView(SettingsView(model: settings)),
                    size: CGSize(width: 760, height: section == .profiles ? 960 : 600)))
        }

        // Session window tabs, on the sample meeting.
        let meetingRoot = data.appending(path: "session")
        let meeting = try SampleData.write(root: meetingRoot, contents: [.done])
        let meetingApp = AppModel(
            paths: ObserverPaths(root: meetingRoot),
            services: PreviewServices.make(paths: ObserverPaths(root: meetingRoot), now: now), autoTick: false)
        meetingApp.launch()
        for tab in SessionDetailModel.Tab.allCases where tab != .review {
            let detail = SessionDetailModel(app: meetingApp, profile: meeting.profileID, session: meeting.id, tab: tab)
            detail.load()
            if tab == .speakers { detail.nameDrafts[1] = "Mikko Korhonen" }
            shots.append(
                Shot(
                    name: "session-\(tab.rawValue.lowercased())",
                    view: AnyView(SessionWindow(model: detail, app: meetingApp)),
                    size: CGSize(width: 720, height: 680)))
        }

        // A thread saved from a screenshot: read, and still being read.
        for (name, app) in [("session-image", both), ("session-image-reading", imageApp)] {
            guard let row = app.sessions.first(where: { $0.hasImage }) else {
                throw ObserverError.notFound("the sample image thread")
            }
            let detail = SessionDetailModel(app: app, profile: row.profile, session: row.id, tab: .transcript)
            detail.load()
            shots.append(
                Shot(
                    name: name, view: AnyView(SessionWindow(model: detail, app: app)),
                    size: CGSize(width: 760, height: 600)))
        }

        // The chat of a meeting that was sent to gbrain without a review.
        let unreviewed = SessionDetailModel(app: meetingApp, profile: meeting.profileID, session: meeting.id, tab: .review)
        unreviewed.load()
        await unreviewed.chat.load()
        shots.append(
            Shot(
                name: "session-review-unreviewed", view: AnyView(SessionWindow(model: unreviewed, app: meetingApp)),
                size: CGSize(width: 720, height: 480)))

        // The review chat of a waiting meeting: an answer typed, a reply
        // streaming, and a reply that failed because the model was unreachable.
        for (name, mode) in [("review", PreviewReviewChat.Mode.streams), ("review-streaming", .streams), ("review-failed", .fails)] {
            let root = data.appending(path: "session-\(name)")
            try SampleData.write(root: root, contents: [.review])
            let paths = ObserverPaths(root: root)
            let app = AppModel(paths: paths, services: PreviewServices.make(paths: paths, now: now, chat: mode), autoTick: false)
            app.launch()
            guard let reviewed = app.sessions.first(where: { $0.hasReview }) else {
                throw ObserverError.notFound("the sample reviewed meeting")
            }
            let detail = SessionDetailModel(app: app, profile: reviewed.profile, session: reviewed.id, tab: reviewed.defaultTab)
            detail.load()
            await detail.chat.load()
            if name == "review" {
                detail.chat.draft = "pilfoorge on Billforge, posgre on PostgreSQL"
            } else {
                detail.chat.draft = "pilfoorge on Billforge"
                let sending = Task { await detail.chat.send() }
                try await Task.sleep(for: .milliseconds(200))
                if mode == .fails { await sending.value }
            }
            shots.append(
                Shot(
                    name: "session-\(name)", view: AnyView(SessionWindow(model: detail, app: app)),
                    // The first is tall enough to show the whole thread, corrections and questions included.
                    size: CGSize(width: 720, height: name == "review" ? 1180 : 760)))
        }
        return shots
    }

    private static func model(_ root: URL, contents: SampleData.Contents) throws -> AppModel {
        try SampleData.write(root: root, contents: contents)
        let paths = ObserverPaths(root: root)
        return AppModel(paths: paths, services: PreviewServices.make(paths: paths, now: SampleData.now), autoTick: false)
    }

    private static func panel(_ name: String, _ app: AppModel) -> Shot {
        Shot(
            name: name,
            view: AnyView(
                MenuPanel(app: app, onQuit: {})
                    .background(Color(nsColor: .windowBackgroundColor))),
            size: nil)
    }

    // MARK: Rendering

    /// Pixels per point of every snapshot: 2x, as on a Retina display.
    static let scale: CGFloat = 2

    /// An off-screen window that reports the snapshot scale as its backing scale, so
    /// views and layers draw at 2x even on a Mac with no Retina display (or none at all).
    private final class SnapshotWindow: NSWindow {
        override var backingScaleFactor: CGFloat { SnapshotRenderer.scale }
    }

    private static func render(_ shot: Shot, dark: Bool, engine: Engine) -> Data? {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let view = shot.view.background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, dark ? .dark : .light)
        switch engine {
        case .image:
            let renderer = ImageRenderer(content: view.frame(width: shot.size?.width ?? shot.width, height: shot.size?.height))
            renderer.scale = scale
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                let bitmap = NSBitmapImageRep(data: tiff)
            else { return nil }
            return bitmap.representation(using: .png, properties: [:])
        case .hosting:
            let hosting = NSHostingView(rootView: view)
            hosting.appearance = appearance
            var size = shot.size ?? CGSize(width: shot.width, height: 100)
            if shot.size == nil {
                hosting.frame = NSRect(origin: .zero, size: size)
                size.height = hosting.fittingSize.height
            }
            let window = SnapshotWindow(
                contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = appearance
            window.backgroundColor = .windowBackgroundColor
            window.contentView = hosting
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            // Let SwiftUI finish its first update pass before drawing.
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            hosting.layoutSubtreeIfNeeded()
            // A bitmap of exactly `scale` pixels per point, whatever screens the Mac has.
            guard
                let bitmap = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int((size.width * scale).rounded()),
                    pixelsHigh: Int((size.height * scale).rounded()), bitsPerSample: 8, samplesPerPixel: 4,
                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            else { return nil }
            bitmap.size = hosting.bounds.size
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            window.contentView = nil
            return bitmap.representation(using: .png, properties: [:])
        }
    }
}

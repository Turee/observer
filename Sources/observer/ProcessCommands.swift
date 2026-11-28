import AppKit
import ArgumentParser
import Foundation
import ObserverAgent
import ObserverCore
import ObserverLive

extension PipelineStage: ExpressibleByArgument {}

struct ProcessCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "process",
        abstract: "Transcribe, summarise and write a session to its profile's memory engine.",
        discussion: """
            Runs the stages that are not done yet, in order: transcribed (meetings, and saved images: see \
            capture-text), reviewed (meetings), \
            summarized, ingested. Meetings are diarized first unless diarization.enabled is false; a diarization \
            problem only gives a warning, and diarization.json is reused on later runs (delete it to diarize again). \
            A review with open questions leaves reviewed=blocked until they are answered, `observer review \
            <session> --send`, or review.autoIngestHours pass, and exits 0; --from reviewed undoes the review's \
            corrections and reviews again. \
            A finished session is left alone; --from re-runs a stage and everything after it \
            (--from ingested sends the page again, for example to a newly connected engine). \
            A profile not connected to its memory engine leaves ingested=blocked, keeps the transcript and summary, \
            and exits 0. Progress goes to stderr.
            """)
    @Argument(help: "Session id, \"latest\" or a unique part of the id.") var session: String
    @Option(help: "Profile id (default: the active profile).") var profile: String?
    @Option(help: "Re-run from this stage: transcribed, reviewed, summarized or ingested.") var from: PipelineStage?

    func run() async throws {
        let (_, config) = try loadConfig()
        let profile = try resolveProfile(profile, in: config)
        let paths = paths()
        let meta = try resolveSession(session, profile: profile.id, store: SessionStore(paths: paths))
        let pipeline = Pipeline(
            paths: paths, config: config,
            services: .liveWithDiarization(config: config, paths: paths).withReviewer(config: config))
        let started = Date()
        do {
            let result = try await pipeline.process(profile: profile.id, session: meta.id, from: from) { event in
                var line = "[\(event.stage.rawValue)] "
                if event.kind == .progress, let fraction = event.fraction {
                    line += String(format: "%3.0f%% ", fraction * 100)
                } else if event.kind != .progress {
                    line += "\(event.kind.rawValue): "
                }
                printError(line + event.message)
            }
            let stages = PipelineStage.allCases.map { "\($0.rawValue)=\(result.status[$0].state.rawValue)" }
            print("\(result.id) \(stages.joined(separator: " ")) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            if let slug = result.pageSlug { print("page \(slug)") }
            if result.status.reviewed.state == .blocked, let note = result.status.reviewed.error {
                print("waiting: \(note)")
            }
            if result.status.ingested.state == .blocked, let note = result.status.ingested.error { print("not sent: \(note)") }
        } catch {
            throw CLIError("\(error)")
        }
    }
}

struct ImportAudio: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import-audio",
        abstract: "Create a meeting session from existing audio files.",
        discussion: "Files are converted to 16 kHz mono WAV. Both tracks start at offset 0. Run `observer process` next.")
    @Option(help: "Audio of your own microphone (any format AVFoundation reads).") var mic: String?
    @Option(help: "Audio of the other participants (system audio).") var system: String?
    @Option(help: "Session title.") var title: String = ""
    @Option(help: "Meeting start as ISO 8601 (default: now); relative dates in the notes resolve against it.")
    var startedAt: String?
    @Option(help: "Profile id (default: the active profile).") var profile: String?

    func run() throws {
        let (_, config) = try loadConfig()
        let profile = try resolveProfile(profile, in: config)
        var start = Date()
        if let startedAt {
            guard let parsed = try? Date(startedAt, strategy: .iso8601) else {
                throw CLIError("--started-at must be ISO 8601, for example 2026-11-20T09:00:00+02:00")
            }
            start = parsed
        }
        func url(_ path: String?) -> URL? { path.map { URL(fileURLWithPath: expandTilde($0)) } }
        do {
            let meta = try SessionImport.importAudio(
                store: SessionStore(paths: paths()), profile: profile.id, title: title, mic: url(mic),
                system: url(system), startedAt: start)
            let tracks = meta.tracks.map { "\($0.role.rawValue) \(String(format: "%.1f", $0.durationSeconds)) s" }
            print("\(meta.id) (\(tracks.joined(separator: ", ")))")
        } catch {
            throw CLIError("\(error)")
        }
    }
}

struct CaptureText: ParsableCommand {
    enum Kind: String, ExpressibleByArgument, CaseIterable {
        case slackThread, note
    }

    static let configuration = CommandConfiguration(
        commandName: "capture-text",
        abstract: "Create a session from a saved chat thread or note.",
        discussion: """
            The text is stored as source.txt; `observer process` summarises it with the thread prompt and ingests it. \
            Thread lines in the form "[yyyy-mm-dd hh:mm] Name: text" give the best result. \
            --clipboard reads the general pasteboard, which macOS may ask you to allow. \
            An image (--image, or --clipboard-image for an image or image file on the pasteboard), for example a \
            screenshot of a thread, is stored as source.png with the --note; `observer process` recognises its text \
            on this Mac, lets the chat model (llm.*) put the text in order and describe what is not text, and saves \
            the result as source.txt (image.modelReading false: the recognised text as it is).
            """)
    @Option(help: "slackThread or note.") var kind: Kind
    @Option(help: "Title (default: the summary's title).") var title: String = ""
    @Option(help: "Read the text from this file.") var file: String?
    @Flag(help: "Read the text from standard input.") var stdin = false
    @Flag(help: "Read the text from the clipboard.") var clipboard = false
    @Option(help: "Read this image file (PNG, JPEG, HEIC, TIFF, ...) instead of text.") var image: String?
    @Flag(help: "Read an image, or an image file, from the clipboard instead of text.") var clipboardImage = false
    @Option(help: "A note about the image for the chat model, for example who is in the thread.") var note: String?
    @Option(help: "Profile id (default: the active profile).") var profile: String?

    func validate() throws {
        let sources = [file != nil, stdin, clipboard, image != nil, clipboardImage].filter { $0 }.count
        guard sources == 1 else {
            throw ValidationError(
                image == nil && !clipboardImage
                    ? "give exactly one of --file, --stdin and --clipboard"
                    : "give exactly one of --file, --stdin, --clipboard, --image and --clipboard-image")
        }
        if note != nil, image == nil, !clipboardImage {
            throw ValidationError("--note goes with --image or --clipboard-image")
        }
    }

    func run() throws {
        let (_, config) = try loadConfig()
        let profile = try resolveProfile(profile, in: config)
        let store = SessionStore(paths: paths())
        let kind: SessionKind = kind == .slackThread ? .slackThread : .note
        if image != nil || clipboardImage {
            let data = try imageData()
            do {
                let meta = try SessionImport.captureImage(
                    store: store, profile: profile.id, kind: kind, title: title, data: data, note: note)
                print(meta.id)
            } catch {
                throw CLIError("\(error)")
            }
            return
        }
        let text: String
        if let file {
            guard let data = FileManager.default.contents(atPath: expandTilde(file)) else {
                throw CLIError("cannot read \(file)")
            }
            text = String(decoding: data, as: UTF8.self)
        } else if stdin {
            text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        } else {
            // Only on the user's explicit --clipboard: reading the pasteboard may show a privacy prompt.
            guard let value = NSPasteboard.general.string(forType: .string) else {
                throw CLIError("the clipboard holds no text")
            }
            text = value
        }
        do {
            let meta = try SessionImport.captureText(
                store: store, profile: profile.id, kind: kind, title: title, text: text)
            print(meta.id)
        } catch {
            throw CLIError("\(error)")
        }
    }

    /// The image bytes from --image or, on the user's explicit --clipboard-image,
    /// from the pasteboard: a copied file when it is an image (never Finder's
    /// icon of it), otherwise image data (``SessionImage/pasteboardImage(types:string:data:)``).
    private func imageData() throws -> Data {
        if let image {
            guard let data = FileManager.default.contents(atPath: expandTilde(image)) else {
                throw CLIError("cannot read \(image)")
            }
            return data
        }
        // Reading the pasteboard may show a privacy prompt; the type list alone does not.
        let pasteboard = NSPasteboard.general
        let types = (pasteboard.types ?? []).map(\.rawValue)
        if let data = SessionImage.pasteboardImage(
            types: types,
            string: { pasteboard.string(forType: NSPasteboard.PasteboardType($0)) },
            data: { pasteboard.data(forType: NSPasteboard.PasteboardType($0)) })
        {
            return data
        }
        throw CLIError(types.contains(SessionImage.fileURLType) ? "the copied file is not an image" : "the clipboard holds no image")
    }
}

import CoreGraphics
import Foundation
import ObserverCore
import Observation

/// Identifies a session window (and which tab it opens on).
public struct SessionRef: Codable, Hashable, Sendable {
    public var profile: String
    public var session: String
    public var tab: SessionDetailModel.Tab

    public init(profile: ProfileID, session: SessionID, tab: SessionDetailModel.Tab = .summary) {
        self.profile = profile.rawValue
        self.session = session.rawValue
        self.tab = tab
    }
}

/// One transcript line for display.
public struct TranscriptLine: Identifiable, Equatable, Sendable {
    public var id: Int
    public var speaker: String
    public var time: String
    public var text: String
    /// Spoken on the microphone track (the user).
    public var isUser: Bool
}

/// A session window: the notes, the transcript, the meeting's speakers, with
/// naming, and the review chat (``ReviewChatModel``). Naming a speaker enrols
/// the voice print in the session's profile, relabels the transcript and notes,
/// and queues the session so its gbrain page is updated.
@MainActor
@Observable
public final class SessionDetailModel {
    public enum Tab: String, CaseIterable, Codable, Sendable, Identifiable {
        case summary = "Summary"
        case transcript = "Transcript"
        case speakers = "Speakers"
        case review = "Review"
        public var id: String { rawValue }
    }

    public var tab: Tab
    public private(set) var meta: SessionMeta?
    public private(set) var notes: Notes?
    public private(set) var lines: [TranscriptLine] = []
    /// The saved text of a thread or note session (for one saved from an image,
    /// the record the chat model made of it).
    public private(set) var sourceText: String?
    /// The image a text session was saved from (`source.png`), or nil.
    public private(set) var imageURL: URL?
    /// A preview of ``imageURL``.
    public private(set) var imagePreview: CGImage?
    /// The image's pixel size.
    public private(set) var imageSize: SessionImage.Size?
    /// The user's note about the image (`source-note.txt`).
    public private(set) var imageNote: String?
    /// The text recognised in the image (`source-ocr.txt`), once it was read.
    public private(set) var recognizedText: String?
    public private(set) var speakers: [SessionSpeaker] = []
    /// Why there is no speaker list (not a meeting, not diarized yet, …).
    public private(set) var speakersUnavailable: String?
    public private(set) var diarizationWarning: String?
    /// Names being typed, by speaker index.
    public var nameDrafts: [Int: String] = [:]
    public private(set) var namingIndex: Int?
    /// The speaker sample that is playing: speaker index and position in ``SessionSpeaker/clips``.
    public struct PlayingClip: Equatable, Sendable {
        public var speaker: Int
        public var clip: Int
        public init(speaker: Int, clip: Int) {
            self.speaker = speaker
            self.clip = clip
        }
    }
    public private(set) var playing: PlayingClip?
    public private(set) var message: String?
    public private(set) var error: String?

    public let profile: ProfileID
    public let session: SessionID
    /// The review chat (meetings only; it explains itself otherwise).
    public let chat: ReviewChatModel
    @ObservationIgnored private let app: AppModel

    public init(app: AppModel, profile: ProfileID, session: SessionID, tab: Tab = .summary) {
        self.app = app
        self.profile = profile
        self.session = session
        self.tab = tab
        chat = ReviewChatModel(app: app, profile: profile, session: session)
    }

    /// Builds the model for a window reference; nil when the ids are invalid.
    public convenience init?(app: AppModel, ref: SessionRef) {
        guard let profile = ProfileID(rawValue: ref.profile), let session = SessionID(rawValue: ref.session) else {
            return nil
        }
        self.init(app: app, profile: profile, session: session, tab: ref.tab)
    }

    /// The tab picker's label: the review tab counts its open questions.
    public func label(_ tab: Tab) -> String {
        guard tab == .review else { return tab.rawValue }
        let open = chat.review?.openQuestions.count ?? meta?.review?.openQuestions ?? 0
        return open > 0 ? "Review (\(open))" : tab.rawValue
    }

    public var title: String {
        guard let meta else { return "Session" }
        return SessionRow.title(meta: meta, notesTitle: notes?.title)
    }

    /// The session's row in the panel, for its live status.
    public var row: SessionRow? { app.sessions.first { $0.id == session } }

    public var directory: URL { SessionStore(paths: app.paths).directory(profile: profile, id: session) }

    public var userDisplayName: String { app.config.userDisplayName }

    /// Speakers with less speech than this get no voice print when named.
    public var minimumEnrolSeconds: Double { app.config.diarization.minimumEnrolSeconds }

    /// Re-reads the session's files.
    public func load() {
        let store = SessionStore(paths: app.paths)
        do {
            meta = try store.load(profile: profile, id: session)
        } catch {
            self.error = ProcessingQueue.describe(error)
            return
        }
        let directory = store.directory(profile: profile, id: session)
        notes = (try? NotesFile.load(from: directory))?.notes
        if let transcript = try? Transcript.load(from: directory) {
            lines = transcript.segments.enumerated().map { index, segment in
                TranscriptLine(
                    id: index, speaker: segment.speaker, time: Transcript.clock(segment.start), text: segment.text,
                    isUser: segment.track == .mic)
            }
        } else {
            lines = []
        }
        sourceText = FileManager.default.contents(atPath: directory.appending(path: Pipeline.sourceFileName).path)
            .map { String(decoding: $0, as: UTF8.self) }
        diarizationWarning = (try? DiarizationRecord.load(from: directory))?.warning
        loadImage(directory)
        loadSpeakers()
    }

    /// How the image was read: the `transcribed` stage's note once it is done
    /// ("7 word(s) recognised by Apple Vision; read by …").
    public var imageReading: String? {
        guard imageURL != nil, let status = meta?.status.transcribed, status.state == .done else { return nil }
        return status.error
    }

    /// Opens the image in the default viewer.
    public func openImage() {
        if let imageURL { app.services.system.open(imageURL) }
    }

    private func loadImage(_ directory: URL) {
        guard meta?.kind.isText == true, SessionImage.exists(in: directory) else {
            imageURL = nil
            imagePreview = nil
            imageSize = nil
            imageNote = nil
            recognizedText = nil
            return
        }
        let url = directory.appending(path: SessionImage.fileName)
        // The image never changes after it was saved; the preview is made once.
        if imageURL != url || imagePreview == nil {
            imagePreview = SessionImage.thumbnail(of: url, maxPixelSize: Self.imagePreviewPixels)
            imageSize = SessionImage.size(of: url)
        }
        imageURL = url
        imageNote = SessionImage.note(in: directory)
        recognizedText = SessionImage.recognizedText(in: directory)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The longer side of the window's image preview in pixels.
    static let imagePreviewPixels = 800

    private func loadSpeakers() {
        guard meta?.kind == .meeting else {
            speakers = []
            speakersUnavailable = "Only meetings have speakers."
            return
        }
        do {
            speakers = try app.services.speakerNaming.speakers(profile: profile, session: session, config: app.config)
            speakersUnavailable = speakers.isEmpty ? "No other speakers were found in the system audio." : nil
        } catch {
            speakers = []
            speakersUnavailable =
                app.config.diarization.enabled
                ? "Speakers appear here after the meeting has been transcribed with speaker diarization."
                : "Speaker diarization is off in Settings."
        }
    }

    /// Plays sample `clip` of speaker `speaker`, or stops it when it is the one playing.
    ///
    /// Nothing is played while a recording runs: the system track records
    /// everything the Mac plays, so the sample would end up in the meeting.
    public func toggleClip(speaker index: Int, clip position: Int) {
        let target = PlayingClip(speaker: index, clip: position)
        if playing == target {
            stopClip()
            return
        }
        guard let speaker = speakers.first(where: { $0.index == index }), speaker.clips.indices.contains(position) else {
            return
        }
        guard !app.recording.isBusy else {
            error = "Stop the recording before playing a sample: it would be recorded as meeting audio."
            return
        }
        let clip = speaker.clips[position]
        let file = meta?.track(clip.track)?.file ?? clip.track.fileName
        do {
            try app.services.clipPlayer.play(url: directory.appending(path: file), start: clip.start, end: clip.end) {
                [weak self] in
                if self?.playing == target { self?.playing = nil }
            }
            playing = target
            error = nil
        } catch {
            playing = nil
            self.error = "The sample could not be played: \(ProcessingQueue.describe(error))"
        }
    }

    /// Stops the sample that is playing, if any.
    public func stopClip() {
        app.services.clipPlayer.stop()
        playing = nil
    }

    /// Names speaker `index` with the drafted name, then queues the gbrain update.
    public func nameSpeaker(_ index: Int) async {
        guard namingIndex == nil, let raw = nameDrafts[index] else { return }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        stopClip()
        namingIndex = index
        error = nil
        message = nil
        do {
            let result = try await app.services.speakerNaming.name(
                profile: profile, session: session, index: index, as: name, config: app.config)
            nameDrafts[index] = nil
            message = Self.describe(result)
            if result.ingestionPending {
                app.queue.enqueue(ProcessingJob(profile: profile, session: session))
            }
        } catch {
            self.error = ProcessingQueue.describe(error)
        }
        namingIndex = nil
        load()
        app.reloadSessions()
    }

    static func describe(_ result: SpeakerNamingResult) -> String {
        var text = "\(result.previousLabel) is now \(result.speaker.label)"
        switch result.voicePrint {
        case .enrolled: text += "; voice print saved"
        case .reinforced: text += "; voice print updated"
        case .unchanged: break
        case .skipped(let reason): text += "; no voice print (\(reason))"
        }
        if result.ingestionPending { text += ". Updating the page in the memory engine…" }
        return text
    }
}

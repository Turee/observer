import Foundation
import ObserverAgent
import ObserverCore

/// Live audio levels and the system-track silence measure of a running recording.
public struct RecordingLevels: Sendable, Equatable {
    /// Peak amplitude of the microphone track, linear 0...1.
    public var micPeak: Double
    /// Peak amplitude of the system-audio track, linear 0...1.
    public var systemPeak: Double
    /// Seconds of system audio captured so far in which every sample was exactly
    /// zero; nil once any non-zero sample arrived.
    public var systemAllZeroSeconds: Double?

    public init(micPeak: Double = 0, systemPeak: Double = 0, systemAllZeroSeconds: Double? = nil) {
        self.micPeak = micPeak
        self.systemPeak = systemPeak
        self.systemAllZeroSeconds = systemAllZeroSeconds
    }
}

/// A recording in progress. Implementations are used from the main actor only.
@MainActor
public protocol RecordingHandle: AnyObject {
    var sessionID: SessionID { get }
    var profileID: ProfileID { get }
    var startedAt: Date { get }
    /// Current levels; cheap enough to poll several times a second.
    func levels() -> RecordingLevels
    /// Stops both tracks and writes `meta.json`. Safe to call once; returns the final meta
    /// and whether the system track was all zero for long enough to suspect missing permission.
    func stop() throws -> (meta: SessionMeta, systemAudioSuspect: Bool)
}

/// Starts recordings (``LiveRecorder`` uses `SessionRecording` from ObserverCapture).
@MainActor
public protocol RecorderService: AnyObject {
    func start(profile: ProfileID, title: String, captureMicrophone: Bool) throws -> any RecordingHandle
    /// Repairs recordings a crash left unfinished; returns how many were recovered.
    func recoverInterrupted(profile: ProfileID) throws -> Int
}

/// Microphone authorisation. `status` never prompts; `request` may (only after a user action).
@MainActor
public protocol MicrophoneAccess: AnyObject {
    var status: MicrophoneStatus { get }
    func request() async -> Bool
}

/// The microphone authorisation states the UI distinguishes.
public enum MicrophoneStatus: String, Sendable, Equatable {
    case notDetermined, denied, granted
}

/// Runs the pipeline for one session (``LiveSessionProcessor`` wraps ``Pipeline``).
public protocol SessionProcessing: Sendable {
    func process(
        profile: ProfileID, session: SessionID, from: PipelineStage?, config: ObserverConfig,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> SessionMeta
}

/// Names a diarized speaker of a session (``SpeakerNaming`` in production).
public protocol SpeakerNamingService: Sendable {
    func speakers(profile: ProfileID, session: SessionID, config: ObserverConfig) throws -> [SessionSpeaker]
    func name(profile: ProfileID, session: SessionID, index: Int, as name: String, config: ObserverConfig) async throws
        -> SpeakerNamingResult
}

/// The review chat of a meeting (``LiveReviewChat`` wraps ObserverAgent's
/// `ReviewChat` and ObserverCore's `ReviewActions`). See `ReviewChatting` for
/// what a caller must do with the events and the turn.
public protocol ReviewChatService: Sendable {
    /// The thread so far; throws `ObserverError.notFound` when the meeting has not come to its review yet.
    /// A meeting that went past the review without one (also one already in gbrain) has a chat too.
    func thread(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChatThread
    /// Runs one chat turn: the reply as it streams, the changes as they happen, then `.finished`.
    func send(_ text: String, profile: ProfileID, session: SessionID, config: ObserverConfig)
        -> AsyncThrowingStream<ReviewChatEvent, any Error>
    /// "Send it as it is": the meeting stops waiting for answers (the questions stay answerable).
    func release(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChange
    /// Deletes the conversation and returns the thread as it starts again; corrections and answers stay.
    func delete(profile: ProfileID, session: SessionID, config: ObserverConfig) async throws -> ReviewChatThread
}

/// Plays a stretch of an audio file (a speaker's sample) on the default output.
@MainActor
public protocol ClipPlayerService: AnyObject {
    /// Plays `url` from `start` to `end` seconds, after stopping whatever was
    /// playing. `onFinish` is called once, when the clip ends or is stopped.
    func play(url: URL, start: Double, end: Double, onFinish: @escaping @MainActor () -> Void) throws
    /// Stops the clip that is playing, if any.
    func stop()
}

/// What the clipboard holds, without necessarily reading its contents.
public enum ClipboardContents: Sendable, Equatable {
    case empty
    /// Text whose size is known (reading it did not need the user's approval).
    case text(characters: Int, words: Int)
    /// Text is present, but reading it could show macOS's pasteboard-access alert,
    /// so it is read only when the user saves it.
    case textNotInspected
}

/// Whether the clipboard holds an image, seen from its list of types only.
public enum ClipboardImage: Sendable, Equatable {
    /// No image and no copied file.
    case none
    /// Image data (a screenshot, an image copied in an app), in a format
    /// ``SessionImage/isImageType(_:)`` accepts.
    case image
    /// A copied file (from Finder, for example). Whether it is an image is
    /// known only once it is read, after the user clicks.
    case file
}

/// Clipboard access. `peek` and `peekImage` must never trigger the pasteboard
/// privacy alert; `readText` and `readImage` may, and are called only after
/// the user clicks.
@MainActor
public protocol ClipboardService: AnyObject {
    /// The text on the clipboard, without reading it unless macOS allows that silently.
    func peek() -> ClipboardContents
    /// The text on the clipboard; may show the pasteboard-access alert.
    func readText() -> String?
    /// Whether the clipboard holds an image or a copied file, from the list of
    /// types alone (no contents are read).
    func peekImage() -> ClipboardImage
    /// The image's bytes in any format ImageIO reads: a copied file's contents
    /// when a file was copied and it is an image, otherwise the first image
    /// type's data; nil when there is no image. May show the pasteboard-access alert.
    func readImage() -> Data?
}

/// Things the app asks the system to do: open files and settings, reveal in Finder.
@MainActor
public protocol SystemActions: AnyObject {
    func open(_ url: URL)
    func revealInFinder(_ url: URL)
    func openMicrophonePrivacySettings()
    func openSystemAudioPrivacySettings()
    func openLocalNetworkPrivacySettings()
}

/// Keeps App Nap and idle sleep away while recording or processing.
@MainActor
public protocol ActivityService: AnyObject {
    /// Begins an activity; the returned token ends it when passed to ``end(_:)``.
    func begin(_ reason: String) -> ActivityToken
    func end(_ token: ActivityToken)
}

/// Opaque handle of an activity started with ``ActivityService/begin(_:)``.
public struct ActivityToken: Hashable, Sendable {
    public let id: UUID
    public init(id: UUID = UUID()) { self.id = id }
}

/// The "launch at login" registration. Reading never registers anything.
@MainActor
public protocol LoginItemService: AnyObject {
    var isEnabled: Bool { get }
    func setEnabled(_ enabled: Bool) throws
}

/// Local notifications. `requestAuthorization` is called only when the user
/// switches "Notify when processing finishes" on.
@MainActor
public protocol NotificationService: AnyObject {
    func requestAuthorization() async -> Bool
    func post(title: String, body: String)
}

/// Everything the view models need from the outside world, bundled so tests
/// and the snapshot renderer can pass fakes.
@MainActor
public struct AppServices {
    public var recorder: any RecorderService
    public var microphone: any MicrophoneAccess
    public var processor: any SessionProcessing
    public var speakerNaming: any SpeakerNamingService
    public var reviewChat: any ReviewChatService
    public var clipPlayer: any ClipPlayerService
    public var clipboard: any ClipboardService
    public var system: any SystemActions
    public var activity: any ActivityService
    public var loginItem: any LoginItemService
    public var notifications: any NotificationService
    public var health: HealthChecker
    /// What happens to a deleted session's folder: the Trash, unless a test says otherwise.
    public var discard: SessionRemoval.Discard
    public var now: @MainActor () -> Date

    public init(
        recorder: any RecorderService, microphone: any MicrophoneAccess, processor: any SessionProcessing,
        speakerNaming: any SpeakerNamingService, reviewChat: any ReviewChatService, clipPlayer: any ClipPlayerService,
        clipboard: any ClipboardService, system: any SystemActions,
        activity: any ActivityService, loginItem: any LoginItemService, notifications: any NotificationService,
        health: HealthChecker, discard: @escaping SessionRemoval.Discard = SessionRemoval.moveToTrash,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.discard = discard
        self.recorder = recorder
        self.microphone = microphone
        self.processor = processor
        self.speakerNaming = speakerNaming
        self.reviewChat = reviewChat
        self.clipPlayer = clipPlayer
        self.clipboard = clipboard
        self.system = system
        self.activity = activity
        self.loginItem = loginItem
        self.notifications = notifications
        self.health = health
        self.now = now
    }
}

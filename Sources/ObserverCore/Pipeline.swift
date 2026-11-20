import Foundation

/// A progress report from ``Pipeline``, for the CLI and the app's UI.
public struct PipelineEvent: Sendable, Equatable {
    public enum Kind: String, Sendable {
        /// `warning`: something degraded but the stage goes on (for example
        /// diarization fell back to transcribing the system track whole).
        /// `blocked`: the stage cannot go on yet: the profile is not connected
        /// to a gbrain server (`ingested`), or the review waits for the user's
        /// answers (`reviewed`). The run ends without an error and the next run
        /// tries the stage again.
        case started, progress, warning, finished, skipped, failed, blocked
    }

    public var sessionID: SessionID
    public var stage: PipelineStage
    public var kind: Kind
    /// Fraction of the stage done (0...1) when known.
    public var fraction: Double?
    public var message: String

    public init(sessionID: SessionID, stage: PipelineStage, kind: Kind, fraction: Double? = nil, message: String) {
        self.sessionID = sessionID
        self.stage = stage
        self.kind = kind
        self.fraction = fraction
        self.message = message
    }
}

/// The model servers and knowledge base the pipeline talks to (fakes in tests).
public struct PipelineServices: Sendable {
    public var stt: any SpeechTranscribing
    public var chat: any ChatCompleting
    public var prompts: @Sendable () throws -> PromptLibrary
    public var brain: @Sendable (Profile) throws -> any BrainIngesting
    /// Read-only search of the profile's knowledge base, for the reviewer.
    /// Throwing (for example ``GbrainServerError/notConnected(profile:)``) means
    /// the review runs without search.
    public var search: @Sendable (Profile) throws -> any BrainSearching
    /// Speaker diarization for meetings' system track; nil = none (the track is
    /// transcribed whole as "Muut"). Used only when `config.diarization.enabled`.
    public var diarizer: (any SpeakerDiarizing)?
    /// The transcript reviewer; nil = none (`reviewed` applies only the
    /// glossary and is done with a note). Used only when `config.review.enabled`.
    public var reviewer: (any TranscriptReviewing)?

    public init(
        stt: any SpeechTranscribing, chat: any ChatCompleting, prompts: @escaping @Sendable () throws -> PromptLibrary,
        brain: @escaping @Sendable (Profile) throws -> any BrainIngesting,
        search: @escaping @Sendable (Profile) throws -> any BrainSearching = { profile in
            throw GbrainServerError.notConnected(profile: profile.id)
        },
        diarizer: (any SpeakerDiarizing)? = nil, reviewer: (any TranscriptReviewing)? = nil
    ) {
        self.stt = stt
        self.chat = chat
        self.prompts = prompts
        self.brain = brain
        self.search = search
        self.diarizer = diarizer
        self.reviewer = reviewer
    }

    /// The configured endpoints: ``STTClient``, ``ChatClient``, the bundled prompts,
    /// ``GbrainServerIngestor`` and ``GbrainServerClient`` as the search (both
    /// throw ``GbrainServerError/notConnected(profile:)`` for a profile without a
    /// server), without a diarizer (`PipelineServices.liveWithDiarization` in
    /// ObserverDiarization adds one) and without a reviewer (set ``reviewer``).
    public static func live(config: ObserverConfig, paths: ObserverPaths) -> PipelineServices {
        PipelineServices(
            stt: STTClient(config: config.stt), chat: ChatClient(config: config.llm), prompts: { try PromptLibrary.load() },
            brain: { profile in try GbrainServerIngestor(profile: profile) },
            search: { profile in try GbrainServerClient(profile: profile) })
    }
}

/// Runs a session's pending stages in order: `transcribed` (meetings only),
/// `reviewed` (meetings only, see ``ReviewStage``), `summarized`, `ingested`.
///
/// For a meeting, `transcribed` first runs ``SessionDiarization`` on the system
/// track when `config.diarization.enabled` and a diarizer is configured, unless
/// a `speaker-ranges.json` was supplied. Diarization never fails the stage: on
/// failure or a single speaker it falls back to whole-track transcription and
/// reports a ``PipelineEvent/Kind/warning`` and a note in the stage status.
///
/// - Each stage whose status is `done` is skipped, so re-running a finished
///   session does nothing. A stage left `running` by a crashed process, or
///   `failed`, runs again.
/// - Before a stage runs its status becomes `running`; afterwards `done`, or
///   `failed` with the error message, in `meta.json`. A failure stops the run
///   and is rethrown; the next run resumes at the failed stage.
/// - `from` forces that stage and every later one to run again.
/// - When the profile is not connected to a gbrain server
///   (``GbrainServerError/notConnected(profile:)``), `ingested` becomes
///   `blocked` with that explanation: the transcript, summary and `page.md`
///   stay, the run returns normally, and a later run (after connecting the
///   profile) writes the page.
/// - While the review waits for the user's answers, `reviewed` is `blocked`
///   the same way and the later stages wait.
/// - `from: .reviewed` undoes every correction (``ReviewFiles/startOver(in:)``)
///   and reviews again; re-transcribing discards the review.
/// - At most one pipeline run is active at a time, across processes too (the
///   app and the CLI share `<root>/locks/pipeline.lock`): the model servers are
///   shared and take one request at a time, and two runs must never work on
///   the same session. Further calls wait their turn, then reload the session
///   and skip what the other run finished.
///
/// Outputs in the session directory: `transcript.json` and `transcript.md`;
/// `notes.json` and `summary.md`; `page.md` (the page as put) and `ingest.json`.
public struct Pipeline: Sendable {
    public static let sourceFileName = "source.txt"
    public static let pageFileName = "page.md"
    static let gate = AsyncLock()

    public let paths: ObserverPaths
    public let config: ObserverConfig
    public let services: PipelineServices
    public var timeZone: TimeZone
    /// The clock (review deadlines); fixed in tests.
    public var now: @Sendable () -> Date

    public init(
        paths: ObserverPaths, config: ObserverConfig, services: PipelineServices, timeZone: TimeZone = .current,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.paths = paths
        self.config = config
        self.services = services
        self.timeZone = timeZone
        self.now = now
    }

    /// The stages ``process(profile:session:from:onEvent:)`` runs.
    public static let stages: [PipelineStage] = [.transcribed, .reviewed, .summarized, .ingested]

    @discardableResult
    public func process(
        profile profileID: ProfileID, session sessionID: SessionID, from: PipelineStage? = nil,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void = { _ in }
    ) async throws -> SessionMeta {
        try await Self.exclusively(paths: paths) {
            try await processExclusively(profile: profileID, session: sessionID, from: from, onEvent: onEvent)
        }
    }

    /// Runs `body` while holding the in-process gate and the cross-process
    /// `<root>/locks/pipeline.lock`, so the app and the CLI never process (or
    /// relabel) sessions at the same time.
    static func exclusively<T: Sendable>(paths: ObserverPaths, _ body: @Sendable () async throws -> T) async throws -> T {
        await gate.acquire()
        let fileLock: FileLock
        do {
            fileLock = try await FileLock.acquire(at: paths.root.appending(path: "locks/pipeline.lock"))
        } catch {
            await gate.release()
            throw error
        }
        do {
            let result = try await body()
            fileLock.release()
            await gate.release()
            return result
        } catch {
            fileLock.release()
            await gate.release()
            throw error
        }
    }

    private func processExclusively(
        profile profileID: ProfileID, session sessionID: SessionID, from: PipelineStage?,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> SessionMeta {
        guard let profile = config.profile(profileID) else { throw ObserverError.notFound("no profile \(profileID)") }
        let store = SessionStore(paths: paths)
        var meta = try store.load(profile: profileID, id: sessionID)
        if let from {
            guard let start = Self.stages.firstIndex(of: from) else {
                throw ObserverError.invalidValue("--from must be one of \(Self.stages.map(\.rawValue).joined(separator: ", "))")
            }
            meta = try store.update(profile: profileID, id: sessionID) { meta in
                // An old session reads `reviewed` from `summarized`: keep it done when only later stages re-run.
                meta.status.settleReviewed()
                for stage in Self.stages[start...] { meta.status[stage] = .pending }
                if from == .reviewed { meta.review = nil }
            }
            if from == .reviewed { try ReviewFiles.startOver(in: store.directory(for: meta)) }
        }
        guard meta.status.recorded.state == .done else {
            throw ObserverError.invalidValue(
                "session \(sessionID) is not recorded yet (recorded=\(meta.status.recorded.state.rawValue))")
        }
        let directory = store.directory(for: meta)
        for stage in Self.stages {
            if meta.status[stage].state == .done {
                onEvent(PipelineEvent(sessionID: sessionID, stage: stage, kind: .skipped, message: "already done"))
                continue
            }
            meta = try store.update(profile: profileID, id: sessionID) { $0.mark(stage, .running) }
            onEvent(PipelineEvent(sessionID: sessionID, stage: stage, kind: .started, message: "\(stage.rawValue) started"))
            let report: @Sendable (Double?, String) -> Void = { fraction, message in
                onEvent(PipelineEvent(sessionID: sessionID, stage: stage, kind: .progress, fraction: fraction, message: message))
            }
            let warn: @Sendable (String) -> Void = { message in
                onEvent(PipelineEvent(sessionID: sessionID, stage: stage, kind: .warning, message: message))
            }
            let started = Date()
            do {
                let note = try await run(
                    stage, meta: meta, profile: profile, directory: directory, report: report, warn: warn)
                meta = try store.update(profile: profileID, id: sessionID) { $0.mark(stage, .done, error: note) }
                let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
                onEvent(
                    PipelineEvent(
                        sessionID: sessionID, stage: stage, kind: .finished, fraction: 1,
                        message: "\(stage.rawValue) done in \(seconds) s" + (note.map { " (\($0))" } ?? "")))
            } catch GbrainServerError.notConnected(let profile) {
                let message = GbrainServerError.notConnected(profile: profile).description
                meta = try store.update(profile: profileID, id: sessionID) { $0.mark(stage, .blocked, error: message) }
                onEvent(PipelineEvent(sessionID: sessionID, stage: stage, kind: .blocked, message: message))
                break
            } catch let blocked as StageBlocked {
                meta = try store.update(profile: profileID, id: sessionID) { $0.mark(stage, .blocked, error: blocked.message) }
                onEvent(PipelineEvent(sessionID: sessionID, stage: stage, kind: .blocked, message: blocked.message))
                break
            } catch {
                let message = Self.describe(error)
                _ = try? store.update(profile: profileID, id: sessionID) { $0.mark(stage, .failed, error: message) }
                onEvent(PipelineEvent(sessionID: sessionID, stage: stage, kind: .failed, message: message))
                throw PipelineError(stage: stage, sessionID: sessionID, message: message)
            }
        }
        return meta
    }

    /// Runs one stage; returns an optional note stored with the `done` status.
    private func run(
        _ stage: PipelineStage, meta: SessionMeta, profile: Profile, directory: URL,
        report: @escaping @Sendable (Double?, String) -> Void, warn: @escaping @Sendable (String) -> Void
    ) async throws -> String? {
        switch stage {
        case .recorded:
            return nil
        case .transcribed:
            guard meta.kind == .meeting else { return "text session: nothing to transcribe" }
            // A new transcript makes the old review and its saved copy meaningless.
            try ReviewFiles.discard(in: directory)
            if meta.review != nil {
                _ = try SessionStore(paths: paths).update(profile: meta.profileID, id: meta.id) { $0.review = nil }
            }
            return try await transcribe(meta: meta, directory: directory, report: report, warn: warn)
        case .reviewed:
            return try await ReviewStage(pipeline: self).run(meta: meta, profile: profile, directory: directory, report: report)
        case .summarized:
            return try await summarize(meta: meta, directory: directory, report: report)
        case .ingested:
            return try await ingest(meta: meta, profile: profile, directory: directory, report: report)
        }
    }

    private func transcribe(
        meta: SessionMeta, directory: URL, report: @escaping @Sendable (Double?, String) -> Void,
        warn: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        var assembler = TranscriptAssembler(stt: services.stt, userDisplayName: config.userDisplayName)
        var ranges: SpeakerRanges?
        var notes: [String] = []
        if FileManager.default.fileExists(atPath: directory.appending(path: SpeakerRanges.fileName).path) {
            notes.append("\(SpeakerRanges.fileName) supplied, diarization skipped")
        } else if config.diarization.enabled, let diarizer = services.diarizer {
            let step = SessionDiarization(
                diarizer: diarizer, config: config.diarization,
                voicePrints: VoicePrintStore(
                    directory: paths.voicePrintsDirectory(meta.profileID), threshold: config.diarization.matchThreshold))
            let outcome = try await step.run(meta: meta, directory: directory) { report(nil, $0) }
            ranges = outcome.ranges
            assembler.labels = outcome.labels
            notes.append(outcome.note)
            if let warning = outcome.warning { warn(warning) }
        }
        let transcript = try await assembler.transcribe(meta: meta, directory: directory, ranges: ranges) {
            fraction, message in report(fraction, message)
        }
        try transcript.write(to: directory)
        notes.insert("\(transcript.segments.count) segment(s), \(transcript.dropped.count) echo segment(s) removed", at: 0)
        return notes.joined(separator: "; ")
    }

    private func summarize(
        meta: SessionMeta, directory: URL, report: @escaping @Sendable (Double?, String) -> Void
    ) async throws -> String? {
        let summarizer = Summarizer(chat: services.chat, prompts: try services.prompts(), timeZone: timeZone)
        let result: Summarizer.Result
        if meta.kind == .meeting {
            let transcript = try Transcript.load(from: directory)
            if transcript.segments.isEmpty {
                result = Summarizer.Result(
                    notes: .empty(title: meta.title), mode: .empty, parts: 0, promptTokens: 0, completionTokens: 0,
                    wallSeconds: 0)
            } else {
                result = try await summarizer.summarizeMeeting(
                    transcript: transcript.promptText(userDisplayName: config.userDisplayName),
                    meetingDate: meta.startedAt
                ) { report(nil, $0) }
            }
        } else {
            let source = try Self.readSource(directory)
            report(nil, "summarising \(source.split(whereSeparator: \.isWhitespace).count) words")
            result = try await summarizer.summarizeThread(text: source, referenceDate: meta.startedAt)
        }
        let file = NotesFile(
            sessionID: meta.id, kind: meta.kind, mode: result.mode,
            model: result.mode == .empty ? nil : services.chat.modelName,
            referenceDate: summarizer.dateValues(meta.startedAt)["DATE"] ?? "", parts: result.parts,
            promptTokens: result.promptTokens, completionTokens: result.completionTokens,
            wallSeconds: result.wallSeconds, fallbackReason: result.fallbackReason, notes: result.notes)
        try file.write(to: directory, userDisplayName: config.userDisplayName)
        return "\(result.mode.rawValue), \(result.notes.decisions.count) decision(s), \(result.notes.actionItems.count) action item(s)"
    }

    private func ingest(
        meta: SessionMeta, profile: Profile, directory: URL, report: @escaping @Sendable (Double?, String) -> Void
    ) async throws -> String? {
        let notes = try NotesFile.load(from: directory).notes
        let renderer = PageRenderer(userDisplayName: config.userDisplayName, timeZone: timeZone)
        var meta = meta
        if meta.pageSlug == nil {
            // Store the slug before the first put so later runs update the same page.
            let source = meta.kind == .slackThread ? try Self.readSource(directory) : nil
            let slug = renderer.slug(for: meta, title: renderer.title(meta: meta, notes: notes), source: source)
            meta = try SessionStore(paths: paths).update(profile: meta.profileID, id: meta.id) { $0.pageSlug = slug }
        }
        let slug = meta.pageSlug ?? ""
        let page: BrainPage
        if meta.kind == .meeting {
            page = renderer.meetingPage(
                meta: meta, notes: notes, transcript: try Transcript.load(from: directory), slug: slug)
        } else {
            page = renderer.textPage(meta: meta, notes: notes, source: try Self.readSource(directory), slug: slug)
        }
        try writeAtomically(Data(page.markdown.utf8), to: directory.appending(path: Self.pageFileName))
        let ingestor = try services.brain(profile)
        let result = try await ingestor.ingest(page) { report(nil, $0) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try writeAtomically(try encoder.encode(result), to: directory.appending(path: IngestReport.fileName))
        return "\(result.slug) \(result.noop ? "unchanged" : (result.status ?? "written"))"
            + (result.revision.map { ", revision \($0)" } ?? "")
    }

    static func readSource(_ directory: URL) throws -> String {
        let url = directory.appending(path: sourceFileName)
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw ObserverError.notFound("\(url.path) does not exist")
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case let error as URLError:
            "\(error.failingURL?.absoluteString ?? "endpoint"): \(error.localizedDescription)"
        case is CancellationError: "cancelled"
        case let error as ObserverError: error.description
        case let error as ModelClientError: error.description
        case let error as GbrainServerError: error.description
        case let error as Summarizer.Failure: error.description
        case let error as PipelineError: error.message
        case let error as ReviewWorkspace.Refusal: error.message
        default: error.localizedDescription
        }
    }
}

/// Thrown by a stage that cannot go on yet (not an error): the stage becomes
/// `blocked` with `message` and the run ends normally.
struct StageBlocked: Error {
    var message: String
}

/// A pipeline stage failed; its status in `meta.json` is `failed` with the same message.
public struct PipelineError: Error, CustomStringConvertible, LocalizedError {
    public var stage: PipelineStage
    public var sessionID: SessionID
    public var message: String

    public init(stage: PipelineStage, sessionID: SessionID, message: String) {
        self.stage = stage
        self.sessionID = sessionID
        self.message = message
    }

    public var description: String { "\(stage.rawValue) failed for \(sessionID): \(message)" }
    public var errorDescription: String? { description }
}

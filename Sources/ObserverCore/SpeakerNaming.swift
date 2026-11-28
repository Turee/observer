import Foundation

/// A stretch of a session's audio in which one speaker talks alone, for
/// listening to the voice before naming it.
public struct SpeakerClip: Sendable, Equatable {
    /// The track whose audio file holds the clip.
    public var track: TrackRole
    /// Seconds from the beginning of the track's audio file.
    public var start: Double
    public var end: Double

    public var duration: Double { end - start }

    public init(track: TrackRole, start: Double, end: Double) {
        self.track = track
        self.start = start
        self.end = end
    }

    /// At most this many clips are offered per speaker.
    public static let limit = 3
    /// A clip is cut to this many seconds.
    public static let maximumSeconds = 12.0
    /// Stretches shorter than this are used only when the speaker has nothing longer.
    public static let preferredMinimumSeconds = 2.5
    /// Turns of one speaker with a pause up to this long between them are one stretch.
    public static let joinPauseSeconds = 1.0

    /// The speaker's longest uninterrupted stretches of speech, in the order they occur.
    public static func pick(speaker: Int, turns: [SpeakerTurn], track: TrackRole) -> [SpeakerClip] {
        var stretches: [SpeakerClip] = []
        var previousSpeaker: Int?
        for turn in turns.sorted(by: { $0.start < $1.start }) where turn.end > turn.start {
            defer { previousSpeaker = turn.speaker }
            guard turn.speaker == speaker else { continue }
            if previousSpeaker == speaker, let last = stretches.last, turn.start - last.end <= joinPauseSeconds {
                stretches[stretches.count - 1].end = turn.end
            } else {
                stretches.append(SpeakerClip(track: track, start: turn.start, end: turn.end))
            }
        }
        let long = stretches.filter { $0.duration >= preferredMinimumSeconds }
        return (long.isEmpty ? stretches : long)
            .sorted { $0.duration > $1.duration }
            .prefix(limit)
            .map { SpeakerClip(track: track, start: $0.start, end: min($0.end, $0.start + maximumSeconds)) }
            .sorted { $0.start < $1.start }
    }
}

/// One diarized speaker of a session, as the speaker list shows it.
public struct SessionSpeaker: Sendable, Equatable {
    /// Zero-based index; `observer speakers name` takes it one-based ("Puhuja N" = index N-1).
    public var index: Int
    public var label: String
    public var labelSource: DiarizationRecord.LabelSource
    public var speechSeconds: Double
    /// Transcript segments currently attributed to this speaker.
    public var segmentCount: Int
    /// The speaker's longest transcript segment (at most 120 characters), if transcribed.
    public var sampleQuote: String?
    /// The automatic voice-print match, if any.
    public var match: DiarizationRecord.Score?
    /// The best voice-print similarity, matched or not.
    public var bestScore: DiarizationRecord.Score?
    /// The voice prints to offer as this speaker's name, most similar first: the
    /// closest ones (at most three) that no other speaker of the session carries.
    public var candidates: [DiarizationRecord.Score]
    public var enrolledPrintID: UUID?
    /// Stretches of the recording to listen to, at most ``SpeakerClip/limit``.
    public var clips: [SpeakerClip]

    public init(
        index: Int, label: String, labelSource: DiarizationRecord.LabelSource, speechSeconds: Double, segmentCount: Int,
        sampleQuote: String?, match: DiarizationRecord.Score?, bestScore: DiarizationRecord.Score?, enrolledPrintID: UUID?,
        clips: [SpeakerClip] = [], candidates: [DiarizationRecord.Score] = []
    ) {
        self.index = index
        self.label = label
        self.labelSource = labelSource
        self.speechSeconds = speechSeconds
        self.segmentCount = segmentCount
        self.sampleQuote = sampleQuote
        self.match = match
        self.bestScore = bestScore
        self.candidates = candidates
        self.enrolledPrintID = enrolledPrintID
        self.clips = clips
    }
}

/// What naming a speaker did.
public struct SpeakerNamingResult: Sendable, Equatable {
    public enum VoicePrintAction: Sendable, Equatable {
        /// A new voice print was created in the session's profile.
        case enrolled(VoicePrint)
        /// An existing print with the same name was updated with this speaker's voice.
        case reinforced(VoicePrint)
        /// This speaker had already been enrolled into the print.
        case unchanged(VoicePrint)
        /// No print was written; the reason says why.
        case skipped(String)
    }

    public var speaker: SessionSpeaker
    public var previousLabel: String
    public var voicePrint: VoicePrintAction
    /// Transcript segments relabelled.
    public var relabelledSegments: Int
    /// Session files rewritten (transcript.json, transcript.md, notes.json, summary.md, page.md, diarization.json).
    public var updatedFiles: [String]
    /// True when `ingested` was reset to pending, so the next `process` run updates the gbrain page.
    public var ingestionPending: Bool

    public init(
        speaker: SessionSpeaker, previousLabel: String, voicePrint: VoicePrintAction, relabelledSegments: Int,
        updatedFiles: [String], ingestionPending: Bool
    ) {
        self.speaker = speaker
        self.previousLabel = previousLabel
        self.voicePrint = voicePrint
        self.relabelledSegments = relabelledSegments
        self.updatedFiles = updatedFiles
        self.ingestionPending = ingestionPending
    }
}

/// Lists and names the diarized speakers of a meeting session.
///
/// Every operation works inside one profile: the session is loaded through
/// ``SessionStore`` (which refuses a session of another profile) and the
/// voice prints come from that profile's `voiceprints/` directory only.
public struct SpeakerNaming: Sendable {
    public let paths: ObserverPaths
    public let config: ObserverConfig
    public var timeZone: TimeZone

    public init(paths: ObserverPaths, config: ObserverConfig, timeZone: TimeZone = .current) {
        self.paths = paths
        self.config = config
        self.timeZone = timeZone
    }

    /// The voice prints of `profile` (list, rename and delete them through the store).
    public func voicePrints(profile: ProfileID) -> VoicePrintStore {
        VoicePrintStore(directory: paths.voicePrintsDirectory(profile), threshold: config.diarization.matchThreshold)
    }

    /// The diarized speakers of a session, by index.
    /// - Throws: when the session has no usable `diarization.json`.
    public func speakers(profile: ProfileID, session: SessionID) throws -> [SessionSpeaker] {
        let (meta, directory, record) = try load(profile: profile, session: session)
        let transcript = try? Transcript.load(from: directory)
        let offset = meta.track(record.track)?.startOffsetSeconds ?? 0
        return record.speakers.map { describe($0, record: record, transcript: transcript, offset: offset) }
    }

    /// Names speaker `index` (zero-based) of a session `name`.
    ///
    /// 1. Enrols the speaker's voice in the session profile's voice prints: an
    ///    existing print with the same name (ignoring case) is reinforced,
    ///    otherwise a new one is created. Speakers with less speech than
    ///    `diarization.minimumEnrolSeconds` are relabelled without a print. A
    ///    print created earlier from this same speaker under another name, and
    ///    used nowhere else, is replaced.
    /// 2. Relabels the speaker in `diarization.json`, `transcript.json`/`.md`,
    ///    and (for "Puhuja N" or earlier names) in `notes.json`/`summary.md`.
    /// 3. Re-renders `page.md` when the session has a page, and resets
    ///    `ingested` to pending so the next ``Pipeline`` run updates the gbrain page.
    public func name(profile: ProfileID, session: SessionID, index: Int, as rawName: String) async throws
        -> SpeakerNamingResult
    {
        try await Pipeline.exclusively(paths: paths) {
            try await nameExclusively(profile: profile, session: session, index: index, as: rawName)
        }
    }

    private func nameExclusively(profile: ProfileID, session: SessionID, index: Int, as rawName: String) async throws
        -> SpeakerNamingResult
    {
        let name = rawName.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !name.isEmpty, name.count <= 80, Transcript.anchorName(name) == name else {
            throw ObserverError.invalidValue("a speaker name must be 1-80 characters without *:()[] or line breaks")
        }
        var (meta, directory, record) = try load(profile: profile, session: session)
        if let running = PipelineStage.allCases.first(where: { meta.status[$0].state == .running }) {
            throw ObserverError.invalidValue(
                "session \(session) is being processed (\(running.rawValue) is running); try again when it finishes")
        }
        guard let position = record.speakers.firstIndex(where: { $0.index == index }) else {
            throw ObserverError.notFound(
                "session \(session) has no speaker \(index + 1) (speakers 1-\(record.speakers.count))")
        }
        let previous = record.speakers[position]
        let action = try await enrol(previous, as: name, profile: profile)
        record.speakers[position].label = name
        record.speakers[position].labelSource = .user
        record.speakers[position].match = nil
        if case .enrolled(let print) = action { record.speakers[position].enrolledPrintID = print.id }
        if case .reinforced(let print) = action { record.speakers[position].enrolledPrintID = print.id }
        if case .skipped = action { record.speakers[position].enrolledPrintID = nil }
        try record.write(to: directory)
        var files = [DiarizationRecord.fileName]

        let offset = meta.track(record.track)?.startOffsetSeconds ?? 0
        var relabelled = 0
        var transcript = try? Transcript.load(from: directory)
        if var current = transcript {
            relabelled = SpeakerRelabel.transcript(&current, record: record, index: index, offset: offset, to: name)
            try current.write(to: directory)
            transcript = current
            files += [Transcript.fileName, Transcript.markdownFileName]
        }
        var notesFile = try? NotesFile.load(from: directory)
        if var current = notesFile,
            previous.label != name,
            SpeakerRelabel.isReplaceableInText(previous.label, userDisplayName: config.userDisplayName)
        {
            current.notes = SpeakerRelabel.notes(current.notes, replacing: previous.label, with: name)
            try current.write(to: directory, userDisplayName: config.userDisplayName)
            notesFile = current
            files += [NotesFile.fileName, NotesFile.summaryFileName]
        }
        if let slug = meta.pageSlug, let transcript, let notesFile {
            let page = PageRenderer(userDisplayName: config.userDisplayName, timeZone: timeZone).meetingPage(
                meta: meta, notes: notesFile.notes, transcript: transcript, slug: slug)
            try writeAtomically(Data(page.markdown.utf8), to: directory.appending(path: Pipeline.pageFileName))
            files.append(Pipeline.pageFileName)
        }
        meta = try SessionStore(paths: paths).update(profile: profile, id: session) { meta in
            meta.mark(.ingested, .pending, error: "speaker \(index + 1) renamed: \(previous.label) → \(name)")
        }
        return SpeakerNamingResult(
            speaker: describe(record.speakers[position], record: record, transcript: transcript, offset: offset),
            previousLabel: previous.label, voicePrint: action, relabelledSegments: relabelled, updatedFiles: files,
            ingestionPending: meta.status.ingested.state == .pending)
    }

    /// Writes the voice print for a speaker being named.
    private func enrol(_ speaker: DiarizationRecord.Speaker, as name: String, profile: ProfileID) async throws
        -> SpeakerNamingResult.VoicePrintAction
    {
        let minimum = config.diarization.minimumEnrolSeconds
        guard speaker.speechSeconds >= minimum else {
            return .skipped(
                String(format: "only %.1f s of speech; at least %.0f s is needed for a voice print", speaker.speechSeconds, minimum))
        }
        guard !speaker.embedding.isEmpty else { return .skipped("the speaker has no embedding") }
        let store = voicePrints(profile: profile)
        var prints = try await store.all()
        if let earlier = speaker.enrolledPrintID, let print = prints.first(where: { $0.id == earlier }) {
            if print.name.caseInsensitiveCompare(name) == .orderedSame { return .unchanged(print) }
            if print.enrolmentCount == 1 {
                // Created from this speaker only, under a name now corrected: replace it.
                try await store.delete(id: print.id)
                prints.removeAll { $0.id == print.id }
            }
        }
        if let existing = prints.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return .reinforced(
                try await store.reinforce(id: existing.id, embedding: speaker.embedding, speechSeconds: speaker.speechSeconds))
        }
        return .enrolled(try await store.enrol(name: name, embedding: speaker.embedding, speechSeconds: speaker.speechSeconds))
    }

    private func load(profile: ProfileID, session: SessionID) throws -> (SessionMeta, URL, DiarizationRecord) {
        let store = SessionStore(paths: paths)
        let meta = try store.load(profile: profile, id: session)
        guard meta.kind == .meeting else { throw ObserverError.invalidValue("session \(session) is not a meeting") }
        let directory = store.directory(for: meta)
        guard let record = try DiarizationRecord.load(from: directory) else {
            throw ObserverError.notFound("session \(session) has not been diarized (no \(DiarizationRecord.fileName))")
        }
        guard record.sessionID == meta.id else {
            throw ObserverError.isolationViolation("\(DiarizationRecord.fileName) belongs to session \(record.sessionID)")
        }
        guard record.status == .diarized || record.status == .singleSpeaker else {
            throw ObserverError.invalidValue(
                "session \(session) has no diarized speakers (\(record.status.rawValue): \(record.warning ?? "-"))")
        }
        return (meta, directory, record)
    }

    private func describe(
        _ speaker: DiarizationRecord.Speaker, record: DiarizationRecord, transcript: Transcript?, offset: Double
    ) -> SessionSpeaker {
        let segments = (transcript?.segments ?? []).filter {
            $0.track == record.track && record.speakerIndex(atTrackTime: $0.start - offset) == speaker.index
        }
        let quote = segments.max { $0.text.count < $1.text.count }.map { segment -> String in
            let text = segment.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return text.count > 120 ? String(text.prefix(119)) + "…" : text
        }
        // A name another speaker of this meeting already carries is not a candidate, nor is this speaker's own.
        let taken = Set(record.speakers.filter { $0.labelSource != .generic }.map { $0.label.lowercased() })
        let candidates = speaker.scores.filter { !taken.contains($0.name.lowercased()) }
        return SessionSpeaker(
            index: speaker.index, label: speaker.label, labelSource: speaker.labelSource,
            speechSeconds: speaker.speechSeconds, segmentCount: segments.count, sampleQuote: quote,
            match: speaker.match, bestScore: speaker.scores.first, enrolledPrintID: speaker.enrolledPrintID,
            clips: SpeakerClip.pick(speaker: speaker.index, turns: record.turns, track: record.track),
            candidates: candidates)
    }
}

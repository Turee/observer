import Foundation
import ObserverAgent
import ObserverCore

/// Finnish sample sessions for the snapshot renderer, written as real session
/// files so the views go through the same loaders as in the app.
enum SampleData {
    static let work = ProfileID(rawValue: "tyo") ?? ObserverConfig.defaultProfileID
    static let home = ProfileID(rawValue: "koti") ?? ObserverConfig.defaultProfileID

    /// 2026-11-20 10:15 in the current time zone.
    static var now: Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 10, minute: 15)) ?? Date()
    }

    /// Which sessions a sample home holds.
    struct Contents: OptionSet {
        let rawValue: Int
        static let done = Contents(rawValue: 1)
        static let failed = Contents(rawValue: 2)
        static let pending = Contents(rawValue: 4)
        /// A meeting whose review waits for answers.
        static let review = Contents(rawValue: 8)
        /// A thread saved from a screenshot, read and summarised.
        static let image = Contents(rawValue: 16)
        /// A thread saved from a screenshot, not read yet.
        static let imagePending = Contents(rawValue: 32)
        static let all: Contents = [.done, .failed, .pending, .review]
    }

    /// The chat model the sample configuration and sessions name: a made-up
    /// name, since a model name is whatever the user's endpoint serves.
    static let chatModel = "example-chat-model"

    /// Writes `config.json` and sample sessions under `root`; returns the meeting with notes.
    @discardableResult
    static func write(root: URL, contents: Contents) throws -> SessionMeta {
        let paths = ObserverPaths(root: root)
        var config = ObserverConfig(
            activeProfileID: work,
            profiles: [
                // The "failed" sample shows a session waiting for a server, so Työ is not connected there.
                contents.contains(.failed)
                    ? Profile(id: work, name: "Työ")
                    : Profile(
                        id: work, name: "Työ",
                        brain: BrainConnection(
                            kind: "gbrain",
                            settings: [
                                urlKey: "http://127.0.0.1:7433", "credentialsFile": "~/.config/observer/tyo-gbrain.json",
                            ])),
                Profile(id: home, name: "Koti"),
            ])
        config.userDisplayName = "Ture"
        config.llm["model"] = chatModel
        config.stt["model"] = "example-transcription-model"
        try ConfigStore(paths: paths).save(config)
        let store = SessionStore(paths: paths)
        let meeting = try writeMeeting(store: store)
        if contents.contains(.done) {
            try writeThread(store: store)
            try writeShortMeeting(store: store)
        }
        if contents.contains(.failed) {
            var failed = try store.create(
                profile: work, kind: .meeting, title: "Asiakastapaaminen: Pohjola Rakennus",
                startedAt: now.addingTimeInterval(-3 * 3600))
            failed.endedAt = failed.startedAt.addingTimeInterval(47 * 60)
            failed.setTrack(track(.system, minutes: 47))
            failed.mark(.recorded, .done)
            failed.mark(.transcribed, .done)
            failed.mark(
                .summarized, .failed,
                error: "http://127.0.0.1:11434/v1/chat/completions: The request timed out.")
            try store.update(failed)
            var blocked = try store.create(
                profile: work, kind: .meeting, title: "Budjettikatsaus", startedAt: now.addingTimeInterval(-5 * 3600))
            blocked.endedAt = blocked.startedAt.addingTimeInterval(25 * 60)
            blocked.setTrack(track(.mic, minutes: 25))
            for stage in [PipelineStage.recorded, .transcribed, .summarized] { blocked.mark(stage, .done) }
            blocked.mark(
                .ingested, .blocked, error: notConnected(work))
            try store.update(blocked)
        }
        if contents.contains(.review) { try writeReviewedMeeting(store: store) }
        if contents.contains(.image) { try writeImageThread(store: store, read: true) }
        if contents.contains(.imagePending) { try writeImageThread(store: store, read: false) }
        if contents.contains(.pending) {
            for (title, minutes, ago) in [("Sprintin suunnittelu", 58, 1.5), ("", 12, 0.6)] {
                var pending = try store.create(
                    profile: work, kind: .meeting, title: title, startedAt: now.addingTimeInterval(-ago * 3600))
                pending.endedAt = pending.startedAt.addingTimeInterval(Double(minutes) * 60)
                pending.setTrack(track(.mic, minutes: minutes))
                pending.mark(.recorded, .done)
                try store.update(pending)
            }
        }
        return meeting
    }

    static func track(_ role: TrackRole, minutes: Int) -> TrackInfo {
        TrackInfo(
            role: role, file: role.fileName, sampleRate: 16_000, channels: 1, startOffsetSeconds: 0.3,
            frames: Int64(minutes * 60 * 16_000))
    }

    private static func writeMeeting(store: SessionStore) throws -> SessionMeta {
        let started = Calendar.current.date(byAdding: .day, value: -1, to: now)?.addingTimeInterval(-75 * 60) ?? now
        var meta = try store.create(profile: work, kind: .meeting, title: "Kuusamo-projektin viikkopalaveri", startedAt: started)
        meta.endedAt = started.addingTimeInterval(32 * 60)
        meta.setTrack(track(.mic, minutes: 32))
        meta.setTrack(track(.system, minutes: 32))
        for stage in PipelineStage.allCases { meta.mark(stage, .done) }
        meta.pageSlug = "meetings/2026-11-19-kuusamo-projektin-viikkopalaveri-3fa9c1"
        try store.update(meta)
        let directory = store.directory(for: meta)
        try NotesFile(
            sessionID: meta.id, kind: .meeting, mode: .single, model: chatModel, referenceDate: "2026-11-19",
            parts: 1, promptTokens: 6_120, completionTokens: 640, wallSeconds: 41, notes: notes
        ).write(to: directory, userDisplayName: "Ture")
        try Transcript(sessionID: meta.id, segments: segments).write(to: directory)
        return meta
    }

    private static func writeThread(store: SessionStore) throws {
        var meta = try SessionImport.captureText(
            store: store, profile: work, kind: .slackThread, title: "Pallastunturin mökin vesijohtovuoto",
            text: "[2026-11-17 08:15] Liisa Nieminen: Keittiön lattialla on vettä.\n[2026-11-17 08:20] Ture: Voitko sulkea pääventtiilin?",
            startedAt: now.addingTimeInterval(-26 * 3600))
        meta.mark(.summarized, .done)
        meta.mark(.ingested, .done)
        try store.update(meta)
    }

    /// A thread saved from ``SampleImage``, with its note; `read`: the image was
    /// read and the thread summarised and sent to gbrain.
    @discardableResult
    static func writeImageThread(store: SessionStore, read: Bool) throws -> SessionMeta {
        var meta = try SessionImport.captureImage(
            store: store, profile: work, kind: .slackThread, title: read ? "" : "Mökin vesivuoto",
            data: SampleImage.png(), note: SampleImage.note, startedAt: now.addingTimeInterval(read ? -50 * 60 : -4 * 60))
        guard read else { return meta }
        let directory = store.directory(for: meta)
        try writeAtomically(
            Data((SampleImage.recognizedText + "\n").utf8), to: directory.appending(path: SessionImage.recognizedTextFileName))
        try writeAtomically(Data((SampleImage.record + "\n").utf8), to: directory.appending(path: Pipeline.sourceFileName))
        meta.mark(
            .transcribed, .done,
            error: "\(SampleImage.recognizedText.split(whereSeparator: \.isWhitespace).count) word(s) recognised by Apple Vision; read by \(chatModel) (1412+164 tokens, 2.1 s)")
        meta.mark(.summarized, .done)
        meta.mark(.ingested, .done)
        meta.pageSlug = "slack/saved/2026-11-20-mokin-vesivuoto-7c2e10"
        try store.update(meta)
        let notes = Notes(
            title: "Mökin vesivuoto",
            summary: "Liisa huomasi keittiön lattialla vettä tiskipöydän alta. Ture pyysi sulkemaan pääventtiilin, ja Liisa sulki sen. Pallaksen LVI tulee korjaamaan vuodon huomenna, ja Matti tuo kuivaimen perjantaina.",
            decisions: [.init(decision: "Pallaksen LVI korjaa vuodon.")],
            actionItems: [
                .init(task: "Soita putkimiehelle", owner: "Liisa Nieminen"),
                .init(task: "Tuo kuivain mökille", owner: "Matti Virtanen", dueText: "perjantaina"),
            ],
            openQuestions: [],
            people: [.init(name: "Liisa Nieminen"), .init(name: "Matti Virtanen"), .init(name: "Minä")],
            projects: [])
        try NotesFile(
            sessionID: meta.id, kind: .slackThread, mode: .single, model: chatModel, referenceDate: "2026-11-20",
            parts: 1, promptTokens: 820, completionTokens: 210, wallSeconds: 6, notes: notes
        ).write(to: directory, userDisplayName: "Ture")
        return meta
    }

    private static func writeShortMeeting(store: SessionStore) throws {
        let started = Calendar.current.date(byAdding: .day, value: -2, to: now) ?? now
        var meta = try store.create(profile: work, kind: .meeting, title: "Aamupalaveri", startedAt: started)
        meta.endedAt = started.addingTimeInterval(14 * 60)
        meta.setTrack(track(.mic, minutes: 14))
        for stage in PipelineStage.allCases { meta.mark(stage, .done) }
        try store.update(meta)
    }

    /// A meeting reviewed at 09:50 that waits for two answers until 17:50; one
    /// question was answered in the chat.
    @discardableResult
    static func writeReviewedMeeting(store: SessionStore) throws -> SessionMeta {
        let started = now.addingTimeInterval(-75 * 60)
        var meta = try store.create(profile: work, kind: .meeting, title: "Laskutuksen arkkitehtuurikatselmointi", startedAt: started)
        meta.endedAt = started.addingTimeInterval(38 * 60)
        meta.setTrack(track(.mic, minutes: 38))
        meta.setTrack(track(.system, minutes: 38))
        meta.mark(.recorded, .done)
        meta.mark(.transcribed, .done)
        let reviewedAt = started.addingTimeInterval(50 * 60)
        let review = SessionReview(
            sessionID: meta.id, model: chatModel, reviewedAt: reviewedAt,
            message: """
                I reviewed the transcript: 6 term(s) looked possibly misheard.

                From your glossary:
                - "graafana" → "Grafana" (2 place(s))

                I corrected:
                - "kuperneetes" → "Kubernetes" (5 place(s); found in gbrain)

                Please check:
                - q1: Is "pilfoorge" the Billforge billing service?
                - q2: Who is "Aino Virta"? Is it Aino Virtanen?
                - q3: Is "posgre" PostgreSQL, or something else?

                Answer here, or say "send it as it is".
                """,
            questions: [
                ReviewQuestion(
                    id: "q1", term: "pilfoorge", context: "[00:04:12] Puhuja 2: pilfoorgen kanta oli jumissa koko aamun",
                    text: "Is “pilfoorge” the Billforge billing service?", askedAt: reviewedAt),
                ReviewQuestion(
                    id: "q2", term: "Aino Virta", context: "[00:11:40] Ture: Aino Virta hoitaa migraation",
                    text: "Who is “Aino Virta”? Is it Aino Virtanen?", state: .answered, answer: "Aino Virtanen",
                    askedAt: reviewedAt, answeredAt: reviewedAt.addingTimeInterval(240)),
                ReviewQuestion(
                    id: "q3", term: "posgre", context: "[00:23:05] Puhuja 2: posgren replikaatio jää jälkeen",
                    text: "Is “posgre” PostgreSQL, or something else?", askedAt: reviewedAt),
            ],
            corrections: [
                ReviewCorrection(wrong: "graafana", right: "Grafana", source: .glossary, count: 2, at: reviewedAt),
                ReviewCorrection(wrong: "kuperneetes", right: "Kubernetes", source: .gbrain, count: 5, at: reviewedAt),
                ReviewCorrection(
                    wrong: "Aino Virta", right: "Aino Virtanen", source: .user, count: 3, questionID: "q2",
                    at: reviewedAt.addingTimeInterval(240)),
            ],
            deadline: reviewedAt.addingTimeInterval(8 * 3600))
        meta.mark(.reviewed, .blocked, error: "waiting for 2 answer(s)")
        meta.review = review.summary
        try store.update(meta)
        let directory = store.directory(for: meta)
        try review.write(to: directory)
        try Transcript(sessionID: meta.id, segments: segments).write(to: directory)
        return meta
    }

    /// The sample review chat: the reviewer's message, an answer and the reply.
    static func chat(review: SessionReview) -> [ReviewChatMessage] {
        let at = review.reviewedAt
        return [
            ReviewChatMessage(id: "m1", role: .assistant, text: review.message, at: at),
            ReviewChatMessage(id: "m2", role: .user, text: "Aino Virta on Aino Virtanen.", at: at.addingTimeInterval(230)),
            ReviewChatMessage(
                id: "m3", role: .assistant,
                text: "Corrected: “Aino Virta” is now **Aino Virtanen** in 3 places, and I added it to your glossary so later meetings get it right too.",
                actions: [
                    "Corrected \"Aino Virta\" to \"Aino Virtanen\": 3 place(s) in the transcript; added to the glossary",
                    "Answered q2: Aino Virtanen",
                ], at: at.addingTimeInterval(240)),
        ]
    }

    static let notes = Notes(
        title: "Kuusamo-projektin viikkopalaveri",
        summary: "Reviewed the status of the Kuusamo project. The bank's test environment has been down since Tuesday, delaying payment-integration testing by about a week. The release was moved to mid-December, and the customer will be told about the change by Friday.",
        decisions: [
            .init(decision: "Release moved to 15.12.2026.", rationale: "the outage of the bank's test environment"),
            .init(decision: "The payment-integration tests will run in two environments in parallel."),
        ],
        actionItems: [
            .init(task: "Ask the bank for a new schedule for restoring the test environment.", owner: "Mikko Korhonen", dueText: "by Friday", dueDate: "2026-11-21"),
            .init(task: "Update the release plan and tell the customer about the change.", owner: "Minä", dueText: "next week"),
            .init(task: "Find out whether the load tests can be run before the bank's environment is back."),
        ],
        openQuestions: [
            "Does the customer need to approve the new release date separately?",
            "Is the current test data enough for the load tests?",
        ],
        people: [.init(name: "Aino Virtanen", role: "project manager"), .init(name: "Mikko Korhonen"), .init(name: "Minä")],
        projects: ["Kuusamo-projekti"])

    static let segments: [TranscriptSegment] = [
        .init(start: 5, end: 9, speaker: "Aino Virtanen", track: .system, text: "Hyvää huomenta, aloitetaan. Käydään ensin läpi viime viikon tilanne."),
        .init(start: 12, end: 21, speaker: "Puhuja 2", track: .system, text: "Pankin testiympäristö on ollut alhaalla tiistaista asti, joten maksuintegraation testit ovat jumissa."),
        .init(start: 23, end: 30, speaker: "Ture", track: .mic, text: "Kuinka pitkä viive tästä arviolta tulee? Pitäisikö julkaisua siirtää?"),
        .init(start: 31, end: 40, speaker: "Aino Virtanen", track: .system, text: "Arvioisin noin viikon. Ehdotan, että siirretään julkaisu joulukuun puoliväliin."),
        .init(start: 41, end: 46, speaker: "Ture", track: .mic, text: "Sopii minulle. Kerron asiakkaalle perjantaihin mennessä."),
        .init(start: 48, end: 57, speaker: "Puhuja 2", track: .system, text: "Pyydän pankilta uuden aikataulun ympäristön palautukselle ja ilmoitan heti, kun kuulen jotain."),
    ]

    static let speakers: [SessionSpeaker] = [
        SessionSpeaker(
            index: 0, label: "Aino Virtanen", labelSource: .voicePrint, speechSeconds: 611, segmentCount: 48,
            sampleQuote: "Arvioisin noin viikon. Ehdotan, että siirretään julkaisu joulukuun puoliväliin.",
            match: .init(printID: UUID(), name: "Aino Virtanen", similarity: 0.86), bestScore: nil, enrolledPrintID: nil,
            clips: [
                SpeakerClip(track: .system, start: 64, end: 76), SpeakerClip(track: .system, start: 512, end: 521),
                SpeakerClip(track: .system, start: 1310, end: 1322),
            ]),
        SessionSpeaker(
            index: 1, label: "Puhuja 2", labelSource: .generic, speechSeconds: 402, segmentCount: 31,
            sampleQuote: "Pyydän pankilta uuden aikataulun ympäristön palautukselle ja ilmoitan heti, kun kuulen jotain.",
            match: nil, bestScore: .init(printID: UUID(), name: "Mikko Korhonen", similarity: 0.61), enrolledPrintID: nil,
            clips: [SpeakerClip(track: .system, start: 140, end: 152), SpeakerClip(track: .system, start: 905, end: 913)],
            candidates: [
                .init(printID: UUID(), name: "Mikko Korhonen", similarity: 0.61),
                .init(printID: UUID(), name: "Liisa Mäkelä", similarity: 0.44),
                .init(printID: UUID(), name: "Jari Nieminen", similarity: 0.31),
            ]),
        SessionSpeaker(
            index: 2, label: "Puhuja 3", labelSource: .generic, speechSeconds: 14, segmentCount: 2,
            sampleQuote: "Kuuluuko minut nyt?", match: nil, bestScore: nil, enrolledPrintID: nil,
            clips: [SpeakerClip(track: .system, start: 30, end: 33)]),
    ]

    /// The gbrain server URL's setting key, as the gbrain engine names it.
    static let urlKey = "url"

    /// What the pipeline stores for a profile without a gbrain server (the
    /// text of ``BrainNotConnected/message`` from the gbrain backend).
    static func notConnected(_ profile: ProfileID) -> String {
        "profile \(profile) is not connected to a gbrain server: set its server URL and credentials file "
            + "(observer profiles set \(profile) --gbrain-url URL --gbrain-credentials FILE, or Settings › Profiles), "
            + "then retry"
    }

    /// A connection check result for the snapshot's profiles (nothing is
    /// contacted), as the gbrain backend words it.
    static func connection(for profile: Profile) -> BrainConnectionCheck {
        guard let server = profile.brain[urlKey] else {
            return BrainConnectionCheck(
                profile: profile.id, server: nil, outcome: .notConfigured, summary: "Not connected to a gbrain server")
        }
        return BrainConnectionCheck(
            profile: profile.id, server: server, outcome: .connected,
            summary: "Connected to \(server) (gbrain 0.60.740.0) as observer (read, write)",
            details: [
                "client: observer (gbrain_cl_3fa9)", "grant profile: memory-writer", "scopes: read, write",
                "server surface: starter", "writes to source: default; reads from: default", "can write pages: yes",
                "slug restriction: none", "operations: get_page, put_page, whoami",
            ])
    }

    static let health: [HealthCheck] = [
        .init(id: .config, title: HealthChecker.title(.config), status: .ok, detail: "2 profile(s); data in ~/Library/Application Support/Observer"),
        .init(id: .speechToText, title: HealthChecker.title(.speechToText), status: .ok, detail: "http://127.0.0.1:8178/v1 answered HTTP 200 in 4 ms"),
        .init(id: .llm, title: HealthChecker.title(.llm), status: .failed, detail: "http://127.0.0.1:11434/v1 is not reachable (The request timed out.)"),
        .init(id: .memory, title: HealthChecker.title(.memory, engineNames: ["gbrain"]), status: .ok, detail: "Työ: Connected to http://127.0.0.1:7433 (gbrain 0.60.740.0) as observer (read, write)\nKoti: Not connected to a gbrain server"),
        .init(id: .diarization, title: HealthChecker.title(.diarization), status: .ok, detail: "Installed in ~/Library/Application Support/Observer/models/diarization"),
        .init(id: .prompts, title: HealthChecker.title(.prompts), status: .ok, detail: "Observer.app/Contents/Resources/Observer_ObserverCore.bundle/llm"),
        .init(id: .microphone, title: HealthChecker.title(.microphone), status: .ok, detail: "Allowed"),
        .init(id: .systemAudio, title: HealthChecker.title(.systemAudio), status: .warning, detail: "The last recording's system track was silent: nothing was playing, or Observer is not allowed under Privacy & Security › Screen & System Audio Recording"),
    ]
}

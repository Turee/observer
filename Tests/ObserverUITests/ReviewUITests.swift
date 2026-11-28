import Foundation
import ObserverAgent
import ObserverCore
import Testing

@testable import ObserverUI

/// Writes a meeting whose review asked `questions` questions at `reviewedAt`;
/// `waitsFor` nil = the review does not wait (0 hours), otherwise `reviewed`
/// is blocked until `reviewedAt + waitsFor`.
@discardableResult
func makeReviewedMeeting(
    paths: ObserverPaths, profile: ProfileID? = nil, reviewedAt: Date, waitsFor: TimeInterval? = 8 * 3600,
    questions: Int = 2, summarised: Bool = false
) throws -> SessionMeta {
    let store = SessionStore(paths: paths)
    let profile = try profile ?? ConfigStore(paths: paths).load().activeProfileID
    var meta = try store.create(profile: profile, kind: .meeting, title: "Arkkitehtuurikatselmointi", startedAt: reviewedAt.addingTimeInterval(-3600))
    let review = SessionReview(
        sessionID: meta.id, model: "test-model", reviewedAt: reviewedAt.roundedToMilliseconds,
        message: "I reviewed the transcript.",
        questions: (0..<questions).map { index in
            ReviewQuestion(
                id: "q\(index + 1)", term: "pilfoorge\(index)", context: "pilfoorge\(index) kaatui",
                text: "Is “pilfoorge\(index)” Billforge?", askedAt: reviewedAt)
        },
        corrections: [ReviewCorrection(wrong: "kuperneetes", right: "Kubernetes", source: .gbrain, count: 3, at: reviewedAt)],
        deadline: questions > 0 && !summarised ? waitsFor.map { reviewedAt.roundedToMilliseconds.addingTimeInterval($0) } : nil)
    meta.mark(.recorded, .done)
    meta.mark(.transcribed, .done)
    if summarised || questions == 0 || waitsFor == nil {
        for stage in Pipeline.stages { meta.mark(stage, .done) }
    } else {
        meta.mark(.reviewed, .blocked, error: "waiting for answers")
    }
    meta.review = review.summary
    try store.update(meta)
    let directory = store.directory(for: meta)
    try review.write(to: directory)
    try Transcript(
        sessionID: meta.id, segments: [.init(start: 1, end: 3, speaker: "Muut", track: .system, text: "pilfoorge0 kaatui.")]
    ).write(to: directory)
    return meta
}

@MainActor
@Suite struct ReviewStatusTests {
    let now = Date(timeIntervalSince1970: 1_795_000_000)

    func row(_ meta: SessionMeta, now: Date, waits: Bool = true, files: Set<String> = [SessionReview.fileName]) -> SessionRow {
        SessionRow.make(
            meta: meta, directory: URL(fileURLWithPath: "/tmp/x"), recordingID: nil, position: nil, failure: nil,
            notesTitle: nil, now: now, reviewWaits: waits, brainName: "Markdown folder", fileExists: { files.contains($0) })
    }

    @Test func aWaitingMeetingNeedsInputWithItsDeadlineAndOpensOnTheChat() throws {
        let paths = try makeHome()
        let meta = try makeReviewedMeeting(paths: paths, reviewedAt: now)
        let deadline = now.roundedToMilliseconds.addingTimeInterval(8 * 3600)

        let waiting = row(meta, now: now.addingTimeInterval(60))
        #expect(waiting.status == .needsInput(questions: 2, deadline: deadline))
        #expect(waiting.statusText == "Needs your answers")
        #expect(waiting.statusDetail(now: now)?.contains("2 questions about the transcript. Sent to Markdown folder") == true)
        #expect(waiting.defaultTab == .review)
        #expect(!waiting.canRetry)

        // After the deadline, or with the wait set to 0, it no longer waits but the questions stay open.
        #expect(row(meta, now: deadline.addingTimeInterval(1)).status == .needsInput(questions: 2, deadline: nil))
        let unheld = row(meta, now: now, waits: false)
        #expect(unheld.status == .needsInput(questions: 2, deadline: nil))
        #expect(unheld.statusText == "Questions open")
        #expect(unheld.statusDetail(now: now)?.contains("answers update the page in Markdown folder") == true)

        // Without a review file there is no chat to open.
        #expect(row(meta, now: now, files: []).defaultTab == .summary)
    }

    @Test func sentAsItIsOrAnsweredNoLongerNeedsInput() throws {
        let paths = try makeHome()
        var meta = try makeReviewedMeeting(paths: paths, reviewedAt: now, summarised: true)
        #expect(row(meta, now: now).status == .needsInput(questions: 2, deadline: nil))
        meta.review?.released = .sentAsIs
        #expect(row(meta, now: now).status == .done)
        meta.review?.released = nil
        meta.review?.openQuestions = 0
        #expect(row(meta, now: now).status == .done)
        #expect(row(meta, now: now).defaultTab == .summary)
    }

    @Test func otherUnfinishedWorkIsShownInsteadOfTheQuestions() throws {
        let paths = try makeHome()
        var meta = try makeReviewedMeeting(paths: paths, reviewedAt: now, summarised: true)
        meta.mark(.ingested, .blocked, error: "not connected")
        #expect(row(meta, now: now).status == .notConnected(message: "not connected"))
        meta.mark(.ingested, .pending)
        #expect(row(meta, now: now).status == .waiting)
    }

    @Test func momentReadsLikeASentence() {
        let calendar = Calendar(identifier: .gregorian)
        let base = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 10)) ?? now
        #expect(Formatting.moment(base.addingTimeInterval(3600), now: base, calendar: calendar).hasPrefix("today at 11"))
        #expect(Formatting.moment(base.addingTimeInterval(20 * 3600), now: base, calendar: calendar).hasPrefix("tomorrow at"))
        #expect(Formatting.moment(base.addingTimeInterval(3 * 86400), now: base, calendar: calendar).hasPrefix("on Mon 23 Nov at"))
    }
}

@MainActor
@Suite struct ReviewClockTests {
    @Test func launchLeavesWaitingMeetingsAloneAndTheClockQueuesThemAtTheDeadline() async throws {
        let paths = try makeHome(profiles: ["work", "home"])
        let harness = Harness(paths: paths)
        let start = harness.clock.now
        let waiting = try makeReviewedMeeting(paths: paths, reviewedAt: start, waitsFor: 3600)
        let other = try makeReviewedMeeting(paths: paths, profile: try ProfileID("home"), reviewedAt: start, waitsFor: 7200)
        let app = harness.app()
        app.launch()
        await app.queue.waitUntilIdle()

        #expect(harness.processor.calls.isEmpty)
        #expect(app.menuBarState == .input)
        #expect(app.inputRequests.map(\.session) == [waiting.id, other.id])  // every profile, soonest first
        #expect(app.inputRequests.first?.deadline == start.roundedToMilliseconds.addingTimeInterval(3600))
        #expect(app.sessions.first?.status == .needsInput(questions: 2, deadline: start.roundedToMilliseconds.addingTimeInterval(3600)))

        // The first deadline passes: only that meeting is queued, once.
        harness.clock.now = start.addingTimeInterval(3601)
        harness.processor.keepWaiting(waiting.id)  // a run that waits again is not queued over and over
        app.refreshReviewClock()
        app.refreshReviewClock()
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [waiting.id])
        app.refreshReviewClock()
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [waiting.id])
        #expect(app.inputRequests.map(\.session) == [other.id, waiting.id])  // the one still waiting first
    }

    @Test func aRunThatEndsWaitingAgainPostsNoProcessedNotification() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let meta = try makeReviewedMeeting(paths: paths, reviewedAt: harness.clock.now.addingTimeInterval(-9 * 3600))
        harness.processor.keepWaiting(meta.id)
        let app = harness.app()
        await app.setNotifyWhenProcessed(true)
        app.launch()
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [meta.id])
        #expect(harness.notifications.posted.isEmpty)
    }

    @Test func aDueMeetingIsQueuedAtLaunch() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let meta = try makeReviewedMeeting(paths: paths, reviewedAt: harness.clock.now.addingTimeInterval(-9 * 3600))
        let app = harness.app()
        app.launch()
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [meta.id])
    }

    @Test func settingTheWaitToZeroSendsWaitingMeetingsOn() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let meta = try makeReviewedMeeting(paths: paths, reviewedAt: harness.clock.now)
        let app = harness.app()
        app.launch()
        let settings = SettingsModel(app: app)
        #expect(settings.autoIngestChoices.contains(8))
        settings.setAutoIngestHours(0)
        await app.queue.waitUntilIdle()
        #expect(settings.error == nil)
        #expect(try ConfigStore(paths: paths).load().review.autoIngestHours == 0)
        #expect(harness.processor.calls.map(\.session) == [meta.id])
        // The questions stay answerable: the meeting still asks for input, without a deadline.
        #expect(app.inputRequests.first?.deadline == nil)

        settings.setReview(false)
        #expect(try ConfigStore(paths: paths).load().review.enabled == false)
        #expect(SettingsModel.waitText(0) == "Do not wait")
        #expect(SettingsModel.waitText(1) == "1 hour")
        #expect(SettingsModel.waitText(12) == "12 hours")
    }

    @Test func oldQuestionsDoNotKeepTheMenuBarAsking() throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        try makeReviewedMeeting(paths: paths, reviewedAt: harness.clock.now.addingTimeInterval(-30 * 86400), summarised: true)
        let app = harness.app()
        app.launch()
        #expect(app.inputRequests.isEmpty)
        #expect(app.menuBarState == .idle)
    }
}

@MainActor
@Suite struct ReviewChatModelTests {
    @Test func aTurnStreamsIsSavedAndQueuesTheMeetingItReleases() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let meta = try makeReviewedMeeting(paths: paths, reviewedAt: harness.clock.now)
        let app = harness.app()
        app.launch()
        let detail = SessionDetailModel(app: app, profile: meta.profileID, session: meta.id, tab: .review)
        await detail.chat.load()
        #expect(detail.chat.availability == .ready)
        #expect(detail.chat.messages.map(\.role) == [.assistant])
        #expect(detail.chat.waitingUntil == harness.clock.now.roundedToMilliseconds.addingTimeInterval(8 * 3600))
        #expect(detail.label(.review) == "Review (2)")

        detail.chat.draft = "   "
        #expect(!detail.chat.canSend)
        detail.chat.draft = " Kyllä, se on Billforge. "
        await detail.chat.send()

        #expect(harness.reviewChat.sent == ["Kyllä, se on Billforge."])
        #expect(detail.chat.draft.isEmpty)
        #expect(detail.chat.pending == nil)
        #expect(detail.chat.failure == nil)
        #expect(detail.chat.messages.map(\.role) == [.assistant, .user, .assistant])
        #expect(detail.chat.messages.last?.actions.count == 2)
        #expect(detail.chat.review?.openQuestions.isEmpty == true)
        #expect(detail.chat.waitingUntil == nil)
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [meta.id])
        #expect(app.inputRequests.isEmpty)
        #expect(detail.label(.review) == "Review")
    }

    @Test func aFailedTurnCanBeSentAgainAndAChangeBeforeTheFailureIsQueued() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let meta = try makeReviewedMeeting(paths: paths, reviewedAt: harness.clock.now)
        let app = harness.app()
        app.launch()
        let chat = SessionDetailModel(app: app, profile: meta.profileID, session: meta.id).chat
        await chat.load()

        // The model is unreachable: nothing changed, the message waits to be sent again.
        harness.reviewChat.failNext(.beforeChange)
        chat.draft = "se on Billforge"
        await chat.send()
        #expect(chat.failure == .init(text: "se on Billforge", message: "the chat model is not reachable"))
        #expect(chat.messages.count == 1)
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.isEmpty)

        // Edit puts the text back; Send Again sends it as it was.
        chat.editFailed()
        #expect(chat.draft == "se on Billforge")
        #expect(chat.failure == nil)
        chat.draft = ""
        harness.reviewChat.failNext(.afterChange)
        chat.draft = "se on Billforge"
        await chat.send()
        #expect(chat.failure?.message == "the chat model stopped answering")
        // The answers were saved before the failure: the reloaded review shows them, and the meeting goes on.
        #expect(chat.review?.openQuestions.isEmpty == true)
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [meta.id])

        await chat.retry()
        #expect(chat.failure == nil)
        #expect(harness.reviewChat.sent == ["se on Billforge", "se on Billforge", "se on Billforge"])
    }

    @Test func sendAsItIsReleasesAndQueuesTheMeeting() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let meta = try makeReviewedMeeting(paths: paths, reviewedAt: harness.clock.now)
        let app = harness.app()
        app.launch()
        #expect(app.menuBarState == .input)
        let chat = SessionDetailModel(app: app, profile: meta.profileID, session: meta.id).chat
        await chat.load()
        await chat.sendAsItIs()
        #expect(harness.reviewChat.releases == 1)
        #expect(chat.review?.release?.reason == .sentAsIs)
        #expect(chat.waitingUntil == nil)
        #expect(chat.error == nil)
        await app.queue.waitUntilIdle()
        #expect(harness.processor.calls.map(\.session) == [meta.id])
        #expect(app.inputRequests.isEmpty)
        #expect(app.menuBarState == .idle)
    }

    @Test func deletingTheChatStartsItAgainAndKeepsTheReview() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let meta = try makeReviewedMeeting(paths: paths, reviewedAt: harness.clock.now)
        let app = harness.app()
        app.launch()
        let chat = SessionDetailModel(app: app, profile: meta.profileID, session: meta.id).chat
        await chat.load()
        // Nothing was written yet: nothing to delete.
        #expect(!chat.canDelete)
        await chat.deleteChat()
        #expect(harness.reviewChat.deletes == 0)

        chat.draft = "se on Billforge"
        await chat.send()
        #expect(chat.messages.count == 3)
        #expect(chat.canDelete)
        await chat.deleteChat()
        #expect(harness.reviewChat.deletes == 1)
        #expect(chat.messages.map(\.role) == [.assistant])
        #expect(chat.error == nil)
        #expect(!chat.canDelete)
        // The answers the turn recorded stay.
        #expect(chat.review?.openQuestions.isEmpty == true)
        await chat.load()
        #expect(chat.messages.count == 1)
        // The answers released the meeting; let its processing finish before the app goes away.
        await app.queue.waitUntilIdle()
    }

    @Test func aMeetingSentWithoutAReviewOpensAChat() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let app = harness.app()
        let store = SessionStore(paths: paths)
        var meeting = try store.create(profile: app.config.activeProfileID, kind: .meeting)
        meeting.mark(.recorded, .done)
        for stage in Pipeline.stages { meeting.mark(stage, .done) }
        try store.update(meeting)
        let directory = store.directory(for: meeting)

        // Without a transcript there is nothing to talk about.
        let empty = ReviewChatModel(app: app, profile: meeting.profileID, session: meeting.id)
        await empty.load()
        #expect(empty.availability == .unavailable("This meeting has no transcript to talk about."))

        try Transcript(
            sessionID: meeting.id, segments: [.init(start: 1, end: 3, speaker: "Muut", track: .system, text: "pilfoorge kaatui.")]
        ).write(to: directory)
        let detail = SessionDetailModel(app: app, profile: meeting.profileID, session: meeting.id, tab: .review)
        await detail.chat.load()
        #expect(detail.chat.availability == .ready)
        app.reloadSessions()
        let row = try #require(app.sessions.first { $0.id == meeting.id })
        #expect(row.hasChat && !row.hasReview)
        #expect(detail.chat.isUnreviewed)
        #expect(detail.chat.messages.map(\.text) == [ReviewActions.openedMessage])
        #expect(detail.chat.waitingUntil == nil)
        #expect(detail.label(.review) == "Review")
        detail.chat.draft = "pilfoorge on Billforge"
        #expect(detail.chat.canSend)
    }

    @Test func sessionsWithoutAReviewExplainWhy() async throws {
        let paths = try makeHome()
        let harness = Harness(paths: paths)
        let app = harness.app()
        let store = SessionStore(paths: paths)
        var meeting = try store.create(profile: app.config.activeProfileID, kind: .meeting)
        meeting.mark(.recorded, .done)
        try store.update(meeting)
        let thread = try SessionImport.captureText(
            store: store, profile: app.config.activeProfileID, kind: .slackThread, title: "", text: "Viesti")

        let pending = ReviewChatModel(app: app, profile: meeting.profileID, session: meeting.id)
        await pending.load()
        #expect(pending.availability == .unavailable("The review appears here after the meeting has been transcribed and reviewed."))
        pending.draft = "hei"
        #expect(!pending.canSend)

        let text = ReviewChatModel(app: app, profile: thread.profileID, session: thread.id)
        await text.load()
        guard case .unavailable(let reason) = text.availability else {
            Issue.record("a thread has no review chat")
            return
        }
        #expect(reason.hasPrefix("Only meetings are reviewed"))
    }
}

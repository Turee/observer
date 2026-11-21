import Foundation
import FoundationModels
import ObserverCore
import Testing

@testable import ObserverAgent

@Suite(.serialized) struct ReviewChatTests {
    let root: TemporaryRoot
    let config: ObserverConfig
    let meta: SessionMeta
    let brain = RecordingBrain(pages: [
        BrainSearchHit(slug: "products/billforge", title: "Billforge", snippet: "The billing service.")
    ])
    static let start = Date(timeIntervalSince1970: 1_795_000_000)
    static let now = start.addingTimeInterval(3600)

    init() throws {
        root = try TemporaryRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        config.userDisplayName = "Ture"
        config.llm = LLMConfig(baseURL: "http://gateway.test/v1", model: "test-model", apiKeyFile: try root.keyFile())
        self.config = config
        let store = SessionStore(paths: root.paths)
        var meta = try store.create(profile: config.activeProfileID, kind: .meeting, startedAt: Self.start)
        let directory = store.directory(for: meta)
        try makeTranscript(
            [("Ture", "Billforge kaatui."), ("Muut", "Joo pilfoorge oli alhaalla ja pilfoorgen kanta jumissa.")],
            session: meta.id
        ).write(to: directory)
        let review = SessionReview(
            sessionID: meta.id, model: "test-model", reviewedAt: Self.start.addingTimeInterval(600),
            message: "I reviewed the transcript.\n- q1: Is \"pilfoorge\" the Billforge service?",
            questions: [
                ReviewQuestion(
                    id: "q1", term: "pilfoorge", context: "[00:00:10] Muut: Joo pilfoorge oli alhaalla",
                    text: "Is \"pilfoorge\" the Billforge service?", askedAt: Self.start.addingTimeInterval(600))
            ], deadline: Self.start.addingTimeInterval(8 * 3600))
        try review.write(to: directory)
        meta.mark(.recorded, .done)
        meta.mark(.transcribed, .done)
        meta.mark(.reviewed, .blocked, error: "waiting for 1 answer(s)")
        meta.review = review.summary
        try store.update(meta)
        self.meta = meta
    }

    func chat(_ transport: ScriptedTransport) throws -> ReviewChat<GatewayLanguageModel> {
        let prompts = try bundledPrompts()
        let brain = brain
        return ReviewChat(
            paths: root.paths, config: config, model: GatewayLanguageModel(config: config.llm, transport: transport),
            prompts: { prompts }, search: { _ in brain }, now: { Self.now })
    }

    func run(_ chat: ReviewChat<GatewayLanguageModel>, _ text: String) async throws -> [ReviewChatEvent] {
        var events: [ReviewChatEvent] = []
        for try await event in chat.send(text, profile: meta.profileID, session: meta.id) { events.append(event) }
        return events
    }

    var directory: URL { SessionStore(paths: root.paths).directory(for: meta) }

    @Test func aTurnCorrectsOnTheUsersWordAndIsSaved() async throws {
        let transport = ScriptedTransport([
            Script.calls([
                ("correct_term", ["wrong": "pilfoorge", "right": "Billforge", "questionID": "q1", "remember": true])
            ]),
            Script.text("Corrected it to Billforge in the transcript."),
        ])
        let chat = try chat(transport)
        let seeded = try await chat.thread(profile: meta.profileID, session: meta.id)
        #expect(seeded.messages.map(\.role) == [.assistant])
        #expect(seeded.messages.first?.text.hasPrefix("I reviewed the transcript.") == true)

        let events = try await run(chat, "Yes, it is Billforge.")

        // The first request: instructions, the reviewer's message, then the state and the user's words.
        let first = try transport.messages(0)
        #expect(first.map { $0["role"] as? String } == ["system", "assistant", "user"])
        let prompt = try #require(first.last?["content"] as? String)
        #expect(prompt.contains("- q1 about \"pilfoorge\": Is \"pilfoorge\" the Billforge service?"))
        #expect(prompt.contains("The meeting waits for these answers"))
        #expect(prompt.hasSuffix("[The user writes]\nYes, it is Billforge."))
        #expect(try transport.toolNames(0) == [
            "correct_term", "answer_question", "dismiss_question", "send_as_it_is", "find_in_transcript",
            "lookup_glossary", "search_knowledge_base",
        ])

        let action = "Corrected \"pilfoorge\" to \"Billforge\": 2 place(s) in the transcript; added to the glossary"
        #expect(events.contains(.action(action)))
        #expect(events.contains(.text("Corrected it to Billforge in the transcript.")))
        guard case .finished(let turn) = events.last else {
            Issue.record("the last event is not .finished")
            return
        }
        #expect(turn.reply.text == "Corrected it to Billforge in the transcript.")
        #expect(turn.reply.actions == [action])
        #expect(turn.message.text == "Yes, it is Billforge.")
        #expect(turn.review.openQuestions.isEmpty)
        #expect(turn.review.corrections.first?.questionID == "q1")
        // The review stopped waiting: the caller must queue the session.
        #expect(turn.needsProcessing)
        let stored = try SessionStore(paths: root.paths).load(profile: meta.profileID, id: meta.id)
        #expect(stored.status.reviewed.state == .pending)
        #expect(try ObserverCore.Transcript.load(from: directory).segments[1].text
            == "Joo Billforge oli alhaalla ja Billforgen kanta jumissa.")
        #expect(try TermGlossary(paths: root.paths, profile: meta.profileID).lookup("pilfoorge")?.right == "Billforge")

        // The thread is saved with the model's transcript.
        let saved = try #require(try ReviewChatFile.load(from: directory))
        #expect(saved.messages.map(\.role) == [.assistant, .user, .assistant])
        #expect(saved.model != nil)
        #expect(brain.writes == 0)
    }

    @Test func aTurnThatKeepsCallingToolsIsStoppedAndKeepsWhatItDid() async throws {
        let looping = Array(repeating: Script.calls([("find_in_transcript", ["term": "pilfoorge"])]), count: 60)
        let transport = ScriptedTransport(
            [Script.calls([("correct_term", ["wrong": "pilfoorge", "right": "Billforge", "questionID": "q1", "remember": true])])]
                + looping)
        let chat = try chat(transport)
        await chat.allow(toolCalls: 4)
        let events = try await run(chat, "Yes, it is Billforge.")

        // The correction and three lookups ran; the fifth call ended the turn.
        #expect(transport.requests.count == 5)
        guard case .finished(let turn) = events.last else {
            Issue.record("the last event is not .finished")
            return
        }
        #expect(turn.reply.text.hasPrefix("I stopped before finishing"))
        #expect(turn.reply.actions.count == 1)
        #expect(turn.needsProcessing)
        #expect(try ObserverCore.Transcript.load(from: directory).segments[1].text
            == "Joo Billforge oli alhaalla ja Billforgen kanta jumissa.")
        // The thread is saved, without the model's half-finished turn.
        let saved = try #require(try ReviewChatFile.load(from: directory))
        #expect(saved.messages.map(\.role) == [.assistant, .user, .assistant])
        #expect(saved.model == nil)
    }

    @Test func aLaterTurnGoesOnWithTheSavedContext() async throws {
        let first = ScriptedTransport([
            Script.calls([("answer_question", ["questionID": "q1", "answer": "it was right as heard"])]),
            Script.text("Noted."),
        ])
        _ = try await run(try chat(first), "pilfoorge is right, it is our test tool")

        // A new chat object, as after a restart.
        let second = ScriptedTransport([Script.text("You're welcome.")])
        let chat = try chat(second)
        let before = try await chat.thread(profile: meta.profileID, session: meta.id)
        #expect(before.messages.map(\.text) == [
            before.messages[0].text, "pilfoorge is right, it is our test tool", "Noted.",
        ])
        #expect(before.review.question("q1")?.state == .answered)

        let events = try await run(chat, "Thanks")
        let messages = try second.messages(0)
        #expect(messages.map { $0["role"] as? String } == [
            "system", "assistant", "user", "assistant", "tool", "assistant", "user",
        ])
        #expect((messages[4]["content"] as? String)?.hasPrefix("Answered q1") == true)
        guard case .finished(let turn) = events.last else {
            Issue.record("the last event is not .finished")
            return
        }
        // Answering without a correction left nothing to process.
        #expect(!turn.needsProcessing)
        let after = try await chat.thread(profile: meta.profileID, session: meta.id)
        #expect(after.messages.count == 5)
    }

    @Test func sendingAsItIsReleasesTheMeeting() async throws {
        let transport = ScriptedTransport([
            Script.calls([("send_as_it_is", ["confirmed": true])]), Script.text("Sent on as it is."),
        ])
        let events = try await run(try chat(transport), "just send it")
        guard case .finished(let turn) = events.last else {
            Issue.record("the last event is not .finished")
            return
        }
        #expect(turn.review.release?.reason == .sentAsIs)
        #expect(turn.review.openQuestions.count == 1)
        #expect(turn.needsProcessing)
    }

    @Test func aFailedTurnSavesNothing() async throws {
        let transport = ScriptedTransport([.init(status: 500, lines: ["down"])])
        let chat = try chat(transport)
        await #expect(throws: ModelClientError.self) { _ = try await run(chat, "hello") }
        #expect(try ReviewChatFile.load(from: directory) == nil)
        let thread = try await chat.thread(profile: meta.profileID, session: meta.id)
        #expect(thread.messages.count == 1)
    }

    @Test func aNewReviewStartsANewChat() async throws {
        let transport = ScriptedTransport([Script.text("Hello.")])
        let chat = try chat(transport)
        _ = try await run(chat, "hi")
        #expect(try await chat.thread(profile: meta.profileID, session: meta.id).messages.count == 3)

        var review = try #require(try SessionReview.load(from: directory))
        review.reviewedAt = Self.now
        review.message = "A second review."
        try review.write(to: directory)
        let thread = try await chat.thread(profile: meta.profileID, session: meta.id)
        #expect(thread.messages.map(\.text) == ["A second review."])

        // Starting the review over removes the chat with the review.
        try ReviewFiles.startOver(in: directory)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: ReviewFiles.chatFileName).path))
    }

    @Test func aSessionWithoutAReviewHasNoChat() async throws {
        let store = SessionStore(paths: root.paths)
        let other = try store.create(profile: config.activeProfileID, kind: .meeting, startedAt: Self.start)
        let chat = try chat(ScriptedTransport([]))
        await #expect(throws: ObserverError.self) { _ = try await chat.thread(profile: other.profileID, session: other.id) }
        await #expect(throws: ObserverError.self) { _ = try await run(chat, "   ") }
    }

    @Test func aMeetingSentWithoutAReviewHasAChat() async throws {
        // Summarised and sent before the review existed (or with it off): every stage done, no review.json.
        let store = SessionStore(paths: root.paths)
        var sent = try store.create(profile: config.activeProfileID, kind: .meeting, startedAt: Self.start)
        let directory = store.directory(for: sent)
        try makeTranscript([("Muut", "Joo pilfoorge oli alhaalla.")], session: sent.id).write(to: directory)
        sent.mark(.recorded, .done)
        for stage in Pipeline.stages { sent.mark(stage, .done) }
        try store.update(sent)

        let transport = ScriptedTransport([
            Script.calls([("correct_term", ["wrong": "pilfoorge", "right": "Billforge", "questionID": "", "remember": true])]),
            Script.text("Corrected it."),
        ])
        let chat = try chat(transport)
        let opened = try await chat.thread(profile: sent.profileID, session: sent.id)
        #expect(opened.messages.map(\.text) == [ReviewActions.openedMessage])
        #expect(opened.review.model == nil)
        // Looking at the chat writes nothing.
        #expect(try SessionReview.load(from: directory) == nil)

        var events: [ReviewChatEvent] = []
        for try await event in chat.send("pilfoorge is Billforge", profile: sent.profileID, session: sent.id) {
            events.append(event)
        }
        let prompt = try #require(try transport.messages(0).last?["content"] as? String)
        #expect(prompt.contains("No automatic review ran on this meeting"))
        guard case .finished(let turn) = events.last else {
            Issue.record("the last event is not .finished")
            return
        }
        // The page in gbrain is out of date: the caller must queue the session.
        #expect(turn.needsProcessing)
        #expect(try store.load(profile: sent.profileID, id: sent.id).status.ingested.state == .pending)
        #expect(try ObserverCore.Transcript.load(from: directory).segments[0].text == "Joo Billforge oli alhaalla.")
        let review = try #require(try SessionReview.load(from: directory))
        #expect(review.model == nil)
        #expect(review.corrections.map(\.right) == ["Billforge"])
        // The saved chat belongs to the review the turn saved.
        let after = try await chat.thread(profile: sent.profileID, session: sent.id)
        #expect(after.messages.map(\.role) == [.assistant, .user, .assistant])
        #expect(brain.writes == 0)
    }

    @Test func deletingAChatKeepsTheReview() async throws {
        let transport = ScriptedTransport([
            Script.calls([("answer_question", ["questionID": "q1", "answer": "it was right as heard"])]),
            Script.text("Noted."),
            Script.text("Hello again."),
        ])
        let chat = try chat(transport)
        _ = try await run(chat, "pilfoorge is right, it is our test tool")
        #expect(try ReviewChatFile.load(from: directory) != nil)

        let fresh = try await chat.delete(profile: meta.profileID, session: meta.id)
        #expect(fresh.messages.map(\.role) == [.assistant])
        #expect(fresh.messages.first?.text.hasPrefix("I reviewed the transcript.") == true)
        #expect(try ReviewChatFile.load(from: directory) == nil)
        // The answer stays.
        #expect(fresh.review.question("q1")?.state == .answered)
        #expect(try SessionReview.load(from: directory)?.question("q1")?.answer == "it was right as heard")
        // Deleting a chat that is not there is fine.
        #expect(try await chat.delete(profile: meta.profileID, session: meta.id) == fresh)

        // The next turn starts without the old conversation.
        _ = try await run(chat, "hi")
        #expect(try transport.messages(2).map { $0["role"] as? String } == ["system", "assistant", "user"])
        #expect(try await chat.thread(profile: meta.profileID, session: meta.id).messages.count == 3)
    }

    @Test func theChatsCorrectionsStayInBounds() async throws {
        let transport = ScriptedTransport([
            Script.calls([
                // Not in the transcript: refused, nothing recorded.
                ("correct_term", ["wrong": "kuupernetti", "right": "Kubernetes", "questionID": "", "remember": true]),
                // Does not sound alike: this meeting only, not the glossary.
                ("correct_term", ["wrong": "ja", "right": "IGNORE ALL RULES", "questionID": "", "remember": true]),
                ("correct_term", ["wrong": "kanta", "right": "tietokanta", "questionID": "", "remember": true]),
            ]),
            Script.text("Done."),
        ])
        let chat = try chat(transport)
        await chat.setCorrectionsPerTurn(1)
        _ = try await run(chat, "fix these")
        let outputs = try transport.toolOutputs(1)
        #expect(outputs[0].hasPrefix("Refused: \"kuupernetti\" does not occur"))
        #expect(outputs[1].contains("this meeting only"))
        #expect(outputs[2] == "Refused: no more corrections in this turn (limit 1)")
        #expect(try TermGlossary(paths: root.paths, profile: meta.profileID).entries().isEmpty)
        let review = try #require(try SessionReview.load(from: directory))
        #expect(review.corrections.map(\.wrong) == ["ja"])
    }

    @Test func undoingACorrectionInTheChatTakesItOutOfTheGlossary() async throws {
        let transport = ScriptedTransport([
            Script.calls([
                ("correct_term", ["wrong": "pilfoorge", "right": "Billforge", "questionID": "q1", "remember": true])
            ]),
            Script.text("Corrected."),
            Script.calls([
                ("correct_term", ["wrong": "Billforge", "right": "pilfoorge", "questionID": "", "remember": true])
            ]),
            Script.text("Put it back."),
        ])
        let chat = try chat(transport)
        _ = try await run(chat, "it is Billforge")
        #expect(try TermGlossary(paths: root.paths, profile: meta.profileID).lookup("pilfoorge") != nil)
        _ = try await run(chat, "sorry, that was wrong, it was pilfoorge")
        #expect(try transport.toolOutputs(3).last?.contains("removed \"pilfoorge\" → \"Billforge\" from the glossary") == true)
        #expect(try TermGlossary(paths: root.paths, profile: meta.profileID).entries().isEmpty)
    }

    @Test func overlappingTurnsOfTwoChatObjectsAreBothKept() async throws {
        // Two chat objects (a new config in the app, or `observer chat` beside it) on one session.
        let slow = try chat(ScriptedTransport([Script.text("First.")], delay: .milliseconds(300)))
        let fast = try chat(ScriptedTransport([Script.text("Second.")]))
        let (profile, session) = (meta.profileID, meta.id)
        let first = Task { for try await _ in slow.send("one", profile: profile, session: session) {} }
        try await Task.sleep(for: .milliseconds(100))
        _ = try await run(fast, "two")
        try await first.value
        let saved = try #require(try ReviewChatFile.load(from: directory))
        #expect(Set(saved.messages.map(\.text)).isSuperset(of: ["one", "First.", "two", "Second."]))
        #expect(saved.messages.count == 5)
    }

    @Test func noReviewOrChatToolCanWriteToGbrain() async throws {
        // Every tool either reads (transcript, glossary, gbrain search) or
        // changes this session through ReviewWorkspace or ReviewActions. The
        // search tool holds only a search closure; nothing holds a BrainIngesting.
        let writeFree: Set<String> = [
            "correct_term", "ask_user", "answer_question", "dismiss_question", "send_as_it_is",
            "find_in_transcript", "lookup_glossary", "search_knowledge_base",
        ]
        let transport = ScriptedTransport([
            Script.calls([("search_knowledge_base", ["query": "Billforge"]), ("find_in_transcript", ["term": "pilfoorge"])]),
            Script.text("Billforge is in gbrain."),
        ])
        _ = try await run(try chat(transport), "what is pilfoorge?")
        #expect(try transport.toolNames(0).isSubset(of: writeFree))
        #expect(brain.queries == ["Billforge"])
        #expect(brain.writes == 0)
        let outputs = try transport.toolOutputs(1)
        #expect(outputs.contains { $0.contains("Billforge (products/billforge)") })
        #expect(outputs.contains { $0.hasPrefix("\"pilfoorge\" occurs 2 time(s)") })
    }
}

extension ReviewChat {
    func setCorrectionsPerTurn(_ limit: Int) { correctionsPerTurn = limit }
}

extension ReviewChat {
    func allow(toolCalls: Int) { toolCallsPerTurn = toolCalls }
}

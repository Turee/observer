import Foundation
import ObserverTestSupport
import Testing

@testable import ObserverCore

@Suite struct PromptLibraryTests {
    /// The bundled copies must stay identical to eval/llm, which the evaluation script uses.
    @Test func bundledPromptsMatchEvalFiles() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let library = try PromptLibrary.load()
        let names = ["schema.json"] + PromptLibrary.Kind.allCases.map(\.rawValue).flatMap { ["prompts/\($0).system.txt", "prompts/\($0).user.txt"] }
        for name in names {
            let bundled = try Data(contentsOf: library.directory.appending(path: name))
            let source = try Data(contentsOf: repo.appending(path: "eval/llm/\(name)"))
            #expect(bundled == source, "\(name) differs from eval/llm/\(name)")
        }
    }

    @Test func rendersPlaceholders() throws {
        let library = try PromptLibrary.load()
        let user = library.user(.meeting, ["DATE": "2026-11-17", "WEEKDAY": "tiistai", "TRANSCRIPT": "[00:00:01] Minä: moi", "PART_NOTE": ""])
        #expect(user.contains("Meeting date: 2026-11-17 (tiistai)"))
        #expect(user.contains("[00:00:01] Minä: moi"))
        #expect(!user.contains("{{"))
        #expect(PromptLibrary.render("{{A}} {{B}}", ["A": "x"]) == "x {{B}}")
        // A placeholder inside a value is text, not a placeholder.
        #expect(PromptLibrary.render("{{A}} {{B}}", ["A": "{{B}}", "B": "y"]) == "{{B}} y")
    }
}

@Suite struct SummarizerTests {
    let helsinki = TimeZone(identifier: "Europe/Helsinki") ?? .current
    // 2026-11-17 10:00 Helsinki, a Tuesday.
    let tuesday = Date(timeIntervalSince1970: 1_794_902_400)

    @Test func singleCallPassesDateAndSanitises() async throws {
        let chat = FakeChat(queue: [ChatResponse(content: FakeChat.notesJSON(title: "Palaveri", owner: "Muut"), finishReason: "stop")])
        let summarizer = Summarizer(chat: chat, prompts: try PromptLibrary.load(), timeZone: helsinki)
        let result = try await summarizer.summarizeMeeting(transcript: "[00:00:01] Minä: moi", meetingDate: tuesday)
        #expect(result.mode == .single)
        #expect(result.notes.title == "Palaveri")
        #expect(result.notes.actionItems.first?.owner == nil)  // "Muut" is never an owner
        #expect(result.notes.people.map(\.name) == ["Matti"])
        let user = try #require(chat.requests.first?.messages.last?.content)
        #expect(user.contains("Meeting date: 2026-11-17 (tiistai)"))
        #expect(chat.requests.count == 1)
    }

    @Test func truncatedSingleCallFallsBackToMapReduce() async throws {
        let chat = FakeChat(queue: [ChatResponse(content: "{\"title\":", finishReason: "length")])
        let summarizer = Summarizer(chat: chat, prompts: try PromptLibrary.load(), chunkWords: 4, timeZone: helsinki)
        let transcript = "[00:00:01] Minä: yksi kaksi\n[00:00:05] Muut: kolme neljä\n[00:00:09] Minä: viisi kuusi"
        let result = try await summarizer.summarizeMeeting(transcript: transcript, meetingDate: tuesday)
        #expect(result.mode == .chunked)
        #expect(result.parts == 3)
        #expect(result.fallbackReason?.contains("cut off") == true)
        #expect(chat.requests.count == 1 + 3 + 1)  // failed single, three maps, one reduce
        let firstMap = chat.requests[1].messages.last?.content ?? ""
        #expect(firstMap.contains("This is part 1 of 3"))
        let reduce = chat.requests[4]
        #expect(reduce.messages.first?.content.contains("merge partial notes") == true)
        #expect(reduce.messages.last?.content.contains("<part 3>") == true)
    }

    @Test func longTranscriptsGoStraightToMapReduce() async throws {
        let chat = FakeChat()
        let summarizer = Summarizer(chat: chat, prompts: try PromptLibrary.load(), singleCallWordLimit: 5, chunkWords: 5, timeZone: helsinki)
        let transcript = (0..<4).map { "[00:00:0\($0)] Muut: sana sana sana" }.joined(separator: "\n")
        let result = try await summarizer.summarizeMeeting(transcript: transcript, meetingDate: tuesday)
        #expect(result.mode == .chunked)
        #expect(result.fallbackReason == nil)
        #expect(chat.requests.count == result.parts + 1)
    }

    @Test func invalidJSONFromSlackPromptIsAnError() async throws {
        let chat = FakeChat(queue: [ChatResponse(content: "not json", finishReason: "stop")])
        let summarizer = Summarizer(chat: chat, prompts: try PromptLibrary.load(), timeZone: helsinki)
        await #expect(throws: Summarizer.Failure.self) {
            try await summarizer.summarizeThread(text: "[2026-11-16 09:12] Laura: moi", referenceDate: tuesday)
        }
        let user = chat.requests.first?.messages.last?.content ?? ""
        #expect(user.contains("first message date: 2026-11-16, maanantai"))
    }

    @Test func dateHelpers() {
        #expect(Summarizer.finnishWeekday(tuesday, timeZone: helsinki) == "tiistai")
        #expect(Summarizer.isoDay(tuesday, timeZone: helsinki) == "2026-11-17")
        #expect(Summarizer.split("a b\nc d e\nf", chunkWords: 3) == ["a b", "c d e", "f"])
        #expect(Summarizer.split("a b\nc\n\nd e f g", chunkWords: 3) == ["a b\nc", "d e f g"])
    }

    @Test func notesSanitising() {
        let notes = Notes(
            title: " T ", summary: "S", decisions: [Notes.Decision(decision: "D", rationale: " ")],
            actionItems: [Notes.ActionItem(task: "X", owner: "muut", dueText: "", dueDate: "ensi viikolla")],
            people: [Notes.Person(name: "Minä"), Notes.Person(name: "Aino", role: "PM")]
        ).sanitized()
        #expect(notes.title == "T")
        #expect(notes.decisions.first?.rationale == nil)
        #expect(notes.actionItems.first == Notes.ActionItem(task: "X"))
        #expect(notes.people == [Notes.Person(name: "Aino", role: "PM")])
    }

    @Test func unnamedSpeakerStaysAnOwnerButIsNotAPerson() {
        let notes = Notes(
            title: "T", summary: "S", actionItems: [Notes.ActionItem(task: "X", owner: "Puhuja 3")],
            people: [Notes.Person(name: "Puhuja 3"), Notes.Person(name: "Muut"), Notes.Person(name: "Aino")]
        ).sanitized()
        #expect(notes.actionItems.first?.owner == "Puhuja 3")
        #expect(notes.people == [Notes.Person(name: "Aino")])
    }

    @Test func summaryMarkdownShowsTheUserByName() {
        let notes = Notes(
            title: "Palaveri", summary: "Sovittiin.", actionItems: [Notes.ActionItem(task: "Testata.", owner: "Minä", dueText: "tiistaina", dueDate: "2026-11-24")])
        let markdown = NotesRenderer(userDisplayName: "Ture").summaryMarkdown(notes)
        #expect(markdown.contains("- [ ] Ture: Testata. (due: tiistaina, 2026-11-24)"))
        #expect(markdown.hasPrefix("# Palaveri\n"))
    }
}

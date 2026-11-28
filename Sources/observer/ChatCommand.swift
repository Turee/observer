import ArgumentParser
import Foundation
import ObserverAgent
import ObserverCore
import ObserverLive

struct ChatCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "chat",
        abstract: "Talk with the review agent about a meeting's transcript review.",
        discussion: """
            Shows the session's review chat (the reviewer's first message and the conversation since), then reads \
            your messages until end of input or /quit. -m sends one message and exits. A meeting that was \
            summarised and sent to the memory engine without a review has a chat too: say what the transcript got wrong. \
            --delete removes the conversation (corrections and answers stay). The agent can correct terms \
            on your word (also in the summary, and in the glossary for later meetings), answer or dismiss its \
            questions, and send the meeting as it is; it only reads the memory engine. When an answer lets the meeting go on, \
            or a summarised meeting's page must be sent again, run `observer process <session>` (the app does this \
            itself). The chat is kept in review-chat.json in the session folder.
            """)
    @Argument(help: "Session id, \"latest\" or a unique part of the id.") var session: String
    @Option(help: "Profile id (default: the active profile).") var profile: String?
    @Option(name: [.customShort("m"), .long], help: "Send this one message and exit.") var message: String?
    @Flag(help: "Delete the conversation and exit; corrections and answers stay.") var delete = false

    func validate() throws {
        if delete && message != nil { throw ValidationError("give --delete or -m, not both") }
    }

    func run() async throws {
        let (_, config) = try loadConfig()
        let profile = try resolveProfile(profile, in: config)
        let paths = paths()
        let meta = try resolveSession(session, profile: profile.id, store: SessionStore(paths: paths))
        let chat = LiveInference.reviewChat(paths: paths, config: config)
        let thread: ReviewChatThread
        do {
            thread = try await chat.thread(profile: profile.id, session: meta.id)
            if delete {
                _ = try await chat.delete(profile: profile.id, session: meta.id)
                let removed = thread.messages.count - 1
                print(removed > 0 ? "deleted the chat of \(meta.id) (\(removed) message(s))" : "\(meta.id) has no conversation to delete")
                return
            }
        } catch {
            throw CLIError("\(error)")
        }
        if let message {
            try await Self.turn(message, chat: chat, profile: profile.id, session: meta.id)
            return
        }
        for item in thread.messages { Self.show(item) }
        while true {
            print("> ", terminator: "")
            fflush(stdout)
            guard let line = readLine() else { break }
            let text = line.trimmingCharacters(in: .whitespaces)
            if text == "/quit" || text == "/exit" { break }
            if text.isEmpty { continue }
            do {
                try await Self.turn(text, chat: chat, profile: profile.id, session: meta.id)
            } catch let error as CLIError {
                printError("Error: \(error.description)")
            }
        }
    }

    static func show(_ message: ReviewChatMessage) {
        let who = message.role == .user ? "you" : "agent"
        print("\(who):")
        for line in message.text.split(separator: "\n", omittingEmptySubsequences: false) { print("  \(line)") }
        for action in message.actions { print("  [\(action)]") }
        print()
    }

    /// Sends one message and prints the reply as it streams.
    static func turn(_ text: String, chat: some ReviewChatting, profile: ProfileID, session: SessionID) async throws {
        var printed = ""
        var started = false
        do {
            for try await event in chat.send(text, profile: profile, session: session) {
                switch event {
                case .text(let reply):
                    if !started {
                        print("agent:")
                        print("  ", terminator: "")
                        started = true
                    }
                    if reply.hasPrefix(printed) {
                        print(String(reply.dropFirst(printed.count)).replacingOccurrences(of: "\n", with: "\n  "), terminator: "")
                    } else {
                        print("\n  " + reply.replacingOccurrences(of: "\n", with: "\n  "), terminator: "")
                    }
                    printed = reply
                    fflush(stdout)
                case .action(let action):
                    if started { print() }
                    print("  [\(action)]")
                    if started { print("  ", terminator: "") }
                case .finished(let turn):
                    if !started {
                        print("agent:")
                        print("  " + turn.reply.text.replacingOccurrences(of: "\n", with: "\n  "), terminator: "")
                    }
                    print()
                    let open = turn.review.openQuestions.count
                    if open > 0 { print("(\(open) question(s) still open)") }
                    if turn.needsProcessing {
                        print("run `observer process \(session)` to summarise the meeting and update its page in the memory engine")
                    }
                }
            }
        } catch {
            if started { print() }
            throw CLIError("\(error)")
        }
    }
}

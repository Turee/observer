import ObserverAgent
import ObserverCore
import SwiftUI

/// The review chat of a meeting: whether it waits for answers (with "Send as
/// It Is"), the corrections and questions, the thread with the reply as it
/// streams, and a field to answer. It scrolls by itself, with the field kept
/// at the bottom.
struct ReviewTab: View {
    @Bindable var chat: ReviewChatModel
    let app: AppModel
    @State private var confirmsDelete = false

    var body: some View {
        switch chat.availability {
        case .loading:
            Placeholder(symbol: "bubble.left.and.text.bubble.right", text: "Loading the review…")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .unavailable(let reason):
            Placeholder(symbol: "bubble.left.and.text.bubble.right", text: reason)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .ready:
            VStack(spacing: 0) {
                if let review = chat.review { ReviewStateBar(chat: chat, review: review, now: app.services.now(), brain: app.brainName(for: chat.profile)) }
                thread
                Divider()
                composer.padding(.horizontal, 24).padding(.vertical, 12)
            }
        }
    }

    private var thread: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let review = chat.review, !review.corrections.isEmpty || !review.questions.isEmpty {
                        ReviewOverview(review: review, brain: app.brainName(for: chat.profile))
                    }
                    ForEach(chat.messages) { message in
                        ChatBubble(
                            role: message.role, text: message.text, actions: message.actions,
                            time: Formatting.day(message.at, now: app.services.now()))
                    }
                    if let pending = chat.pending {
                        ChatBubble(role: .user, text: pending.text, actions: [], time: nil)
                        ChatBubble(role: .assistant, text: pending.reply, actions: pending.actions, time: nil, writing: true)
                    }
                    if let failure = chat.failure { FailedMessage(chat: chat, failure: failure) }
                    if let error = chat.error { Hint(symbol: "exclamationmark.circle.fill", text: error, color: .red) }
                    Color.clear.frame(height: 1).id(Self.bottom)
                }
                .padding(24)
            }
            .onAppear { proxy.scrollTo(Self.bottom, anchor: .bottom) }
            .onChange(of: chat.messages.count) { proxy.scrollTo(Self.bottom, anchor: .bottom) }
            .onChange(of: chat.pending) { proxy.scrollTo(Self.bottom, anchor: .bottom) }
            .onChange(of: chat.failure) { proxy.scrollTo(Self.bottom, anchor: .bottom) }
        }
    }

    private static let bottom = "bottom"

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                confirmsDelete = true
            } label: {
                Label("Delete Chat", systemImage: "trash").labelStyle(.iconOnly)
            }
            .disabled(!chat.canDelete)
            .help("Delete this conversation; corrections and answers stay")
            .accessibilityLabel("Delete Chat")
            .confirmationDialog("Delete this chat?", isPresented: $confirmsDelete) {
                Button("Delete Chat", role: .destructive) { Task { await chat.deleteChat() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The conversation is removed. Corrections already made and answers already given stay.")
            }
            TextField(placeholder, text: $chat.draft, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
                .onSubmit { Task { await chat.send() } }
                .disabled(chat.isSending)
            Button {
                Task { await chat.send() }
            } label: {
                Label(chat.isSending ? "Writing…" : "Send", systemImage: "arrow.up.circle.fill")
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!chat.canSend)
        }
    }

    private var placeholder: String {
        if chat.isUnreviewed { return "Say what the transcript got wrong, e.g. \u{201C}pilfoorge is Billforge\u{201D}" }
        return (chat.review?.openQuestions.isEmpty ?? true)
            ? "Tell the reviewer if a correction is wrong, or ask about the review"
            : "Answer in your own words, e.g. \u{201C}pilfoorge is Billforge\u{201D}"
    }
}

/// The line at the top of the chat: until when the meeting waits for answers,
/// with "Send as It Is", or why it no longer waits.
struct ReviewStateBar: View {
    let chat: ReviewChatModel
    let review: SessionReview
    let now: Date
    /// The name of the profile's memory engine.
    let brain: String

    var body: some View {
        if let text {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: symbol).foregroundStyle(color)
                Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if chat.waitingUntil != nil {
                    Button(chat.isReleasing ? "Sending…" : "Send as It Is") { Task { await chat.sendAsItIs() } }
                        .disabled(chat.isReleasing || chat.isSending)
                        .help("Summarise the meeting and send it to \(brain) now; the questions stay answerable")
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.10))
            Divider()
        }
    }

    private var open: Int { review.openQuestions.count }

    private var text: String? {
        if let deadline = chat.waitingUntil {
            return "Waiting for your answers. It will be summarised and sent to \(brain) \(Formatting.moment(deadline, now: now))."
        }
        guard open > 0 else { return nil }
        let questions = Formatting.count(open, "question")
        switch review.release?.reason {
        case .sentAsIs?: return "Sent as it is. Answers to the \(questions) still update the page in \(brain)."
        case .deadlinePassed?: return "The wait ran out, so it was sent as it is. Answers to the \(questions) still update the page in \(brain)."
        case nil: return "It does not wait for answers (Settings › General). Answers to the \(questions) update the page in \(brain)."
        }
    }

    private var symbol: String { chat.waitingUntil != nil ? "clock.badge.questionmark" : "info.circle" }
    private var color: Color { chat.waitingUntil != nil ? .orange : .secondary }
}

/// The corrections made (wrong → right) and the questions asked, from `review.json`.
struct ReviewOverview: View {
    let review: SessionReview
    /// The name of the profile's memory engine, where a `gbrain` correction was found.
    let brain: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !review.corrections.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle("Corrections")
                    ForEach(Array(review.corrections.enumerated()), id: \.offset) { _, correction in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "pencil.line").foregroundStyle(.secondary).frame(width: 16)
                            let wrong = Text(verbatim: correction.wrong).strikethrough().foregroundStyle(.secondary)
                            let right = Text(verbatim: correction.right).fontWeight(.semibold)
                            Text("\(wrong)  →  \(right)").textSelection(.enabled)
                            Text(detail(correction)).font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            if !review.questions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle("Questions")
                    ForEach(review.questions) { question in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: symbol(question)).foregroundStyle(color(question)).frame(width: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(question.text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                Text(state(question)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }

    private func detail(_ correction: ReviewCorrection) -> String {
        let source: String =
            switch correction.source {
            case .glossary: "from your glossary"
            case .gbrain: "found in \(brain)"
            case .user: "on your word"
            case .agent: "well-known term"
            }
        var parts = [source, Formatting.count(correction.count, "place")]
        if correction.notesCount > 0 { parts.append("\(correction.notesCount) in the summary") }
        return parts.joined(separator: " · ")
    }

    private func symbol(_ question: ReviewQuestion) -> String {
        switch question.state {
        case .open: "questionmark.circle.fill"
        case .answered: "checkmark.circle.fill"
        case .dismissed: "minus.circle"
        }
    }

    private func color(_ question: ReviewQuestion) -> Color {
        switch question.state {
        case .open: .orange
        case .answered: .green
        case .dismissed: .secondary
        }
    }

    private func state(_ question: ReviewQuestion) -> String {
        switch question.state {
        case .open: "\(question.id) · \u{201C}\(question.term)\u{201D} · open"
        case .answered: "\(question.id) · answered: \(question.answer ?? "")"
        case .dismissed: "\(question.id) · set aside"
        }
    }
}

/// One message of the review chat. The reviewer's on the left, the user's on
/// the right; the changes the agent made are listed under its message.
struct ChatBubble: View {
    let role: ReviewChatMessage.Role
    let text: String
    let actions: [String]
    let time: String?
    var writing = false

    private var isUser: Bool { role == .user }

    var body: some View {
        HStack {
            if isUser { Spacer(minLength: 80) }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 8) {
                    if text.isEmpty, writing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Thinking…").foregroundStyle(.secondary)
                        }
                    } else {
                        Text(Self.formatted(text))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !actions.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                                Label {
                                    Text(action).fixedSize(horizontal: false, vertical: true)
                                } icon: {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                }
                                .font(.caption)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    isUser ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.09),
                    in: RoundedRectangle(cornerRadius: 12))
                if let time {
                    Text(isUser ? time : "Reviewer · \(time)").font(.caption2).foregroundStyle(.tertiary)
                } else if writing {
                    Text("Reviewer · writing…").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            if !isUser { Spacer(minLength: 80) }
        }
    }

    /// Inline Markdown (bold, code) when the text parses; the plain text otherwise.
    static func formatted(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

/// A message whose turn failed (the model was unreachable, …), with Send Again.
struct FailedMessage: View {
    let chat: ReviewChatModel
    let failure: ReviewChatModel.Failure

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack {
                Spacer(minLength: 80)
                Text(failure.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.red.opacity(0.6)))
            }
            Hint(symbol: "exclamationmark.circle.fill", text: "Not answered: \(failure.message)", color: .red)
                .multilineTextAlignment(.trailing)
            HStack(spacing: 8) {
                Button("Edit") { chat.editFailed() }
                Button("Send Again") { Task { await chat.retry() } }.disabled(chat.isSending)
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

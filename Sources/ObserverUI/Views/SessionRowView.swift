import AppKit
import ObserverCore
import SwiftUI

/// One recent session in the panel: title, date, duration, status and actions.
struct SessionRowView: View {
    let row: SessionRow
    let app: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
            if let request = app.rowRequest, request.session == row.id {
                RowConfirmation(row: row, action: request.action, app: app)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { open(row.defaultTab) }
    }

    private var content: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: kindSymbol)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).font(.body.weight(.medium)).lineLimit(1).truncationMode(.tail)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    StatusPill(row: row)
                }
                if case .failed(_, let message) = row.status {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let detail = row.statusDetail(now: app.services.now()) {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if row.needsInput, row.hasReview {
                    Button {
                        open(.review)
                    } label: {
                        Label("Answer in the review chat", systemImage: "bubble.left.and.text.bubble.right")
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .padding(.top, 1)
                }
                if case .processing(_, let fraction) = row.status {
                    ProgressBar(fraction: fraction).padding(.top, 2)
                }
            }
            actions
        }
    }

    private var actions: some View {
        HStack(spacing: 2) {
            if row.canRetry {
                Button {
                    app.retry(row)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Retry processing")
            }
            Menu {
                Button("Open Summary") { open(.summary) }.disabled(!row.hasSummary)
                Button(row.kind.isText ? "Open Saved Text" : "Open Transcript") { open(.transcript) }
                    .disabled(!row.hasTranscript)
                if row.kind == .meeting {
                    Button("Name Speakers…") { open(.speakers) }.disabled(!row.hasTranscript)
                    Button("Open Review Chat") { open(.review) }.disabled(!row.hasChat)
                }
                Divider()
                Button("Show in Finder") { app.showInFinder(row) }
                Button("Retry Processing") { app.retry(row) }.disabled(!row.canRetry)
                Divider()
                if row.kind == .meeting {
                    Button("Delete Review Chat…") { app.rowRequest = .init(session: row.id, action: .deleteChat) }
                        .disabled(!row.hasConversation || !row.canDelete)
                }
                Button("Delete Session…", role: .destructive) {
                    app.rowRequest = .init(session: row.id, action: .deleteSession)
                }
                .disabled(!row.canDelete)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Actions")
        }
        .padding(.top, 1)
    }

    private func open(_ tab: SessionDetailModel.Tab) {
        openWindow(value: SessionRef(profile: row.profile, session: row.id, tab: tab))
        NSApplication.shared.activate()
    }

    private var kindSymbol: String {
        if row.hasImage { return "photo" }
        return switch row.kind {
        case .meeting: "person.2.wave.2"
        case .slackThread: "bubble.left.and.bubble.right"
        case .note: "note.text"
        }
    }

    private var subtitle: String {
        var parts = [Formatting.day(row.startedAt, now: app.services.now())]
        if let duration = row.duration { parts.append(Formatting.duration(duration)) }
        if row.kind == .slackThread { parts.append("thread") }
        return parts.joined(separator: " · ")
    }
}

/// "Delete this?", asked in the row: the panel closes when a dialog opens, so
/// the question stays where the click was.
struct RowConfirmation: View {
    let row: SessionRow
    let action: AppModel.RowRequest.Action
    let app: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { app.rowRequest = nil }
                Button(confirm, role: .destructive) {
                    Task {
                        switch action {
                        case .deleteSession: await app.delete(row)
                        case .deleteChat: await app.deleteChat(row)
                        }
                    }
                }
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }

    private var question: String {
        switch action {
        case .deleteSession: "Delete “\(row.title)”?"
        case .deleteChat: "Delete the review chat of “\(row.title)”?"
        }
    }

    private var detail: String {
        switch action {
        case .deleteSession where row.hasImage:
            "The image, the text read from it and its summary go to the Trash. A page already sent to \(row.brainName) stays there."
        case .deleteSession:
            row.kind.isText
                ? "The saved text and its summary go to the Trash. A page already sent to \(row.brainName) stays there."
                : "The recording, transcript and summary go to the Trash. A page already sent to \(row.brainName) stays there."
        case .deleteChat: "The conversation is removed. Corrections already made and answers already given stay."
        }
    }

    private var confirm: String {
        switch action {
        case .deleteSession: "Move to Trash"
        case .deleteChat: "Delete Chat"
        }
    }
}

/// The coloured status label of a session row.
struct StatusPill: View {
    let row: SessionRow

    var body: some View {
        Text(row.statusText)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .fixedSize()
    }

    private var color: Color {
        switch row.status {
        case .recording: .red
        case .queued, .waiting, .deleting, .done: .secondary
        case .processing: .accentColor
        case .failed: .red
        case .notConnected: .orange
        case .needsInput(_, let deadline): deadline == nil ? .secondary : .orange
        }
    }
}

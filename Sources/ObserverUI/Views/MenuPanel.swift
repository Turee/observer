import AppKit
import ObserverCore
import SwiftUI

/// The window that drops down from the menu bar item.
public struct MenuPanel: View {
    @Bindable var app: AppModel
    @Environment(\.openWindow) private var openWindow
    /// Called by Quit; the app stops a recording and terminates.
    let onQuit: () -> Void

    public static let width: CGFloat = 360

    public init(app: AppModel, onQuit: @escaping () -> Void) {
        self.app = app
        self.onQuit = onQuit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            StatusHeader(app: app).padding(14)
            if let notice = app.notice {
                NoticeBanner(notice: notice, app: app).padding(.horizontal, 14).padding(.bottom, 12)
            }
            if app.recording.microphoneDenied {
                MicrophoneDeniedBanner(app: app).padding(.horizontal, 14).padding(.bottom, 12)
            }
            if let error = app.recording.error {
                NoticeBanner(notice: Notice(kind: .error, text: error), app: app, dismiss: { app.recording.dismissError() })
                    .padding(.horizontal, 14).padding(.bottom, 12)
            }
            if let problem = app.configProblem {
                NoticeBanner(notice: Notice(kind: .error, text: problem), app: app, dismiss: nil)
                    .padding(.horizontal, 14).padding(.bottom, 12)
            }
            Divider()
            ProfileSwitcher(app: app).padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            recentSessions
            Divider()
            ClipboardSection(model: app.clipboard).padding(14)
            Divider()
            footer.padding(.horizontal, 14).padding(.vertical, 10)
        }
        .frame(width: Self.width)
        .onAppear {
            app.reloadSessions()
            app.clipboard.refresh()
        }
        .onDisappear { app.rowRequest = nil }
    }

    private var recentSessions: some View {
        VStack(alignment: .leading, spacing: 2) {
            SectionTitle("Recent")
            if app.sessions.isEmpty {
                Text("No sessions in this profile yet. Start a recording, or save a thread from the clipboard.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
            } else {
                ForEach(app.sessions) { row in
                    SessionRowView(row: row, app: app)
                    if row.id != app.sessions.last?.id { Divider().padding(.leading, 28) }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var footer: some View {
        HStack {
            Button {
                openWindow(id: SettingsView.windowID)
                NSApplication.shared.activate()
            } label: {
                Label("Settings…", systemImage: "gearshape")
            }
            .keyboardShortcut(",", modifiers: .command)
            Spacer()
            Button("Quit Observer", action: onQuit)
                .keyboardShortcut("q", modifiers: .command)
        }
        .buttonStyle(.borderless)
    }
}

/// A small uppercase section title.
struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .tracking(0.6)
    }
}

/// The active profile, with a menu to switch it (disabled while recording).
struct ProfileSwitcher: View {
    let app: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "brain").foregroundStyle(.secondary)
            Text("Profile").foregroundStyle(.secondary)
            Spacer()
            Menu {
                ForEach(app.config.profiles, id: \.id) { profile in
                    Button {
                        app.switchProfile(to: profile.id)
                    } label: {
                        if profile.id == app.config.activeProfileID {
                            Label(profile.name, systemImage: "checkmark")
                        } else {
                            Text(profile.name)
                        }
                    }
                }
            } label: {
                Text(app.activeProfile?.name ?? app.config.activeProfileID.rawValue)
            }
            .fixedSize()
            .disabled(!app.canSwitchProfile || app.config.profiles.count < 2)
            .help(app.canSwitchProfile ? "Sessions and brains are kept separate per profile" : "Stop the recording to switch profiles")
        }
        .font(.callout)
    }
}

/// A dismissible message with an optional action.
struct NoticeBanner: View {
    let notice: Notice
    let app: AppModel
    var dismiss: (() -> Void)?

    init(notice: Notice, app: AppModel, dismiss: (() -> Void)? = nil) {
        self.notice = notice
        self.app = app
        self.dismiss = dismiss ?? { app.dismissNotice() }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 6) {
                Text(notice.text).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if let action = notice.action {
                    Button("Open Privacy Settings") { app.perform(action) }
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Dismiss")
            }
        }
        .padding(10)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private var symbol: String {
        switch notice.kind {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch notice.kind {
        case .info: .accentColor
        case .warning: .orange
        case .error: .red
        }
    }
}

/// Shown when a recording could not start because the microphone is denied.
struct MicrophoneDeniedBanner: View {
    let app: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Microphone access is off", systemImage: "mic.slash.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
            Text("Observer needs the microphone to record your side of the meeting. Allow it in System Settings › Privacy & Security › Microphone, or record only the system audio.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open Privacy Settings") { app.services.system.openMicrophonePrivacySettings() }
                Button("Record Without Mic") { Task { await app.recording.start(withoutMicrophone: true) } }
                Spacer()
                Button("Dismiss") { app.recording.dismissMicrophoneProblem() }.buttonStyle(.borderless)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// "Save clipboard as thread", and "Save Image…" when the clipboard holds an
/// image. Text alone looks as it always did; an image alone replaces the text
/// row; with both, each has its row.
struct ClipboardSection: View {
    @Bindable var model: ClipboardModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle("Clipboard")
                Spacer()
                Text(model.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if model.hasText || !model.hasImage {
                HStack(spacing: 8) {
                    TextField("Thread title (optional)", text: $model.title)
                        .textFieldStyle(.roundedBorder)
                    Button("Save as Thread") { model.save() }
                        .disabled(!model.hasText)
                }
            }
            if model.hasImage {
                HStack(spacing: 8) {
                    Label(model.imageLine, systemImage: "photo")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button("Save Image…") {
                        // The dialog is a window of its own, so it stays when the panel
                        // closes; the image is read only now, after the click.
                        openWindow(id: ImageCaptureView.windowID)
                        NSApplication.shared.activate()
                        Task { @MainActor in model.startImageCapture() }
                    }
                    .help("Preview the image, add a title and a note, and save it as a thread")
                }
            }
            if let message = model.message {
                Hint(
                    symbol: model.failed ? "exclamationmark.circle" : "checkmark.circle", text: message,
                    color: model.failed ? .red : .secondary)
            }
        }
    }
}

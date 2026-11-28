import ObserverCore
import SwiftUI

/// The Settings window: a sidebar of sections and the selected section's form.
public struct SettingsView: View {
    public static let windowID = "settings"
    @Bindable var model: SettingsModel

    public init(model: SettingsModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                ScrollView {
                    Group {
                        switch model.section {
                        case .general: GeneralSettings(model: model)
                        case .profiles: ProfilesSettings(model: model)
                        case .endpoints: EndpointsSettings(model: model)
                        case .health: HealthSettings(model: model)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                }
                if model.error != nil || model.message != nil { statusBar }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minWidth: 720, minHeight: 520)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(SettingsModel.Section.allCases) { section in
                Button {
                    model.section = section
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: section.symbolName).frame(width: 20)
                        Text(section.rawValue)
                    }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            model.section == section ? Color.accentColor.opacity(0.18) : .clear,
                            in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(10)
        .frame(width: 170)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var statusBar: some View {
        HStack {
            if let error = model.error {
                Hint(symbol: "exclamationmark.circle.fill", text: error, color: .red)
            } else if let message = model.message {
                Hint(symbol: "checkmark.circle.fill", text: message, color: .green)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

/// A titled group of settings rows.
struct SettingsGroup<Content: View>: View {
    let title: String
    var footnote: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 12) { content }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
            if let footnote {
                Text(footnote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A label on the left and a control on the right.
struct SettingsRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).frame(width: 130, alignment: .trailing).foregroundStyle(.secondary)
            content
        }
    }
}

struct DraftButtons: View {
    let model: SettingsModel

    var body: some View {
        HStack {
            Spacer()
            Button("Revert") { model.revert() }.disabled(!model.hasChanges)
            Button("Save") { model.saveDraft() }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.hasChanges)
        }
    }
}

struct GeneralSettings: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup(
                title: "You",
                footnote: "Your microphone track is labelled with this name in transcripts, summaries and gbrain pages."
            ) {
                HStack(spacing: 8) {
                    Text("Display name")
                    TextField("Minä", text: $model.displayName)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 240)
                        .onSubmit { model.saveDisplayName() }
                    Button("Save") { model.saveDisplayName() }.disabled(!model.displayNameChanged)
                }
            }
            SettingsGroup(
                title: "Speakers",
                footnote: "Diarization runs on this Mac. It tells the other participants apart (Puhuja 1, Puhuja 2, …) so you can name them; when off, everyone on the system audio is labelled \"Muut\". A speaker is named automatically when their voice is at least this similar to a saved voice print: lower recognises more often but mistakes more voices for each other. The default is \(SettingsModel.percentText(DiarizationConfig.defaultMatchThreshold)), and a change applies to meetings processed from now on."
            ) {
                Toggle(
                    "Tell other speakers apart (speaker diarization)",
                    isOn: Binding(get: { model.app.config.diarization.enabled }, set: { model.setDiarization($0) }))
                HStack(spacing: 8) {
                    Text("Recognise a voice from")
                    Picker(
                        "Recognise a voice from",
                        selection: Binding(
                            get: { model.app.config.diarization.matchThreshold }, set: { model.setMatchThreshold($0) })
                    ) {
                        ForEach(model.matchThresholdChoices, id: \.self) { threshold in
                            Text(SettingsModel.percentText(threshold) + " similarity").tag(threshold)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(!model.app.config.diarization.enabled)
                }
            }
            SettingsGroup(
                title: "Transcript review",
                footnote: "After transcription the chat model fixes misheard terms and asks about the ones it cannot settle. A meeting with open questions waits this long for your answers in its review chat, then is summarised and sent to gbrain anyway; answers given later still update the page."
            ) {
                Toggle(
                    "Review meeting transcripts before summarising",
                    isOn: Binding(get: { model.app.config.review.enabled }, set: { model.setReview($0) }))
                HStack(spacing: 8) {
                    Text("Wait for answers")
                    Picker(
                        "Wait for answers",
                        selection: Binding(
                            get: { model.app.config.review.autoIngestHours }, set: { model.setAutoIngestHours($0) })
                    ) {
                        ForEach(model.autoIngestChoices, id: \.self) { hours in
                            Text(SettingsModel.waitText(hours)).tag(hours)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(!model.app.config.review.enabled)
                }
            }
            SettingsGroup(
                title: "System",
                footnote: "Both are off until you switch them on; macOS asks for notification permission at that moment."
            ) {
                Toggle(
                    "Launch Observer at login",
                    isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Toggle(
                    "Notify when processing finishes",
                    isOn: Binding(
                        get: { model.app.preferences.notifyWhenProcessed },
                        set: { value in Task { await model.setNotify(value) } }))
            }
        }
    }
}

struct ProfilesSettings: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Label {
                Text("Profiles are isolated. Each profile has its own sessions, voice prints and gbrain server credential, and Observer never reads or writes another profile's data while working in one. Removing a profile keeps its files on disk.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "lock.shield").foregroundStyle(Color.accentColor)
            }
            .font(.callout)
            ForEach(model.app.config.profiles, id: \.id) { profile in
                ProfileCard(profile: profile, model: model)
            }
            AddProfileForm(model: model)
        }
    }
}

struct ProfileCard: View {
    let profile: Profile
    @Bindable var model: SettingsModel

    private var isActive: Bool { profile.id == model.app.config.activeProfileID }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(profile.name).font(.headline)
                Text(profile.id.rawValue).font(.caption.monospaced()).foregroundStyle(.secondary)
                if isActive {
                    Text("Active").font(.caption2.weight(.semibold)).foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                Spacer()
                if !isActive {
                    Button("Make Active") { model.makeActive(profile.id) }.disabled(!model.app.canSwitchProfile)
                    Button("Remove", role: .destructive) { model.removeProfile(profile.id) }
                }
            }
            SettingsRow(label: "gbrain server") {
                PlainTextField(prompt: "http://127.0.0.1:7433", text: connection(\.url))
            }
            SettingsRow(label: "Credentials file") {
                PlainTextField(prompt: "file from gbrain mcp grant --credentials-out", text: connection(\.credentialsFile))
            }
            SettingsRow(label: "Connection") {
                VStack(alignment: .leading, spacing: 8) {
                    ConnectionStatusView(profile: profile, state: model.connections[profile.id])
                    HStack(spacing: 8) {
                        Button(model.connections[profile.id] == .checking ? "Checking…" : "Check Connection") {
                            Task { await model.checkConnection(profile.id) }
                        }
                        .disabled(!profile.isConnected || model.connections[profile.id] == .checking)
                        if model.connectionChanged(profile) {
                            Button("Save Connection") { Task { await model.saveConnection(profile.id) } }
                                .keyboardShortcut(.defaultAction)
                        }
                    }
                }
            }
            SettingsRow(label: "Rename") {
                HStack {
                    TextField(profile.name, text: rename).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                        .onSubmit { model.renameProfile(profile.id) }
                    Button("Rename") { model.renameProfile(profile.id) }
                        .disabled((model.renames[profile.id] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(14)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }

    private var rename: Binding<String> {
        Binding(get: { model.renames[profile.id] ?? "" }, set: { model.renames[profile.id] = $0 })
    }

    private func connection(_ field: WritableKeyPath<SettingsModel.ConnectionDraft, String>) -> Binding<String> {
        Binding(
            get: { model.connectionDraft(profile)[keyPath: field] },
            set: { value in
                var draft = model.connectionDraft(profile)
                draft[keyPath: field] = value
                model.connectionDrafts[profile.id] = draft
            })
    }
}

/// A rounded text field whose placeholder is shown verbatim (a URL in a
/// localized placeholder would be rendered as a link).
struct PlainTextField: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        TextField(text: $text, prompt: Text(verbatim: prompt)) { Text(verbatim: prompt) }
            .textFieldStyle(.roundedBorder)
    }
}

/// A profile's gbrain connection: not connected, not checked yet, checking, or the last check's result.
struct ConnectionStatusView: View {
    let profile: Profile
    let state: SettingsModel.ConnectionState?

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .font(.callout)
    }

    private var check: BrainConnectionCheck? {
        if case .checked(let check)? = state { return check }
        return nil
    }

    private var text: String {
        guard profile.isConnected else { return "Not connected: pages are kept on this Mac until you connect a server" }
        if state == .checking { return "Checking…" }
        guard let check else { return "Not checked yet" }
        return check.summary
    }

    private var symbol: String {
        guard profile.isConnected else { return "bolt.horizontal.circle" }
        switch check?.outcome {
        case .connected?: return "checkmark.circle.fill"
        case .limited?, .failed?: return "xmark.circle.fill"
        case .notConfigured?, nil: return "circle.dotted"
        }
    }

    private var color: Color {
        guard profile.isConnected else { return .orange }
        switch check?.outcome {
        case .connected?: return .green
        case .limited?, .failed?: return .red
        case .notConfigured?, nil: return .secondary
        }
    }
}

struct AddProfileForm: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsGroup(
            title: "Add a profile",
            footnote: "Create the credential on the brain's host with gbrain mcp grant (see the README). A profile without a server still records and summarises; its pages are sent once you connect it."
        ) {
            SettingsRow(label: "Name") {
                TextField("Työ", text: $model.newProfile.name).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
            }
            SettingsRow(label: "Id") {
                TextField(model.newProfile.resolvedID.isEmpty ? "derived from the name" : model.newProfile.resolvedID, text: $model.newProfile.id)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
            }
            SettingsRow(label: "gbrain server") {
                PlainTextField(prompt: "optional, e.g. http://127.0.0.1:7433", text: $model.newProfile.gbrainURL)
            }
            SettingsRow(label: "Credentials file") {
                PlainTextField(prompt: "file from gbrain mcp grant --credentials-out", text: $model.newProfile.credentialsFile)
            }
            HStack {
                Spacer()
                Button("Add Profile") { model.addProfile() }
                    .disabled(model.newProfile.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}

struct EndpointsSettings: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup(
                title: "Summaries (LLM)",
                footnote: "An OpenAI-compatible chat endpoint. Observer reads the key from the key file each time it calls the endpoint; the key itself is never shown or stored."
            ) {
                field("Base URL", text: $model.draft.llmBaseURL, prompt: LLMConfig.defaultBaseURL)
                field("Model", text: $model.draft.llmModel, prompt: LLMConfig.defaultModel)
                field("Key file", text: $model.draft.llmKeyFile, prompt: LLMConfig.defaultAPIKeyFile)
            }
            SettingsGroup(
                title: "Speech to text",
                footnote: "An OpenAI-compatible transcription endpoint that understands Finnish. A key file is optional."
            ) {
                field("Base URL", text: $model.draft.sttBaseURL, prompt: STTConfig.defaultBaseURL)
                field("Model", text: $model.draft.sttModel, prompt: STTConfig.defaultModel)
                field("Key file", text: $model.draft.sttKeyFile, prompt: "none")
            }
            DraftButtons(model: model)
        }
    }

    private func field(_ label: String, text: Binding<String>, prompt: String) -> some View {
        SettingsRow(label: label) {
            TextField(prompt, text: text).textFieldStyle(.roundedBorder)
        }
    }
}

struct HealthSettings: View {
    let model: SettingsModel

    private var health: HealthModel { model.health }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Health").font(.headline)
                    Text(statusLine).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(health.isRunning ? "Checking…" : "Run Checks") { Task { await model.runHealthChecks() } }
                    .disabled(health.isRunning)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(health.checks) { check in
                    HealthRow(check: check)
                    if check.id != health.checks.last?.id { Divider().padding(.leading, 34) }
                }
            }
            .padding(.horizontal, 14)
            .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        }
        .task {
            if health.checks.isEmpty { await model.runHealthChecks() }
        }
    }

    private var statusLine: String {
        if health.isRunning { return "Checking the endpoints, gbrain servers and permissions…" }
        guard let date = health.lastRun else { return "Not checked yet" }
        let failures = health.failures
        return (failures == 0 ? "All checks passed" : "\(failures) problem\(failures == 1 ? "" : "s") found")
            + " · checked \(Formatting.time(date))"
    }
}

struct HealthRow: View {
    let check: HealthCheck

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(check.title).font(.body.weight(.medium))
                Text(check.detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 9)
    }

    private var symbol: String {
        switch check.status {
        case .running: "circle.dotted"
        case .ok: "checkmark.circle.fill"
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failed: "xmark.circle.fill"
        }
    }

    private var color: Color {
        switch check.status {
        case .running: .secondary
        case .ok: .green
        case .info: .accentColor
        case .warning: .orange
        case .failed: .red
        }
    }
}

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
                footnote: "Your microphone track is labelled with this name in transcripts, summaries and the pages sent to the memory engine."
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
                footnote: "After transcription the chat model fixes misheard terms and asks about the ones it cannot settle. A meeting with open questions waits this long for your answers in its review chat, then is summarised and sent to its profile's memory engine anyway; answers given later still update the page."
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
                Text("Profiles are isolated. Each profile has its own sessions, voice prints and \(model.engineNames) connection, and Observer never reads or writes another profile's data while working in one. Removing a profile keeps its files on disk.")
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
            if engines.all.count > 1 || engine == nil {
                SettingsRow(label: "Memory engine") {
                    EnginePicker(engines: engines, selection: engineChoice)
                }
            }
            if let engine {
                ForEach(engine.settings, id: \.key) { setting in
                    SettingsRow(label: setting.label) {
                        PlainTextField(prompt: setting.placeholder, text: connection(setting.key))
                    }
                }
            }
            SettingsRow(label: "Connection") {
                VStack(alignment: .leading, spacing: 8) {
                    ConnectionStatusView(
                        isConnected: engines.isConnected(profile), notConnected: notConnectedText,
                        state: model.connections[profile.id])
                    HStack(spacing: 8) {
                        Button(model.connections[profile.id] == .checking ? "Checking…" : "Check Connection") {
                            Task { await model.checkConnection(profile.id) }
                        }
                        .disabled(!engines.isConnected(profile) || model.connections[profile.id] == .checking)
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

    private var engines: BrainEngines { model.app.engines }

    /// The engine chosen in the form (the saved one until another is picked); nil when this build does not include it.
    private var engine: (any BrainEngine)? { engines.engine(kind: model.connectionDraft(profile).kind) }

    private var notConnectedText: String {
        guard let saved = engines.engine(for: profile) else { return engines.unknownEngineMessage(profile) }
        return "Not connected: pages are kept on this Mac until you connect it to \(saved.name)"
    }

    private var engineChoice: Binding<String> {
        Binding(
            get: { model.connectionDraft(profile).kind },
            set: { kind in
                var draft = model.connectionDraft(profile)
                draft.choose(kind)
                model.connectionDrafts[profile.id] = draft
            })
    }

    private func connection(_ key: String) -> Binding<String> {
        Binding(
            get: { model.connectionDraft(profile)[key] },
            set: { value in
                var draft = model.connectionDraft(profile)
                draft[key] = value
                model.connectionDrafts[profile.id] = draft
            })
    }
}

/// A menu of the registered memory engines; a kind this build does not include is listed as such.
struct EnginePicker: View {
    let engines: BrainEngines
    @Binding var selection: String

    var body: some View {
        Picker("Memory engine", selection: $selection) {
            ForEach(engines.all.map(\.kind), id: \.self) { kind in
                Text(verbatim: engines.engine(kind: kind)?.name ?? kind).tag(kind)
            }
            if engines.engine(kind: selection) == nil {
                Text(verbatim: "\(selection) (not in this build)").tag(selection)
            }
        }
        .labelsHidden()
        .fixedSize()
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

/// A profile's memory engine connection: not connected, not checked yet, checking, or the last check's result.
struct ConnectionStatusView: View {
    /// Whether the saved connection is complete (``BrainEngines/isConnected(_:)``).
    let isConnected: Bool
    /// What to say when it is not.
    let notConnected: String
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
        guard isConnected else { return notConnected }
        if state == .checking { return "Checking…" }
        guard let check else { return "Not checked yet" }
        return check.summary
    }

    private var symbol: String {
        guard isConnected else { return "bolt.horizontal.circle" }
        switch check?.outcome {
        case .connected?: return "checkmark.circle.fill"
        case .limited?, .failed?: return "xmark.circle.fill"
        case .notConfigured?, nil: return "circle.dotted"
        }
    }

    private var color: Color {
        guard isConnected else { return .orange }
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
        SettingsGroup(title: "Add a profile", footnote: footnote) {
            SettingsRow(label: "Name") {
                TextField("Työ", text: $model.newProfile.name).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
            }
            SettingsRow(label: "Id") {
                TextField(model.newProfile.resolvedID.isEmpty ? "derived from the name" : model.newProfile.resolvedID, text: $model.newProfile.id)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
            }
            if model.app.engines.all.count > 1 {
                SettingsRow(label: "Memory engine") {
                    EnginePicker(engines: model.app.engines, selection: engineChoice)
                }
            }
            ForEach(Array((engine?.settings ?? []).enumerated()), id: \.element.key) { index, setting in
                SettingsRow(label: setting.label) {
                    // The first field says that the connection can wait.
                    PlainTextField(
                        prompt: index == 0 && !setting.isFilePath ? "optional, e.g. \(setting.placeholder)" : setting.placeholder,
                        text: value(setting.key))
                }
            }
            HStack {
                Spacer()
                Button("Add Profile") { model.addProfile() }
                    .disabled(model.newProfile.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private var engine: (any BrainEngine)? { model.newProfileEngine }

    /// The engine's help texts, then what happens without a connection.
    private var footnote: String {
        let help = (engine?.settings ?? []).compactMap(\.help)
        return (help + ["A profile without a connection still records and summarises; its pages are sent once you connect it."])
            .joined(separator: " ")
    }

    private var engineChoice: Binding<String> {
        Binding(
            get: { engine?.kind ?? model.app.engines.defaultKind },
            set: { kind in
                guard kind != model.newProfile.engine else { return }
                model.newProfile.engine = kind
                model.newProfile.settings = [:]
            })
    }

    private func value(_ key: String) -> Binding<String> {
        Binding(get: { model.newProfile.settings[key] ?? "" }, set: { model.newProfile.settings[key] = $0 })
    }
}

struct EndpointsSettings: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            ProviderSettings(title: "Summaries (LLM)", role: .chat, model: model)
            ProviderSettings(title: "Speech to text", role: .speech, model: model)
            DraftButtons(model: model)
        }
    }
}

/// One role's provider and its settings, as the provider describes them: a
/// menu of the providers (once there is more than one, or the configured one
/// is not in this build), then a field per setting, with the settings' help as
/// the footnote. The model's field also offers the models the provider lists
/// with the settings typed, asked again shortly after they change.
struct ProviderSettings: View {
    let title: String
    let role: ProviderRole
    @Bindable var model: SettingsModel

    private var registry: ProviderRegistry { model.app.providers.registry(role) }
    private var draft: SettingsModel.ConnectionDraft { model.draft[role] }

    var body: some View {
        SettingsGroup(title: title, footnote: footnote) {
            if registry.all.count > 1 || provider == nil {
                SettingsRow(label: "Provider") {
                    Picker("Provider", selection: kind) {
                        ForEach(registry.all.map(\.kind), id: \.self) { kind in
                            Text(verbatim: registry.provider(kind: kind)?.name ?? kind).tag(kind)
                        }
                        if provider == nil {
                            Text(verbatim: "\(draft.kind) (not in this build)").tag(draft.kind)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            ForEach(provider?.settings ?? [], id: \.key) { setting in
                SettingsRow(label: setting.label) {
                    if setting.isModel {
                        ModelField(prompt: setting.placeholder, text: value(setting.key), list: model.modelLists[role]) {
                            Task { await model.discoverModels(role) }
                        }
                    } else {
                        PlainTextField(prompt: setting.placeholder, text: value(setting.key))
                    }
                }
            }
        }
        .task(id: discoveryID) {
            guard discoveryID != nil else { return }
            // Waits for typing to pause; a change meanwhile cancels this task.
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await model.discoverModels(role)
        }
    }

    private var provider: (any InferenceProvider)? { registry.provider(kind: draft.kind) }

    /// What the model list depends on: the provider and its settings other
    /// than the model. Nil when the provider has no model setting.
    private var discoveryID: [String: String]? {
        guard let provider, provider.settings.contains(where: \.isModel) else { return nil }
        let modelKeys = Set(provider.settings.filter(\.isModel).map(\.key))
        return draft.settings.filter { !modelKeys.contains($0.key) }.merging(["": draft.kind]) { $1 }
    }

    private var footnote: String? {
        guard provider != nil else { return registry.unknownMessage(ProviderConnection(kind: draft.kind)) }
        let help = (provider?.settings ?? []).compactMap(\.help)
        return help.isEmpty ? nil : help.joined(separator: " ")
    }

    private var kind: Binding<String> {
        Binding(get: { draft.kind }, set: { model.draft[role].choose($0) })
    }

    private func value(_ key: String) -> Binding<String> {
        Binding(get: { draft[key] }, set: { model.draft[role][key] = $0 })
    }
}

/// The model's field: the name typed, a menu of the models the provider
/// lists, and a line on what the list says about the name.
struct ModelField: View {
    let prompt: String
    @Binding var text: String
    let list: SettingsModel.ModelList?
    let refresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                PlainTextField(prompt: prompt, text: $text)
                Menu {
                    if case .loaded(let models) = list, !models.isEmpty {
                        ForEach(models, id: \.self) { name in
                            Button {
                                text = name
                            } label: {
                                if name == text { Label(name, systemImage: "checkmark") } else { Text(verbatim: name) }
                            }
                        }
                        Divider()
                    }
                    Button("Refresh List", action: refresh)
                } label: {
                    Image(systemName: "list.bullet")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Choose a model the endpoint lists")
                .accessibilityLabel("Models")
            }
            if let status {
                Text(verbatim: status.text).font(.caption).foregroundStyle(status.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var status: (text: String, color: Color)? {
        switch list {
        case .loading?:
            return ("Looking for models…", .secondary)
        case .loaded(let models)?:
            if models.isEmpty { return ("The endpoint lists no models.", .secondary) }
            if !text.isEmpty, !models.contains(text) {
                return ("The endpoint does not list this model; it may still accept it.", .orange)
            }
            return ("\(models.count) model\(models.count == 1 ? "" : "s") at the endpoint.", .secondary)
        case .failed(let message)?:
            return ("Could not list the models: \(message)", .orange)
        case .unavailable?, nil:
            return nil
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
        if health.isRunning { return "Checking the endpoints, \(model.engineNames) connections and permissions…" }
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

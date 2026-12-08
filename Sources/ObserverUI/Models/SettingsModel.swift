import Foundation
import ObserverCore
import Observation

/// The Settings window's editable state. Text settings are edited in a draft
/// and saved together; profile actions and toggles take effect at once.
/// Every change goes through ``AppModel/save(_:)``, which validates it first.
@MainActor
@Observable
public final class SettingsModel {
    public enum Section: String, CaseIterable, Identifiable, Sendable {
        case general = "General"
        case profiles = "Profiles"
        case endpoints = "Endpoints"
        case health = "Health"
        public var id: String { rawValue }

        public var symbolName: String {
            switch self {
            case .general: "gearshape"
            case .profiles: "person.2"
            case .endpoints: "network"
            case .health: "stethoscope"
            }
        }
    }

    /// The provider settings being edited: the chat model's (`llm`) and speech-to-text's (`stt`).
    public struct Draft: Equatable, Sendable {
        /// The chat provider and its settings.
        public var llm: ConnectionDraft
        /// The speech-to-text provider and its settings.
        public var stt: ConnectionDraft

        init(_ config: ObserverConfig) {
            llm = ConnectionDraft(config.llm)
            stt = ConnectionDraft(config.stt)
        }

        /// The draft for a role.
        public subscript(role: ProviderRole) -> ConnectionDraft {
            get { role == .chat ? llm : stt }
            set { if role == .chat { llm = newValue } else { stt = newValue } }
        }

        /// Sets each role's provider and every one of its settings (an empty
        /// one clears it), checked by the provider. A provider this build does
        /// not include is left as it is, with its settings.
        func apply(to config: inout ObserverConfig, providers: InferenceProviders) throws {
            for role in [ProviderRole.chat, .speech] {
                let draft = self[role]
                guard let provider = providers.registry(role).provider(kind: draft.kind) else { continue }
                try config.set(key: "\(role.configKey).\(ProviderRegistry.providerKey)", value: provider.kind, providers: providers)
                for setting in provider.settings {
                    try config.set(key: "\(role.configKey).\(setting.key)", value: draft[setting.key], providers: providers)
                }
            }
        }
    }

    /// A profile being added.
    public struct NewProfile: Equatable, Sendable {
        public var name = ""
        /// Leave empty to derive it from the name.
        public var id = ""
        /// The memory engine's kind; empty means the default engine.
        public var engine = ""
        /// The engine's settings by key; they may stay empty (the profile is then not connected).
        public var settings: [String: String] = [:]
        public init() {}

        /// The id the profile gets: the typed id, or one made from the name.
        public var resolvedID: String {
            let typed = id.trimmingCharacters(in: .whitespaces)
            if !typed.isEmpty { return typed }
            return PageRenderer.slugify(name, maxLength: 40)
        }
    }

    public var section: Section = .general
    public var draft: Draft
    /// The display name being typed.
    public var displayName: String
    public var newProfile = NewProfile()
    /// Renames being typed, by profile.
    public var renames: [ProfileID: String] = [:]

    /// A connection being edited: a profile's memory engine, or the chat or
    /// speech-to-text provider, and its settings.
    public struct ConnectionDraft: Equatable, Sendable {
        /// The engine's or provider's kind.
        public var kind: String
        /// The typed settings by key; an empty value has no entry.
        public private(set) var settings: [String: String]

        public init(kind: String, settings: [String: String] = [:]) {
            self.kind = kind
            self.settings = settings.filter { !$0.value.isEmpty }
        }

        init(_ profile: Profile) {
            self.init(kind: profile.brain.kind, settings: profile.brain.settings)
        }

        init(_ connection: ProviderConnection) {
            self.init(kind: connection.kind, settings: connection.settings)
        }

        /// The value typed for a setting; "" when none.
        public subscript(key: String) -> String {
            get { settings[key] ?? "" }
            set { settings[key] = newValue.isEmpty ? nil : newValue }
        }

        /// Switches to another engine or provider, which starts with no settings.
        public mutating func choose(_ kind: String) {
            guard kind != self.kind else { return }
            self.kind = kind
            settings = [:]
        }
    }

    /// What the Settings window knows of the models a provider offers.
    public enum ModelList: Equatable, Sendable {
        case loading
        /// The models the provider listed, sorted.
        case loaded([String])
        /// The provider cannot list its models.
        case unavailable
        /// Asking failed; the message says why.
        case failed(String)
    }

    /// The connection status shown on a profile card.
    public enum ConnectionState: Equatable, Sendable {
        case checking
        case checked(BrainConnectionCheck)
    }

    /// Connection edits being typed, by profile (absent = the saved values).
    public var connectionDrafts: [ProfileID: ConnectionDraft] = [:]
    /// The last connection check per profile.
    public private(set) var connections: [ProfileID: ConnectionState] = [:]
    /// The models each role's provider offers with the settings being typed (absent = not asked yet).
    public private(set) var modelLists: [ProviderRole: ModelList] = [:]
    public private(set) var error: String?
    public private(set) var message: String?
    public private(set) var launchAtLogin: Bool

    public let app: AppModel
    public let health: HealthModel

    public init(app: AppModel) {
        self.app = app
        draft = Draft(app.config)
        displayName = app.config.userDisplayName
        health = HealthModel(checker: app.services.health)
        launchAtLogin = app.services.loginItem.isEnabled
    }

    public var hasChanges: Bool { draft != Draft(app.config) }

    /// Re-reads the configuration (discarding unsaved edits).
    public func revert() {
        draft = Draft(app.config)
        displayName = app.config.userDisplayName
        error = nil
    }

    public func saveDraft() {
        commit("Saved") { try self.draft.apply(to: &$0, providers: self.app.providers) }
        if error == nil { draft = Draft(app.config) }
    }

    public var displayNameChanged: Bool {
        displayName.trimmingCharacters(in: .whitespacesAndNewlines) != app.config.userDisplayName
    }

    public func saveDisplayName() {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        commit("Display name saved; it applies to sessions processed from now on") {
            try $0.set(key: "userDisplayName", value: name)
        }
        if error == nil { displayName = app.config.userDisplayName }
    }

    /// Switches speaker diarization on or off (takes effect for the next session processed).
    public func setDiarization(_ enabled: Bool) {
        commit(enabled ? "Speaker diarization is on" : "Speaker diarization is off") { $0.diarization.enabled = enabled }
    }

    /// Sets the similarity from which a speaker is named after a voice print (for meetings processed from now on).
    public func setMatchThreshold(_ threshold: Double) {
        commit("Speakers are recognised from \(Self.percentText(threshold)) similarity") {
            try $0.set(key: "diarization.matchThreshold", value: String(threshold))
        }
    }

    /// The choices offered for ``DiarizationConfig/matchThreshold``, with the current value when it is another.
    public var matchThresholdChoices: [Double] {
        let choices: [Double] = [0.6, 0.65, 0.7, 0.75, 0.8, 0.85, 0.9]
        let current = app.config.diarization.matchThreshold
        return choices.contains(current) ? choices : (choices + [current]).sorted()
    }

    /// "75 %", "72.5 %".
    public static func percentText(_ fraction: Double) -> String {
        String(format: "%g %%", (fraction * 1000).rounded() / 10)
    }

    /// Switches the transcript review on or off (for meetings processed from now on).
    public func setReview(_ enabled: Bool) {
        commit(enabled ? "The transcript review is on" : "The transcript review is off") { $0.review.enabled = enabled }
    }

    /// The choices offered for ``ReviewConfig/autoIngestHours``, with the current value when it is another.
    public var autoIngestChoices: [Double] {
        let choices: [Double] = [0, 1, 2, 4, 8, 12, 24, 48]
        let current = app.config.review.autoIngestHours
        return choices.contains(current) ? choices : (choices + [current]).sorted()
    }

    /// "Do not wait", "1 hour", "8 hours", "1.5 hours".
    public static func waitText(_ hours: Double) -> String {
        if hours <= 0 { return "Do not wait" }
        let number = hours == hours.rounded() ? String(Int(hours)) : String(format: "%g", hours)
        return "\(number) hour\(hours == 1 ? "" : "s")"
    }

    /// How long a meeting with open questions waits for the answers (0 = it does not wait).
    /// Meetings already waiting go on at once when it is set to 0.
    public func setAutoIngestHours(_ hours: Double) {
        guard hours != app.config.review.autoIngestHours else { return }
        commit(
            hours <= 0
                ? "Meetings no longer wait for answers; questions stay answerable"
                : "Meetings with open questions wait \(Self.waitText(hours).lowercased()) for your answers"
        ) { try $0.review.set(key: "autoIngestHours", value: String(hours)) }
    }

    public func addProfile() {
        let name = newProfile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return fail("Give the profile a name") }
        let id: ProfileID
        do {
            id = try ProfileID(newProfile.resolvedID)
        } catch {
            return fail("The id may contain only a-z, 0-9 and '-' (1-64 characters)")
        }
        let engines = app.engines
        guard let engine = engines.engine(kind: newProfile.engine.isEmpty ? engines.defaultKind : newProfile.engine)
        else { return fail("Choose a memory engine") }
        let values = engine.settings.map { ($0.key, (newProfile.settings[$0.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) }
        let unconnected = values.allSatisfy { $0.1.isEmpty }
        commit(unconnected ? "Added profile \(name); connect it to \(engine.name) later" : "Added profile \(name)") {
            config in
            try config.addProfile(id: id, name: name, paths: self.app.paths, engines: engines) { profile in
                try profile.set(key: "engine", value: engine.kind, engines: engines)
                for (key, value) in values { try profile.set(key: key, value: value, engines: engines) }
            }
        }
        if error == nil { newProfile = NewProfile() }
    }

    /// The engine a new profile gets: the chosen one, or the default.
    public var newProfileEngine: (any BrainEngine)? {
        app.engines.engine(kind: newProfile.engine.isEmpty ? app.engines.defaultKind : newProfile.engine)
    }

    /// The registered engines' names, for text about every profile ("gbrain").
    public var engineNames: String {
        let names = app.engines.all.map(\.name)
        return names.isEmpty ? "memory engine" : names.joined(separator: " and ")
    }

    /// The connection fields shown for a profile: what is being typed, or the saved values.
    public func connectionDraft(_ profile: Profile) -> ConnectionDraft {
        connectionDrafts[profile.id] ?? ConnectionDraft(profile)
    }

    /// True when the typed connection differs from the saved one.
    public func connectionChanged(_ profile: Profile) -> Bool {
        connectionDraft(profile) != ConnectionDraft(profile)
    }

    /// Saves a profile's engine and its settings (all empty disconnects it),
    /// then checks the connection. Sessions of the profile that were waiting
    /// for a connection are queued again.
    public func saveConnection(_ id: ProfileID) async {
        guard let profile = app.config.profile(id) else { return }
        let draft = connectionDraft(profile)
        let engines = app.engines
        guard let engine = engines.engine(kind: draft.kind) else { return fail(engines.unknownEngineMessage(profile)) }
        let unconnected = engine.settings.allSatisfy { draft[$0.key].trimmingCharacters(in: .whitespaces).isEmpty }
        commit(
            unconnected
                ? "Disconnected \(profile.name) from \(engine.name)" : "Saved the \(engine.name) connection of \(profile.name)"
        ) { config in
            guard let index = config.profiles.firstIndex(where: { $0.id == id }) else {
                throw ObserverError.notFound("no profile \(id)")
            }
            try config.profiles[index].set(key: "engine", value: engine.kind, engines: engines)
            for setting in engine.settings {
                try config.profiles[index].set(key: setting.key, value: draft[setting.key], engines: engines)
            }
        }
        guard error == nil else { return }
        connectionDrafts[id] = nil
        connections[id] = nil
        guard let saved = app.config.profile(id), engines.isConnected(saved) else { return }
        await checkConnection(id)
        if case .checked(let check)? = connections[id], check.outcome == .connected {
            let queued = app.retryBlockedIngestion(profile: id)
            if queued > 0 {
                message = "Connected; sending \(queued) waiting session\(queued == 1 ? "" : "s") to \(engine.name)"
            }
        }
    }

    /// Asks the role's provider which models it offers, with the settings
    /// being typed (saved or not). A call cancelled meanwhile (the settings
    /// changed again) leaves the list to the call that replaced it.
    public func discoverModels(_ role: ProviderRole) async {
        let draft = draft[role]
        let connection = ProviderConnection(kind: draft.kind, settings: draft.settings)
        modelLists[role] = .loading
        let list: ModelList
        do {
            list = try await app.providers.registry(role).models(for: connection, timeout: 5).map { .loaded($0) } ?? .unavailable
        } catch {
            list = .failed(ProcessingQueue.describe(error))
        }
        guard !Task.isCancelled else { return }
        modelLists[role] = list
    }

    /// Checks the saved connection of a profile (health and `whoami`).
    public func checkConnection(_ id: ProfileID) async {
        guard let profile = app.config.profile(id) else { return }
        connections[id] = .checking
        connections[id] = .checked(await health.checker.brainConnection(profile))
    }

    public func renameProfile(_ id: ProfileID) {
        guard let name = renames[id]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
        commit("Renamed") { config in
            guard let index = config.profiles.firstIndex(where: { $0.id == id }) else {
                throw ObserverError.notFound("no profile \(id)")
            }
            try config.profiles[index].set(key: "name", value: name, engines: self.app.engines)
        }
        if error == nil { renames[id] = nil }
    }

    /// Removes a profile from the configuration. Its sessions stay on disk; nothing changes in its memory engine.
    public func removeProfile(_ id: ProfileID) {
        commit("Removed profile \(id.rawValue); its files were kept") { try $0.removeProfile(id) }
    }

    public func makeActive(_ id: ProfileID) {
        guard app.canSwitchProfile else { return fail("Stop the recording before switching profiles") }
        app.switchProfile(to: id)
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try app.services.loginItem.setEnabled(enabled)
            error = nil
        } catch {
            fail("Could not change Launch at login: \(ProcessingQueue.describe(error))")
        }
        launchAtLogin = app.services.loginItem.isEnabled
    }

    public func setNotify(_ enabled: Bool) async {
        await app.setNotifyWhenProcessed(enabled)
    }

    public func runHealthChecks() async {
        await health.run(
            config: app.config, paths: app.paths, microphone: app.services.microphone.status,
            systemAudio: app.preferences.systemAudio, now: app.services.now())
    }

    private func commit(_ success: String, _ change: (inout ObserverConfig) throws -> Void) {
        var updated = app.config
        do {
            try change(&updated)
            try app.save(updated)
            error = nil
            message = success
        } catch {
            fail(ProcessingQueue.describe(error))
        }
    }

    private func fail(_ text: String) {
        error = text
        message = nil
    }
}

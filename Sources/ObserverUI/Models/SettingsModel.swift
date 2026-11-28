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

    /// The endpoint settings being edited.
    public struct Draft: Equatable, Sendable {
        public var llmBaseURL: String
        public var llmModel: String
        public var llmKeyFile: String
        public var sttBaseURL: String
        public var sttModel: String
        public var sttKeyFile: String

        init(_ config: ObserverConfig) {
            llmBaseURL = config.llm.baseURL
            llmModel = config.llm.model
            llmKeyFile = config.llm.apiKeyFile
            sttBaseURL = config.stt.baseURL
            sttModel = config.stt.model
            sttKeyFile = config.stt.apiKeyFile ?? ""
        }

        func apply(to config: inout ObserverConfig) throws {
            func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
            try config.set(key: "llm.baseURL", value: trimmed(llmBaseURL))
            try config.set(key: "llm.model", value: trimmed(llmModel))
            try config.set(key: "llm.apiKeyFile", value: trimmed(llmKeyFile))
            try config.set(key: "stt.baseURL", value: trimmed(sttBaseURL))
            try config.set(key: "stt.model", value: trimmed(sttModel))
            try config.set(key: "stt.apiKeyFile", value: trimmed(sttKeyFile))
            if trimmed(llmKeyFile).isEmpty { throw ObserverError.invalidValue("the LLM key file path must not be empty") }
        }
    }

    /// A profile being added.
    public struct NewProfile: Equatable, Sendable {
        public var name = ""
        /// Leave empty to derive it from the name.
        public var id = ""
        /// The gbrain server URL; may stay empty (the profile is then not connected).
        public var gbrainURL = ""
        /// The credentials file from `gbrain mcp grant --credentials-out`.
        public var credentialsFile = ""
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

    /// A profile's gbrain connection being edited.
    public struct ConnectionDraft: Equatable, Sendable {
        public var url: String
        public var credentialsFile: String

        public init(url: String = "", credentialsFile: String = "") {
            self.url = url
            self.credentialsFile = credentialsFile
        }

        init(_ profile: Profile) {
            url = profile.gbrainURL ?? ""
            credentialsFile = profile.gbrainCredentialsFile ?? ""
        }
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
        commit("Saved") { try self.draft.apply(to: &$0) }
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
        let url = newProfile.gbrainURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let file = newProfile.credentialsFile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.isEmpty == file.isEmpty else {
            return fail("Give both the gbrain server URL and the credentials file, or neither")
        }
        commit(url.isEmpty ? "Added profile \(name); connect it to a gbrain server later" : "Added profile \(name)") {
            config in
            try config.addProfile(id: id, name: name, paths: self.app.paths) { profile in
                try profile.set(key: "gbrainURL", value: url)
                try profile.set(key: "gbrainCredentials", value: file)
            }
        }
        if error == nil { newProfile = NewProfile() }
    }

    /// The connection fields shown for a profile: what is being typed, or the saved values.
    public func connectionDraft(_ profile: Profile) -> ConnectionDraft {
        connectionDrafts[profile.id] ?? ConnectionDraft(profile)
    }

    /// True when the typed connection differs from the saved one.
    public func connectionChanged(_ profile: Profile) -> Bool {
        connectionDraft(profile) != ConnectionDraft(profile)
    }

    /// Saves a profile's server URL and credentials file (both empty
    /// disconnects it), then checks the connection. Sessions of the profile
    /// that were waiting for a server are queued again.
    public func saveConnection(_ id: ProfileID) async {
        guard let profile = app.config.profile(id) else { return }
        let draft = connectionDraft(profile)
        let url = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let file = draft.credentialsFile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.isEmpty == file.isEmpty else {
            return fail("Give both the gbrain server URL and the credentials file, or neither")
        }
        commit(url.isEmpty ? "Disconnected \(profile.name) from gbrain" : "Saved the gbrain connection of \(profile.name)") {
            config in
            guard let index = config.profiles.firstIndex(where: { $0.id == id }) else {
                throw ObserverError.notFound("no profile \(id)")
            }
            try config.profiles[index].set(key: "gbrainURL", value: url)
            try config.profiles[index].set(key: "gbrainCredentials", value: file)
        }
        guard error == nil else { return }
        connectionDrafts[id] = nil
        connections[id] = nil
        guard !url.isEmpty else { return }
        await checkConnection(id)
        if case .checked(let check)? = connections[id], check.outcome == .connected {
            let queued = app.retryBlockedIngestion(profile: id)
            if queued > 0 {
                message = "Connected; sending \(queued) waiting session\(queued == 1 ? "" : "s") to gbrain"
            }
        }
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
            try config.profiles[index].set(key: "name", value: name)
        }
        if error == nil { renames[id] = nil }
    }

    /// Removes a profile from the configuration. Its sessions stay on disk; nothing changes on its gbrain server.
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

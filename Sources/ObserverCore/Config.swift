import Foundation

/// A profile: a name, the sessions and voice prints recorded under it, and the
/// memory engine its pages are written to (``brain``).
///
/// A profile is connected when its engine is part of this build and all the
/// engine's required settings are set (``BrainEngines/isConnected(_:)``); until
/// then its sessions are transcribed and summarised but not sent anywhere.
///
/// Configuration files from earlier versions decode: a profile with the old
/// `gbrainURL` and `gbrainCredentialsFile` keys (and no `brain`) is a gbrain
/// profile with those as its `url` and `credentialsFile` settings, and fields
/// that no longer exist (`gbrainHome`, `managed`, provider and embedding
/// settings, `factsBackstop`) are ignored. Saving writes only `brain`.
public struct Profile: Codable, Sendable, Equatable {
    public var id: ProfileID
    public var name: String
    /// The memory engine this profile writes to, and its settings.
    public var brain: BrainConnection

    /// A profile; by default on a ``BrainConnection/legacyKind`` engine with no settings (not connected).
    public init(id: ProfileID, name: String, brain: BrainConnection = BrainConnection()) {
        self.id = id
        self.name = name
        self.brain = brain
    }

    enum CodingKeys: String, CodingKey { case id, name, brain }
    /// The keys of the gbrain connection before profiles named their engine.
    enum LegacyKeys: String, CodingKey { case gbrainURL, gbrainCredentialsFile }
    /// The gbrain settings the legacy keys became.
    static let legacySettings: [(LegacyKeys, String)] = [(.gbrainURL, "url"), (.gbrainCredentialsFile, "credentialsFile")]

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(ProfileID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? id.rawValue
        if let brain = (try? container.decodeIfPresent(BrainConnection.self, forKey: .brain)) ?? nil {
            self.brain = brain
        } else {
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            var settings: [String: String] = [:]
            for (key, setting) in Self.legacySettings {
                settings[setting] = (try? legacy.decodeIfPresent(String.self, forKey: key)) ?? nil
            }
            brain = BrainConnection(kind: BrainConnection.legacyKind, settings: settings)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(brain, forKey: .brain)
    }

    /// The keys every profile has; its engine's settings come on top (``BrainEngines/settableKeys(for:)``).
    public static let settableKeys = ["name", "engine"]

    /// Sets a key from text (used by `observer profiles set` and Settings):
    /// `name`, `engine` (a registered kind; changing it clears the previous
    /// engine's settings), or one of the engine's settings by key or alias,
    /// checked and normalised by the engine. An empty setting value clears it;
    /// clearing a required one disconnects the profile.
    public mutating func set(key: String, value: String, engines: BrainEngines) throws {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch key {
        case "name": name = value.isEmpty ? id.rawValue : value
        case "engine":
            guard let engine = engines.engine(kind: value) else {
                throw ObserverError.invalidValue(
                    "unknown memory engine \(value); this build has: \(engines.all.map(\.kind).joined(separator: ", "))")
            }
            if engine.kind != brain.kind { brain = BrainConnection(kind: engine.kind) }
        default:
            guard let engine = engines.engine(for: self) else {
                throw ObserverError.invalidValue(engines.unknownEngineMessage(self))
            }
            guard let setting = engine.setting(key) else {
                throw ObserverError.invalidValue(
                    "unknown profile key \(key); settable keys: \(engines.settableKeys(for: self).joined(separator: ", "))")
            }
            brain[setting.key] = value.isEmpty ? nil : try engine.normalize(value, for: setting)
        }
    }
}

/// OpenAI-compatible chat endpoint used for summaries. Stores a key *file path*, never a key.
public struct LLMConfig: Codable, Sendable, Equatable {
    public static let defaultBaseURL = "http://127.0.0.1:11434/v1"
    public static let defaultModel = "qwen3.8-flash-next"
    public static let defaultAPIKeyFile = "~/.config/observer/llm.api-key"

    public var baseURL: String
    public var model: String
    public var apiKeyFile: String

    public init(
        baseURL: String = defaultBaseURL, model: String = defaultModel,
        apiKeyFile: String = defaultAPIKeyFile
    ) {
        self.baseURL = baseURL
        self.model = model
        self.apiKeyFile = apiKeyFile
    }

    enum CodingKeys: String, CodingKey { case baseURL, model, apiKeyFile }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = (try? container.decodeIfPresent(String.self, forKey: .baseURL)) ?? Self.defaultBaseURL
        model = (try? container.decodeIfPresent(String.self, forKey: .model)) ?? Self.defaultModel
        apiKeyFile = (try? container.decodeIfPresent(String.self, forKey: .apiKeyFile)) ?? Self.defaultAPIKeyFile
    }
}

/// OpenAI-compatible transcription endpoint. `apiKeyFile` is optional (local servers need none).
public struct STTConfig: Codable, Sendable, Equatable {
    public static let defaultBaseURL = "http://127.0.0.1:8178/v1"
    public static let defaultModel = "whisper-fi"
    public static let defaultLanguage = "fi"

    public var baseURL: String
    public var model: String
    public var language: String
    public var apiKeyFile: String?

    public init(
        baseURL: String = defaultBaseURL, model: String = defaultModel,
        language: String = defaultLanguage, apiKeyFile: String? = nil
    ) {
        self.baseURL = baseURL
        self.model = model
        self.language = language
        self.apiKeyFile = apiKeyFile
    }

    enum CodingKeys: String, CodingKey { case baseURL, model, language, apiKeyFile }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = (try? container.decodeIfPresent(String.self, forKey: .baseURL)) ?? Self.defaultBaseURL
        model = (try? container.decodeIfPresent(String.self, forKey: .model)) ?? Self.defaultModel
        language = (try? container.decodeIfPresent(String.self, forKey: .language)) ?? Self.defaultLanguage
        let key = (try? container.decodeIfPresent(String.self, forKey: .apiKeyFile)) ?? nil
        apiKeyFile = (key?.isEmpty ?? true) ? nil : key
    }
}

/// The contents of `<root>/config.json`.
///
/// Decoding is tolerant: unknown keys are ignored, missing or malformed fields
/// fall back to defaults, and invalid profile entries are dropped (and reported
/// in ``ConfigStore/LoadResult/warnings``) instead of failing the whole file.
public struct ObserverConfig: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public static let defaultProfileID = ProfileID(constant: "default")

    public var version: Int
    public var activeProfileID: ProfileID
    public var profiles: [Profile]
    public var llm: LLMConfig
    public var stt: STTConfig
    /// Speaker label of the microphone track (the user) in transcripts and pages.
    public var userDisplayName: String
    /// Speaker diarization of meetings' system-audio track.
    public var diarization: DiarizationConfig
    /// The transcript review between transcription and the summary.
    public var review: ReviewConfig
    /// Reading a saved image (text recognition and the chat model).
    public var image: ImageConfig

    public static let defaultUserDisplayName = "Minä"

    public init(
        version: Int = currentVersion, activeProfileID: ProfileID, profiles: [Profile],
        llm: LLMConfig = LLMConfig(), stt: STTConfig = STTConfig(),
        userDisplayName: String = defaultUserDisplayName, diarization: DiarizationConfig = DiarizationConfig(),
        review: ReviewConfig = ReviewConfig(), image: ImageConfig = ImageConfig()
    ) {
        self.version = version
        self.activeProfileID = activeProfileID
        self.profiles = profiles
        self.llm = llm
        self.stt = stt
        self.userDisplayName = userDisplayName
        self.diarization = diarization
        self.review = review
        self.image = image
    }

    /// A fresh configuration with a single profile named "default" on the
    /// memory engine `brainKind` (the app and the CLI pass
    /// ``BrainEngines/defaultKind``), not yet connected.
    public static func defaults(paths: ObserverPaths, brainKind: String = BrainConnection.legacyKind) -> ObserverConfig {
        let id = defaultProfileID
        return ObserverConfig(
            activeProfileID: id,
            profiles: [Profile(id: id, name: "Default", brain: BrainConnection(kind: brainKind))])
    }

    public var activeProfile: Profile? { profile(activeProfileID) }

    public func profile(_ id: ProfileID) -> Profile? { profiles.first { $0.id == id } }

    enum CodingKeys: String, CodingKey { case version, activeProfileID, profiles, llm, stt, userDisplayName, diarization, review, image }

    /// Decoding wrapper that keeps going when one profile entry is invalid.
    private struct LossyProfile: Decodable {
        let profile: Profile?
        let error: String?
        init(from decoder: any Decoder) throws {
            do {
                profile = try Profile(from: decoder)
                error = nil
            } catch {
                profile = nil
                self.error = "\(error)"
            }
        }
    }

    /// Profile entries dropped while decoding (not encoded).
    public internal(set) var decodeWarnings: [String] = []

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var warnings: [String] = []
        version = (try? container.decodeIfPresent(Int.self, forKey: .version)) ?? Self.currentVersion
        let lossy = (try? container.decodeIfPresent([LossyProfile].self, forKey: .profiles)) ?? []
        var seen = Set<ProfileID>()
        var profiles: [Profile] = []
        for entry in lossy {
            if let profile = entry.profile {
                if seen.insert(profile.id).inserted {
                    profiles.append(profile)
                } else {
                    warnings.append("duplicate profile \(profile.id) ignored")
                }
            } else {
                warnings.append("invalid profile entry ignored: \(entry.error ?? "unknown error")")
            }
        }
        self.profiles = profiles
        let active = (try? container.decodeIfPresent(String.self, forKey: .activeProfileID)) ?? nil
        activeProfileID = active.flatMap(ProfileID.init(rawValue:)) ?? profiles.first?.id ?? Self.defaultProfileID
        llm = (try? container.decodeIfPresent(LLMConfig.self, forKey: .llm)) ?? LLMConfig()
        stt = (try? container.decodeIfPresent(STTConfig.self, forKey: .stt)) ?? STTConfig()
        let user = ((try? container.decodeIfPresent(String.self, forKey: .userDisplayName)) ?? nil)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        userDisplayName = (user?.isEmpty ?? true) ? Self.defaultUserDisplayName : (user ?? Self.defaultUserDisplayName)
        diarization = (try? container.decodeIfPresent(DiarizationConfig.self, forKey: .diarization)) ?? DiarizationConfig()
        review = (try? container.decodeIfPresent(ReviewConfig.self, forKey: .review)) ?? ReviewConfig()
        image = (try? container.decodeIfPresent(ImageConfig.self, forKey: .image)) ?? ImageConfig()
        decodeWarnings = warnings
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(activeProfileID, forKey: .activeProfileID)
        try container.encode(profiles, forKey: .profiles)
        try container.encode(llm, forKey: .llm)
        try container.encode(stt, forKey: .stt)
        try container.encode(userDisplayName, forKey: .userDisplayName)
        try container.encode(diarization, forKey: .diarization)
        try container.encode(review, forKey: .review)
        try container.encode(image, forKey: .image)
    }

    public static func == (lhs: ObserverConfig, rhs: ObserverConfig) -> Bool {
        lhs.version == rhs.version && lhs.activeProfileID == rhs.activeProfileID
            && lhs.profiles == rhs.profiles && lhs.llm == rhs.llm && lhs.stt == rhs.stt
            && lhs.userDisplayName == rhs.userDisplayName
            && lhs.diarization == rhs.diarization && lhs.review == rhs.review && lhs.image == rhs.image
    }

    /// Fills in defaults that depend on the root directory and repairs an
    /// inconsistent active profile; a default profile it adds is on the engine
    /// `brainKind`. Returns human-readable notes on what changed.
    @discardableResult
    public mutating func normalize(paths: ObserverPaths, brainKind: String = BrainConnection.legacyKind) -> [String] {
        var notes: [String] = []
        if profiles.isEmpty {
            profiles = ObserverConfig.defaults(paths: paths, brainKind: brainKind).profiles
            notes.append("no profiles: added the default profile")
        }
        if profile(activeProfileID) == nil {
            notes.append("active profile \(activeProfileID) does not exist: using \(profiles[0].id)")
            activeProfileID = profiles[0].id
        }
        return notes
    }

    // MARK: Profile management

    /// Adds a profile on the default engine (``BrainEngines/defaultKind``).
    /// `configure` can choose another engine and set its settings before the
    /// result is validated.
    public mutating func addProfile(
        id: ProfileID, name: String, paths: ObserverPaths, engines: BrainEngines,
        configure: (inout Profile) throws -> Void = { _ in }
    ) throws {
        guard profile(id) == nil else { throw ObserverError.invalidValue("profile \(id) already exists") }
        // A removed profile leaves its directory (sessions, voice prints) behind;
        // a new profile with the same id must not inherit it.
        let leftover = paths.profileDirectory(id)
        if FileManager.default.fileExists(atPath: leftover.path) {
            throw ObserverError.invalidValue(
                "\(leftover.path) already exists (left by a removed profile \(id)): "
                    + "move or delete it, or choose another id")
        }
        var candidate = Profile(
            id: id, name: name.isEmpty ? id.rawValue : name, brain: BrainConnection(kind: engines.defaultKind))
        try configure(&candidate)
        candidate.id = id
        var copy = self
        copy.profiles.append(candidate)
        if let conflict = copy.validate(paths: paths, engines: engines).first(where: { $0.contains("profile \(id)") || $0.contains(" \(id) ") }) {
            throw ObserverError.invalidValue(conflict)
        }
        profiles.append(candidate)
    }

    public mutating func removeProfile(_ id: ProfileID) throws {
        guard profile(id) != nil else { throw ObserverError.notFound("no profile \(id)") }
        guard id != activeProfileID else {
            throw ObserverError.invalidValue("profile \(id) is active: switch to another profile first")
        }
        profiles.removeAll { $0.id == id }
    }

    public mutating func useProfile(_ id: ProfileID) throws {
        guard profile(id) != nil else { throw ObserverError.notFound("no profile \(id)") }
        activeProfileID = id
    }

    // MARK: Validation

    /// Returns problems with the configuration; an empty array means it is
    /// valid. The profiles' connections are checked by their engines
    /// (``BrainEngines/issues(_:)``).
    public func validate(paths: ObserverPaths, engines: BrainEngines) -> [String] {
        var issues: [String] = []
        if version > Self.currentVersion {
            issues.append("config version \(version) is newer than supported version \(Self.currentVersion)")
        }
        if profiles.isEmpty { issues.append("no profiles defined") }
        if profile(activeProfileID) == nil { issues.append("active profile \(activeProfileID) does not exist") }
        issues += engines.issues(profiles)
        for (label, value) in [("llm.baseURL", llm.baseURL), ("stt.baseURL", stt.baseURL)] where !Self.isHTTPURL(value) {
            issues.append("\(label) is not an http(s) URL: \(value)")
        }
        if userDisplayName.isEmpty { issues.append("userDisplayName is empty") }
        if llm.model.isEmpty { issues.append("llm.model is empty") }
        if stt.model.isEmpty { issues.append("stt.model is empty") }
        if stt.language.isEmpty { issues.append("stt.language is empty") }
        issues += diarization.validate()
        issues += review.validate()
        issues += image.validate()
        return issues
    }

    static func isHTTPURL(_ value: String) -> Bool {
        guard let url = URL(string: value), let scheme = url.scheme else { return false }
        return ["http", "https"].contains(scheme) && url.host() != nil
    }

    // MARK: Generic key access (used by `observer config set`)

    public static let settableKeys = [
        "llm.baseURL", "llm.model", "llm.apiKeyFile",
        "stt.baseURL", "stt.model", "stt.language", "stt.apiKeyFile",
        "userDisplayName",
    ] + DiarizationConfig.settableKeys.map { "diarization.\($0)" } + ReviewConfig.settableKeys.map { "review.\($0)" }
        + ImageConfig.settableKeys.map { "image.\($0)" }

    /// Sets one of ``settableKeys``. An empty value clears the optional `stt.apiKeyFile`.
    public mutating func set(key: String, value: String) throws {
        switch key {
        case "llm.baseURL": llm.baseURL = value
        case "llm.model": llm.model = value
        case "llm.apiKeyFile": llm.apiKeyFile = value
        case "stt.baseURL": stt.baseURL = value
        case "stt.model": stt.model = value
        case "stt.language": stt.language = value
        case "stt.apiKeyFile": stt.apiKeyFile = value.isEmpty ? nil : value
        case "userDisplayName":
            let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw ObserverError.invalidValue("userDisplayName must not be empty") }
            userDisplayName = name
        case _ where key.hasPrefix("diarization."):
            try diarization.set(key: String(key.dropFirst("diarization.".count)), value: value)
        case _ where key.hasPrefix("review."):
            try review.set(key: String(key.dropFirst("review.".count)), value: value)
        case _ where key.hasPrefix("image."):
            try image.set(key: String(key.dropFirst("image.".count)), value: value)
        default:
            throw ObserverError.invalidValue(
                "unknown key \(key); settable keys: \(Self.settableKeys.joined(separator: ", "))")
        }
    }
}

/// Reads and writes `config.json` atomically.
public struct ConfigStore: Sendable {
    public struct LoadResult: Sendable {
        public var config: ObserverConfig
        /// True when no config file existed and defaults were returned.
        public var isDefault: Bool
        /// Entries dropped or repaired while loading.
        public var warnings: [String]
    }

    public let paths: ObserverPaths
    /// The memory engine of the default profile when there is no `config.json`
    /// or it has no profiles (``ObserverConfig/defaults(paths:brainKind:)``).
    public let brainKind: String

    /// A store; the app and the CLI pass their registry's ``BrainEngines/defaultKind``
    /// as `brainKind`, so a first-run profile is on the build's default engine.
    public init(paths: ObserverPaths, brainKind: String = BrainConnection.legacyKind) {
        self.paths = paths
        self.brainKind = brainKind
    }

    public func load() throws -> ObserverConfig { try loadWithWarnings().config }

    public func loadWithWarnings() throws -> LoadResult {
        let url = paths.configFile
        guard FileManager.default.fileExists(atPath: url.path) else {
            return LoadResult(config: .defaults(paths: paths, brainKind: brainKind), isDefault: true, warnings: [])
        }
        let data = try Data(contentsOf: url)
        var config: ObserverConfig
        do {
            config = try JSONDecoder().decode(ObserverConfig.self, from: data)
        } catch {
            throw ObserverError.invalidValue("\(url.path) is not valid JSON: \(error.localizedDescription)")
        }
        var warnings = config.decodeWarnings
        warnings += config.normalize(paths: paths, brainKind: brainKind)
        return LoadResult(config: config, isDefault: false, warnings: warnings)
    }

    public func save(_ config: ObserverConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try writeAtomically(try encoder.encode(config), to: paths.configFile)
    }
}

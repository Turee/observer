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
    /// The chat model's provider and its settings.
    public var llm: ProviderConnection
    /// The speech-to-text provider and its settings.
    public var stt: ProviderConnection
    /// Speaker label of the microphone track (the user) in transcripts and pages.
    public var userDisplayName: String
    /// Speaker diarization of meetings' system-audio track.
    public var diarization: DiarizationConfig
    /// The transcript review between transcription and the summary.
    public var review: ReviewConfig
    /// Reading a saved image (text recognition and the chat model).
    public var image: ImageConfig

    public static let defaultUserDisplayName = "Minä"
    /// The key file the chat model used before providers were named, when the
    /// configuration gave none. A configuration file from then keeps it: an
    /// `llm` object of the old shape whose `apiKeyFile` is missing or not a
    /// string, and a file with no `llm` (or one that is not an object). A
    /// first-run configuration on the ``ProviderConnection/legacyKind`` provider
    /// uses it when the file exists (``ConfigStore``); otherwise there is no
    /// key file, which is what a local server wants.
    public static let legacyLLMKeyFile = "~/.config/observer/llm.api-key"

    public init(
        version: Int = currentVersion, activeProfileID: ProfileID, profiles: [Profile],
        llm: ProviderConnection = ProviderConnection(), stt: ProviderConnection = ProviderConnection(),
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
    /// memory engine `brainKind`, not yet connected, and the chat model and
    /// speech-to-text on the providers `chatKind` and `speechKind` with no
    /// settings. The app and the CLI pass their registries' defaults
    /// (``BrainEngines/defaultKind``, ``ProviderRegistry/defaultKind``).
    public static func defaults(
        paths: ObserverPaths, brainKind: String = BrainConnection.legacyKind,
        chatKind: String = ProviderConnection.legacyKind, speechKind: String = ProviderConnection.legacyKind
    ) -> ObserverConfig {
        let id = defaultProfileID
        return ObserverConfig(
            activeProfileID: id,
            profiles: [Profile(id: id, name: "Default", brain: BrainConnection(kind: brainKind))],
            llm: ProviderConnection(kind: chatKind), stt: ProviderConnection(kind: speechKind))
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
        // A file from before providers were named used the default key file
        // when its `llm` object gave none, when it had no `llm`, or when its
        // `llm` could not be read (`null` and other values that are not a
        // string count as no key file); it keeps using it.
        if let raw = (try? container.decodeIfPresent([String: JSONValue].self, forKey: .llm)) ?? nil {
            llm = (try? container.decode(ProviderConnection.self, forKey: .llm)) ?? ProviderConnection()
            if ProviderConnection.isLegacy(raw) {
                if case .string = raw["apiKeyFile"] {} else { llm["apiKeyFile"] = Self.legacyLLMKeyFile }
            }
        } else {
            llm = ProviderConnection(settings: ["apiKeyFile": Self.legacyLLMKeyFile])
        }
        stt = (try? container.decodeIfPresent(ProviderConnection.self, forKey: .stt)) ?? ProviderConnection()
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
        if let conflict = engines.issues(copy.profiles).first(where: { $0.contains("profile \(id)") || $0.contains(" \(id) ") }) {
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
    /// (``BrainEngines/issues(_:)``), `llm` and `stt` by their providers
    /// (``ProviderRegistry/issues(_:)``).
    public func validate(paths: ObserverPaths, engines: BrainEngines, providers: InferenceProviders) -> [String] {
        var issues: [String] = []
        if version > Self.currentVersion {
            issues.append("config version \(version) is newer than supported version \(Self.currentVersion)")
        }
        if profiles.isEmpty { issues.append("no profiles defined") }
        if profile(activeProfileID) == nil { issues.append("active profile \(activeProfileID) does not exist") }
        issues += engines.issues(profiles)
        issues += providers.chat.issues(llm) + providers.speech.issues(stt)
        if userDisplayName.isEmpty { issues.append("userDisplayName is empty") }
        issues += diarization.validate()
        issues += review.validate()
        issues += image.validate()
        return issues
    }

    // MARK: Generic key access (used by `observer config set`)

    /// The keys that need no provider registry; `llm.*` and `stt.*` come on
    /// top (``settableKeys(providers:)``).
    public static let settableKeys = ["userDisplayName"]
        + DiarizationConfig.settableKeys.map { "diarization.\($0)" } + ReviewConfig.settableKeys.map { "review.\($0)" }
        + ImageConfig.settableKeys.map { "image.\($0)" }

    /// Every key ``set(key:value:providers:)`` accepts: `llm.provider` and the
    /// chat provider's settings, the same for `stt`, then ``settableKeys``.
    public func settableKeys(providers: InferenceProviders) -> [String] {
        providers.chat.settableKeys(for: llm) + providers.speech.settableKeys(for: stt) + Self.settableKeys
    }

    /// Sets a key from text (used by `observer config set` and Settings):
    /// `llm.<key>` and `stt.<key>` go to the provider registries
    /// (``ProviderRegistry/set(key:value:on:)``; an empty value clears a
    /// setting), every other key to ``set(key:value:)``.
    public mutating func set(key: String, value: String, providers: InferenceProviders) throws {
        if key.hasPrefix("\(ProviderRole.chat.configKey).") {
            try providers.chat.set(key: String(key.dropFirst(ProviderRole.chat.configKey.count + 1)), value: value, on: &llm)
        } else if key.hasPrefix("\(ProviderRole.speech.configKey).") {
            try providers.speech.set(key: String(key.dropFirst(ProviderRole.speech.configKey.count + 1)), value: value, on: &stt)
        } else {
            try set(key: key, value: value, known: settableKeys(providers: providers))
        }
    }

    /// Sets one of ``settableKeys``, the keys that need no provider registry.
    public mutating func set(key: String, value: String) throws {
        try set(key: key, value: value, known: Self.settableKeys)
    }

    /// `known` is the list the error for an unknown key names.
    private mutating func set(key: String, value: String, known: [String]) throws {
        switch key {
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
            throw ObserverError.invalidValue("unknown key \(key); settable keys: \(known.joined(separator: ", "))")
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
    /// The chat model's provider when there is no `config.json`.
    public let chatKind: String
    /// The speech-to-text provider when there is no `config.json`.
    public let speechKind: String
    /// Whether a key file exists; asked about ``ObserverConfig/legacyLLMKeyFile``
    /// when there is no `config.json`.
    let keyFileExists: @Sendable (String) -> Bool

    /// A store; the app and the CLI pass their registries' defaults
    /// (``BrainEngines/defaultKind`` as `brainKind`, the chat and speech
    /// registries' ``ProviderRegistry/defaultKind`` as `chatKind` and
    /// `speechKind`), so a first run is on the build's default engine and providers.
    ///
    /// Without a `config.json`, a chat model on the
    /// ``ProviderConnection/legacyKind`` provider uses
    /// ``ObserverConfig/legacyLLMKeyFile`` when `keyFileExists` says that file
    /// exists (by default, when it is readable), as it did before a key file
    /// became optional.
    public init(
        paths: ObserverPaths, brainKind: String = BrainConnection.legacyKind,
        chatKind: String = ProviderConnection.legacyKind, speechKind: String = ProviderConnection.legacyKind,
        keyFileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.isReadableFile(atPath: expandTilde($0)) }
    ) {
        self.paths = paths
        self.brainKind = brainKind
        self.chatKind = chatKind
        self.speechKind = speechKind
        self.keyFileExists = keyFileExists
    }

    public func load() throws -> ObserverConfig { try loadWithWarnings().config }

    public func loadWithWarnings() throws -> LoadResult {
        let url = paths.configFile
        guard FileManager.default.fileExists(atPath: url.path) else {
            var config = ObserverConfig.defaults(
                paths: paths, brainKind: brainKind, chatKind: chatKind, speechKind: speechKind)
            if config.llm.kind == ProviderConnection.legacyKind, keyFileExists(ObserverConfig.legacyLLMKeyFile) {
                config.llm["apiKeyFile"] = ObserverConfig.legacyLLMKeyFile
            }
            return LoadResult(config: config, isDefault: true, warnings: [])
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

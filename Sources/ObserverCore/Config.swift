import Foundation

/// One isolated gbrain installation and the sessions recorded for it.
///
/// Fields added after the first release decode with defaults, so older
/// `config.json` files stay readable. Provider settings left `nil` fall back to
/// the global ``LLMConfig`` (see ``resolvedProviderBaseURL(llm:)``).
public struct Profile: Codable, Sendable, Equatable {
    public static let defaultEmbeddingModel = "qwen3-embedding-4b"
    /// The gateway ignores the `dimensions` request parameter and always returns
    /// 2560-dimension vectors, so new brains must be created with 2560.
    public static let defaultEmbeddingDimensions = 2560

    public var id: ProfileID
    public var name: String
    /// Absolute path of this profile's gbrain home (`GBRAIN_HOME`); gbrain keeps its data in `<gbrainHome>/.gbrain`.
    public var gbrainHome: String
    /// When true, Observer may initialise this brain itself (only if it created
    /// it or the directory holds no `.gbrain` yet). When false, the brain is
    /// treated as unmanaged: Observer only puts pages, embeds and extracts.
    public var managed: Bool
    /// OpenAI-compatible base URL gbrain uses for embeddings and chat (`OLLAMA_BASE_URL`); nil = `llm.baseURL`.
    public var providerBaseURL: String?
    /// File holding the provider key (`OLLAMA_API_KEY`); nil = `llm.apiKeyFile`.
    public var providerAPIKeyFile: String?
    /// Embedding model used when Observer initialises the brain (without the `ollama:` prefix).
    public var embeddingModel: String
    public var embeddingDimensions: Int
    /// When false (the default), pages carry `facts_backstop: false`, which skips
    /// gbrain's slow automatic fact extraction.
    public var factsBackstop: Bool

    public init(
        id: ProfileID, name: String, gbrainHome: String, managed: Bool = true,
        providerBaseURL: String? = nil, providerAPIKeyFile: String? = nil,
        embeddingModel: String = defaultEmbeddingModel, embeddingDimensions: Int = defaultEmbeddingDimensions,
        factsBackstop: Bool = false
    ) {
        self.id = id
        self.name = name
        self.gbrainHome = gbrainHome
        self.managed = managed
        self.providerBaseURL = providerBaseURL
        self.providerAPIKeyFile = providerAPIKeyFile
        self.embeddingModel = embeddingModel
        self.embeddingDimensions = embeddingDimensions
        self.factsBackstop = factsBackstop
    }

    /// The provider base URL gbrain should use for this profile.
    public func resolvedProviderBaseURL(llm: LLMConfig) -> String { providerBaseURL ?? llm.baseURL }
    /// The key file gbrain's provider key is read from for this profile (may contain `~`).
    public func resolvedProviderAPIKeyFile(llm: LLMConfig) -> String { providerAPIKeyFile ?? llm.apiKeyFile }

    enum CodingKeys: String, CodingKey {
        case id, name, gbrainHome, managed, providerBaseURL, providerAPIKeyFile, embeddingModel,
            embeddingDimensions, factsBackstop
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(ProfileID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? id.rawValue
        // An empty value is replaced by the default path when the config is loaded.
        gbrainHome = try container.decodeIfPresent(String.self, forKey: .gbrainHome) ?? ""
        managed = (try? container.decodeIfPresent(Bool.self, forKey: .managed)) ?? true
        providerBaseURL = Self.nonEmpty(try? container.decodeIfPresent(String.self, forKey: .providerBaseURL))
        providerAPIKeyFile = Self.nonEmpty(try? container.decodeIfPresent(String.self, forKey: .providerAPIKeyFile))
        embeddingModel = Self.nonEmpty(try? container.decodeIfPresent(String.self, forKey: .embeddingModel))
            ?? Self.defaultEmbeddingModel
        let dimensions = (try? container.decodeIfPresent(Int.self, forKey: .embeddingDimensions)) ?? nil
        embeddingDimensions = dimensions.flatMap { $0 > 0 ? $0 : nil } ?? Self.defaultEmbeddingDimensions
        factsBackstop = (try? container.decodeIfPresent(Bool.self, forKey: .factsBackstop)) ?? false
    }

    public static let settableKeys = [
        "name", "managed", "providerBaseURL", "providerAPIKeyFile", "embeddingModel", "embeddingDimensions",
        "factsBackstop",
    ]

    /// Sets one of ``settableKeys`` from text (used by `observer profiles set`).
    /// An empty value resets an optional provider setting to the `llm` default.
    public mutating func set(key: String, value: String) throws {
        func bool() throws -> Bool {
            switch value.lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: throw ObserverError.invalidValue("\(key) must be true or false")
            }
        }
        switch key {
        case "name": name = value.isEmpty ? id.rawValue : value
        case "managed": managed = try bool()
        case "providerBaseURL": providerBaseURL = value.isEmpty ? nil : value
        case "providerAPIKeyFile": providerAPIKeyFile = value.isEmpty ? nil : value
        case "embeddingModel":
            guard !value.isEmpty else { throw ObserverError.invalidValue("embeddingModel must not be empty") }
            embeddingModel = value
        case "embeddingDimensions":
            guard let number = Int(value), number > 0 else {
                throw ObserverError.invalidValue("embeddingDimensions must be a positive integer")
            }
            embeddingDimensions = number
        case "factsBackstop": factsBackstop = try bool()
        default:
            throw ObserverError.invalidValue(
                "unknown profile key \(key); settable keys: \(Self.settableKeys.joined(separator: ", "))")
        }
    }

    private static func nonEmpty(_ value: String??) -> String? {
        guard let value = value ?? nil, !value.isEmpty else { return nil }
        return value
    }
}

/// OpenAI-compatible chat endpoint used for summaries. Stores a key *file path*, never a key.
public struct LLMConfig: Codable, Sendable, Equatable {
    public static let defaultBaseURL = "http://agentgateway.dokploy.internal/v1"
    public static let defaultModel = "qwen3.8-flash-next"
    public static let defaultAPIKeyFile = "~/.secrets/agentgateway.dokploy.internal.api-key"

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
    /// Path of the gbrain executable; nil = search PATH, ~/.bun/bin, ~/.local/bin and Homebrew.
    public var gbrainPath: String?
    /// Speaker diarization of meetings' system-audio track.
    public var diarization: DiarizationConfig

    public static let defaultUserDisplayName = "Minä"

    public init(
        version: Int = currentVersion, activeProfileID: ProfileID, profiles: [Profile],
        llm: LLMConfig = LLMConfig(), stt: STTConfig = STTConfig(),
        userDisplayName: String = defaultUserDisplayName, gbrainPath: String? = nil,
        diarization: DiarizationConfig = DiarizationConfig()
    ) {
        self.version = version
        self.activeProfileID = activeProfileID
        self.profiles = profiles
        self.llm = llm
        self.stt = stt
        self.userDisplayName = userDisplayName
        self.gbrainPath = gbrainPath
        self.diarization = diarization
    }

    /// A fresh configuration with a single profile named "default".
    public static func defaults(paths: ObserverPaths) -> ObserverConfig {
        let id = defaultProfileID
        return ObserverConfig(
            activeProfileID: id,
            profiles: [Profile(id: id, name: "Default", gbrainHome: paths.defaultGbrainHome(id).path)])
    }

    public var activeProfile: Profile? { profile(activeProfileID) }

    public func profile(_ id: ProfileID) -> Profile? { profiles.first { $0.id == id } }

    enum CodingKeys: String, CodingKey { case version, activeProfileID, profiles, llm, stt, userDisplayName, gbrainPath, diarization }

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
        let gbrain = (try? container.decodeIfPresent(String.self, forKey: .gbrainPath)) ?? nil
        gbrainPath = (gbrain?.isEmpty ?? true) ? nil : gbrain
        diarization = (try? container.decodeIfPresent(DiarizationConfig.self, forKey: .diarization)) ?? DiarizationConfig()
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
        try container.encodeIfPresent(gbrainPath, forKey: .gbrainPath)
        try container.encode(diarization, forKey: .diarization)
    }

    public static func == (lhs: ObserverConfig, rhs: ObserverConfig) -> Bool {
        lhs.version == rhs.version && lhs.activeProfileID == rhs.activeProfileID
            && lhs.profiles == rhs.profiles && lhs.llm == rhs.llm && lhs.stt == rhs.stt
            && lhs.userDisplayName == rhs.userDisplayName && lhs.gbrainPath == rhs.gbrainPath
            && lhs.diarization == rhs.diarization
    }

    /// Fills in defaults that depend on the root directory and repairs an
    /// inconsistent active profile. Returns human-readable notes on what changed.
    @discardableResult
    public mutating func normalize(paths: ObserverPaths) -> [String] {
        var notes: [String] = []
        if profiles.isEmpty {
            profiles = ObserverConfig.defaults(paths: paths).profiles
            notes.append("no profiles: added the default profile")
        }
        for index in profiles.indices where profiles[index].gbrainHome.isEmpty {
            profiles[index].gbrainHome = paths.defaultGbrainHome(profiles[index].id).path
        }
        if profile(activeProfileID) == nil {
            notes.append("active profile \(activeProfileID) does not exist: using \(profiles[0].id)")
            activeProfileID = profiles[0].id
        }
        return notes
    }

    // MARK: Profile management

    /// Adds a profile. `configure` can set the optional fields (managed flag,
    /// provider, embedding model) before the result is validated.
    public mutating func addProfile(
        id: ProfileID, name: String, gbrainHome: String? = nil, paths: ObserverPaths,
        configure: (inout Profile) -> Void = { _ in }
    ) throws {
        guard profile(id) == nil else { throw ObserverError.invalidValue("profile \(id) already exists") }
        // A removed profile leaves its directory (sessions, voice prints, maybe
        // its brain) behind; a new profile with the same id must not inherit it.
        let leftover = paths.profileDirectory(id)
        if FileManager.default.fileExists(atPath: leftover.path) {
            throw ObserverError.invalidValue(
                "\(leftover.path) already exists (left by a removed profile \(id)): "
                    + "move or delete it, or choose another id")
        }
        let home = gbrainHome.map(expandTilde) ?? paths.defaultGbrainHome(id).path
        guard home.hasPrefix("/") else {
            throw ObserverError.invalidValue("gbrainHome must be an absolute path: \(home)")
        }
        var candidate = Profile(id: id, name: name.isEmpty ? id.rawValue : name, gbrainHome: home)
        configure(&candidate)
        candidate.id = id
        var copy = self
        copy.profiles.append(candidate)
        if let conflict = copy.validate(paths: paths).first(where: {
            $0.contains("gbrainHome") || $0.contains("profile \(id):")
        }) {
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

    /// Returns problems with the configuration; an empty array means it is valid.
    public func validate(paths: ObserverPaths) -> [String] {
        var issues: [String] = []
        if version > Self.currentVersion {
            issues.append("config version \(version) is newer than supported version \(Self.currentVersion)")
        }
        if profiles.isEmpty { issues.append("no profiles defined") }
        if profile(activeProfileID) == nil { issues.append("active profile \(activeProfileID) does not exist") }
        // Paths are compared by identity key (symlinks resolved, case folded),
        // so another spelling of the same directory cannot share a brain.
        var homes: [(ProfileID, String)] = []
        for profile in profiles {
            let home = pathIdentityKey(profile.gbrainHome)
            if !profile.gbrainHome.hasPrefix("/") {
                issues.append("profile \(profile.id): gbrainHome must be absolute: \(profile.gbrainHome)")
            }
            for (other, otherHome) in homes {
                if home == otherHome || home.hasPrefix(otherHome + "/") || otherHome.hasPrefix(home + "/") {
                    issues.append("profiles \(other) and \(profile.id) share or nest gbrainHome \(profile.gbrainHome)")
                }
            }
            homes.append((profile.id, home))
            if let url = profile.providerBaseURL, !Self.isHTTPURL(url) {
                issues.append("profile \(profile.id): providerBaseURL is not an http(s) URL: \(url)")
            }
            if profile.embeddingModel.isEmpty { issues.append("profile \(profile.id): embeddingModel is empty") }
            if profile.embeddingDimensions <= 0 {
                issues.append("profile \(profile.id): embeddingDimensions must be positive")
            }
            // Another profile's data directory must not contain this gbrain home.
            for other in profiles where other.id != profile.id {
                let otherDir = pathIdentityKey(paths.profileDirectory(other.id).path)
                if home.hasPrefix(otherDir + "/") {
                    issues.append("profile \(profile.id): gbrainHome lies inside profile \(other.id)'s directory")
                }
            }
        }
        for (label, value) in [("llm.baseURL", llm.baseURL), ("stt.baseURL", stt.baseURL)] where !Self.isHTTPURL(value) {
            issues.append("\(label) is not an http(s) URL: \(value)")
        }
        if userDisplayName.isEmpty { issues.append("userDisplayName is empty") }
        if llm.model.isEmpty { issues.append("llm.model is empty") }
        if stt.model.isEmpty { issues.append("stt.model is empty") }
        if stt.language.isEmpty { issues.append("stt.language is empty") }
        issues += diarization.validate()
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
        "userDisplayName", "gbrainPath",
    ] + DiarizationConfig.settableKeys.map { "diarization.\($0)" }

    /// Sets one of ``settableKeys``. An empty value clears the optional `stt.apiKeyFile` and `gbrainPath`.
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
        case "gbrainPath": gbrainPath = value.isEmpty ? nil : value
        case _ where key.hasPrefix("diarization."):
            try diarization.set(key: String(key.dropFirst("diarization.".count)), value: value)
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

    public init(paths: ObserverPaths) { self.paths = paths }

    public func load() throws -> ObserverConfig { try loadWithWarnings().config }

    public func loadWithWarnings() throws -> LoadResult {
        let url = paths.configFile
        guard FileManager.default.fileExists(atPath: url.path) else {
            return LoadResult(config: .defaults(paths: paths), isDefault: true, warnings: [])
        }
        let data = try Data(contentsOf: url)
        var config: ObserverConfig
        do {
            config = try JSONDecoder().decode(ObserverConfig.self, from: data)
        } catch {
            throw ObserverError.invalidValue("\(url.path) is not valid JSON: \(error.localizedDescription)")
        }
        var warnings = config.decodeWarnings
        warnings += config.normalize(paths: paths)
        return LoadResult(config: config, isDefault: false, warnings: warnings)
    }

    public func save(_ config: ObserverConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try writeAtomically(try encoder.encode(config), to: paths.configFile)
    }
}

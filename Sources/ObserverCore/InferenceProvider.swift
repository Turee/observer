import Foundation

/// An inference provider as the configuration, the Settings window, the
/// health panel and the CLI see it: what it is called, which settings it
/// takes and how to check that it answers. A chat provider (`ChatProvider` in
/// ObserverAgent) and a speech provider (``SpeechProvider``) add what they
/// make from a configuration.
///
/// The provider reads its settings from the ``ProviderConnection`` it is
/// given (`llm` or `stt` in the configuration). A setting that is not set
/// takes the provider's default; one the connection cannot work without is
/// ``ConnectionSetting/isRequired``.
public protocol InferenceProvider: Sendable {
    /// The provider's identifier in `config.json` (``ProviderConnection/kind``),
    /// for example `openai-compatible`. Lowercase; it must not change once configurations use it.
    var kind: String { get }
    /// The name shown to the user, for example `OpenAI-compatible endpoint`.
    var name: String { get }
    /// The settings the provider takes, in the order they are shown.
    var settings: [ConnectionSetting] { get }
    /// Checks one setting's value and returns the form to store. `value` is
    /// trimmed and not empty. Throws ``ObserverError/invalidValue(_:)`` with a
    /// message for the user.
    func normalize(_ value: String, for setting: ConnectionSetting) throws -> String
    /// The model the connection uses, as the user should read it (in stage
    /// notes, `review.json` and the Settings window).
    func modelName(_ connection: ProviderConnection) -> String
    /// Checks that the provider answers with these settings, within `timeout`
    /// seconds. Never puts a key or a token in the result.
    func check(_ connection: ProviderConnection, timeout: TimeInterval) async -> ProviderCheck
    /// The models the provider offers with these settings, sorted, for the
    /// setting that ``ConnectionSetting/isModel``; the model setting itself
    /// need not be set. Nil when the provider cannot list its models. Throws,
    /// without a key or a token in the error, when it cannot ask.
    func models(_ connection: ProviderConnection, timeout: TimeInterval) async throws -> [String]?
}

extension InferenceProvider {
    /// The value unchanged.
    public func normalize(_ value: String, for setting: ConnectionSetting) throws -> String { value }

    /// Nil: the provider cannot list its models.
    public func models(_ connection: ProviderConnection, timeout: TimeInterval) async throws -> [String]? { nil }

    /// The setting with this key or alias.
    public func setting(_ key: String) -> ConnectionSetting? {
        settings.first { $0.key == key } ?? settings.first { $0.aliases.contains(key) }
    }
}

/// The result of checking an inference provider, for the health panel and
/// `observer doctor`. Plain values: the provider has already put what it
/// learned into words.
public struct ProviderCheck: Sendable, Equatable {
    /// True when the provider answered as it should.
    public var ok: Bool
    /// One line for the UI and the CLI.
    public var summary: String
    /// Further facts worth showing (doctor prints them as `info` lines).
    public var notices: [String]

    public init(ok: Bool, summary: String, notices: [String] = []) {
        self.ok = ok
        self.summary = summary
        self.notices = notices
    }
}

/// Which part of the configuration a provider serves.
public enum ProviderRole: String, Sendable {
    /// The chat model (`llm`): summaries, image reading, the review and the review chat.
    case chat = "llm"
    /// Speech-to-text (`stt`).
    case speech = "stt"

    /// The configuration key, `llm` or `stt`.
    public var configKey: String { rawValue }

    /// "chat provider" or "speech-to-text provider".
    public var noun: String {
        switch self {
        case .chat: "chat provider"
        case .speech: "speech-to-text provider"
        }
    }
}

/// The providers this build includes for one role, by kind: their
/// descriptions, the keys `observer config set` accepts for them, and their
/// checks. The typed registries (`ChatProviders` in ObserverAgent,
/// ``SpeechProviders``) make the products and hand out one of these.
///
/// A connection whose kind is not registered is not usable, but nothing fails
/// hard: what it would make throws ``ProviderUnavailable`` with
/// ``unknownMessage(_:)``, its check fails with that message, and its settings
/// stay in `config.json` as they are.
public struct ProviderRegistry: Sendable {
    /// The key that chooses the provider, after `llm.` or `stt.`: `llm.provider`.
    public static let providerKey = "provider"

    /// The role these providers serve.
    public let role: ProviderRole
    /// The registered providers, in the order they are offered; the first is the default.
    public let all: [any InferenceProvider]

    /// A registry of `providers`; a provider whose kind is already listed is ignored.
    public init(role: ProviderRole, _ providers: [any InferenceProvider]) {
        self.role = role
        all = Self.firstOfEachKind(providers, kind: \.kind)
    }

    /// `providers` without those whose kind an earlier one has.
    static func firstOfEachKind<P>(_ providers: [P], kind: (P) -> String) -> [P] {
        var seen = Set<String>()
        return providers.filter { seen.insert(kind($0)).inserted }
    }

    /// The kind of the first provider, or ``ProviderConnection/legacyKind`` when none is registered.
    public var defaultKind: String { all.first?.kind ?? ProviderConnection.legacyKind }

    /// The provider registered for `kind`.
    public func provider(kind: String) -> (any InferenceProvider)? { all.first { $0.kind == kind } }

    /// The provider a connection names; nil when this build does not include it.
    public func provider(for connection: ProviderConnection) -> (any InferenceProvider)? { provider(kind: connection.kind) }

    /// The provider's name, or the connection's kind when this build does not include it.
    public func name(for connection: ProviderConnection) -> String { provider(for: connection)?.name ?? connection.kind }

    /// The models the connection's provider offers (``InferenceProvider/models(_:timeout:)``);
    /// throws ``ProviderUnavailable`` with ``unknownMessage(_:)`` when this build does not include it.
    public func models(for connection: ProviderConnection, timeout: TimeInterval) async throws -> [String]? {
        guard let provider = provider(for: connection) else { throw ProviderUnavailable(message: unknownMessage(connection)) }
        return try await provider.models(connection, timeout: timeout)
    }

    /// The model the connection uses; its kind when this build does not include the provider.
    public func modelName(for connection: ProviderConnection) -> String {
        provider(for: connection)?.modelName(connection) ?? connection.kind
    }

    /// What the user is told about a connection whose provider this build does not include.
    public func unknownMessage(_ connection: ProviderConnection) -> String {
        let known = all.isEmpty ? "none" : all.map(\.kind).joined(separator: ", ")
        return "\(role.configKey) uses the \(role.noun) \"\(connection.kind)\", which this build of Observer does not "
            + "include (it has: \(known)); its settings are kept, but it cannot be used until you switch to another "
            + "provider (observer config set \(role.configKey).\(Self.providerKey) KIND)"
    }

    /// The `observer config set` keys for this connection: `llm.provider` and
    /// its provider's settings (only the first when the provider is not in this build).
    public func settableKeys(for connection: ProviderConnection) -> [String] {
        ([Self.providerKey] + (provider(for: connection)?.settings.map(\.key) ?? [])).map { "\(role.configKey).\($0)" }
    }

    /// Sets a key of `connection` from text; `key` comes without the `llm.` or
    /// `stt.` prefix. `provider` chooses a registered provider (choosing
    /// another one clears the previous provider's settings); any other key is
    /// one of the provider's settings, by key or alias, checked and normalised
    /// by the provider. An empty value clears a setting.
    public func set(key: String, value: String, on connection: inout ProviderConnection) throws {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if key == Self.providerKey {
            guard let provider = provider(kind: value) else {
                throw ObserverError.invalidValue(
                    "unknown \(role.noun) \(value); this build has: \(all.map(\.kind).joined(separator: ", "))")
            }
            if provider.kind != connection.kind { connection = ProviderConnection(kind: provider.kind) }
            return
        }
        guard let provider = provider(for: connection) else { throw ObserverError.invalidValue(unknownMessage(connection)) }
        guard let setting = provider.setting(key) else {
            throw ObserverError.invalidValue(
                "unknown key \(role.configKey).\(key); settable keys: \(settableKeys(for: connection).joined(separator: ", "))")
        }
        guard !value.isEmpty else {
            connection[setting.key] = nil
            return
        }
        do {
            connection[setting.key] = try provider.normalize(value, for: setting)
        } catch {
            throw ObserverError.invalidValue("\(role.configKey).\(setting.key): \(error)")
        }
    }

    /// Problems with the connection: a required setting that is not set, and
    /// a value the provider refuses (a hand-edited `config.json`). An unknown
    /// provider is not a problem here, so a configuration holding one can
    /// still be saved.
    public func issues(_ connection: ProviderConnection) -> [String] {
        guard let provider = provider(for: connection) else { return [] }
        var issues: [String] = []
        for setting in provider.settings {
            guard let value = connection[setting.key] else {
                if setting.isRequired {
                    issues.append("\(role.configKey).\(setting.key) is not set (the \(setting.labelInSentence) of \(provider.name))")
                }
                continue
            }
            do {
                _ = try provider.normalize(value, for: setting)
            } catch {
                issues.append("\(role.configKey).\(setting.key): \(error)")
            }
        }
        return issues
    }

    /// The provider's check; a failure with ``unknownMessage(_:)`` when this build does not include it.
    public func check(_ connection: ProviderConnection, timeout: TimeInterval) async -> ProviderCheck {
        guard let provider = provider(for: connection) else {
            return ProviderCheck(ok: false, summary: unknownMessage(connection))
        }
        return await provider.check(connection, timeout: timeout)
    }
}

/// The chat and speech-to-text providers this build includes, as the
/// configuration sees them (``ObserverConfig/validate(paths:engines:providers:)``
/// and ``ObserverConfig/set(key:value:providers:)``). The composition root
/// makes it (`LiveInference` in ObserverLive).
public struct InferenceProviders: Sendable {
    /// The providers `llm` can name.
    public let chat: ProviderRegistry
    /// The providers `stt` can name.
    public let speech: ProviderRegistry

    public init(chat: ProviderRegistry, speech: ProviderRegistry) {
        self.chat = chat
        self.speech = speech
    }

    /// The registry for a role.
    public func registry(_ role: ProviderRole) -> ProviderRegistry {
        switch role {
        case .chat: chat
        case .speech: speech
        }
    }
}

/// A connection's provider cannot be used: this build does not include it, or
/// it refused the connection's settings. The pipeline fails the stage with
/// ``message``.
public struct ProviderUnavailable: Error, Equatable, CustomStringConvertible, LocalizedError {
    /// What the user is told.
    public var message: String

    public init(message: String) { self.message = message }

    /// The same text as ``message``.
    public var description: String { message }
    /// The same text as ``message``.
    public var errorDescription: String? { message }
}

/// Stands in for what a provider would make when it cannot be used: every
/// call throws ``error``. The registries hand it out instead of failing when
/// the pipeline or the review chat is set up, so the failure shows where the
/// provider is used.
public struct UnavailableProvider: ChatCompleting, ImageReading, SpeechTranscribing, TranscriptReviewing {
    /// What every call throws.
    public let error: any Error
    /// The model name the configuration gives, for stage notes.
    public let modelName: String

    public init(error: any Error, modelName: String) {
        self.error = error
        self.modelName = modelName
    }

    /// Throws ``error``.
    public func complete(_ request: ChatRequest) async throws -> ChatResponse { throw error }

    /// Throws ``error``.
    public func read(_ request: ImageReadingRequest) async throws -> ImageRecord { throw error }

    /// Throws ``error``.
    public func transcribe(file: URL, durationSeconds: Double) async throws -> [STTSegment] { throw error }

    /// Throws ``error``.
    public func review(
        _ request: ReviewRequest, in workspace: ReviewWorkspace, progress: @escaping @Sendable (String) -> Void
    ) async throws -> ReviewOutcome { throw error }
}

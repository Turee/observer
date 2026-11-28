import Foundation

/// Which memory engine a profile writes to, and that engine's settings. Stored
/// in `config.json` as the profile's `brain`:
/// `{"kind": "gbrain", "settings": {"url": "http://127.0.0.1:7433", "credentialsFile": "~/work.json"}}`.
///
/// Settings are plain strings keyed by the engine's ``ConnectionSetting/key``; only
/// the engine knows what they mean. The rest of what the file holds under
/// `brain` (a setting whose value is not a string, another key) is kept as it
/// was written but not read, so saving the configuration does not lose it, for
/// a kind this build does not include as much as for one it does.
public struct BrainConnection: Codable, Sendable, Equatable {
    /// The kind of profiles written before a profile named its engine: they were all gbrain profiles.
    public static let legacyKind = "gbrain"

    /// The engine's ``BrainEngine/kind``.
    public var kind: String
    /// The engine's settings by key. A setting that is not set has no entry; no value is empty.
    public private(set) var settings: [String: String]
    /// Settings whose value in the file is not a string, kept as written.
    private var otherSettings: [String: JSONValue] = [:]
    /// Keys under `brain` other than `kind` and `settings`, kept as written.
    private var otherKeys: [String: JSONValue] = [:]

    /// A connection; blank setting values are left out.
    public init(kind: String = legacyKind, settings: [String: String] = [:]) {
        self.kind = kind
        self.settings = settings.compactMapValues(SettingValues.nonEmpty)
    }

    /// The value of a setting; nil when it is not set. Setting nil or a blank value removes it.
    public subscript(key: String) -> String? {
        get { settings[key] }
        set {
            settings[key] = newValue.flatMap(SettingValues.nonEmpty)
            otherSettings[key] = nil
        }
    }

    /// Tolerant: a missing or blank kind is ``legacyKind``, settings that are
    /// not an object are dropped, and a setting that is not a string, or any
    /// other key, is kept for ``encode(to:)`` but not read.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: JSONKey.self)
        let kind = ((try? container.decodeIfPresent(String.self, forKey: JSONKey("kind"))) ?? nil).flatMap(SettingValues.nonEmpty)
        var values: [String: JSONValue] = [:]
        if case .object(let object)? = (try? container.decodeIfPresent(JSONValue.self, forKey: JSONKey("settings"))) ?? nil {
            values = object
        }
        let (strings, others) = SettingValues.split(values)
        self.init(kind: kind ?? Self.legacyKind, settings: strings)
        otherSettings = others
        for key in container.allKeys where key.stringValue != "kind" && key.stringValue != "settings" {
            if let value = try? container.decode(JSONValue.self, forKey: key) { otherKeys[key.stringValue] = value }
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: JSONKey.self)
        for (key, value) in otherKeys { try container.encode(value, forKey: JSONKey(key)) }
        try container.encode(kind, forKey: JSONKey("kind"))
        try container.encode(otherSettings.merging(settings.mapValues(JSONValue.string)) { $1 }, forKey: JSONKey("settings"))
    }
}

/// A memory engine: a ``BrainBackend`` that also says what it is called and
/// which settings a profile gives it. Register one in ``BrainEngines`` (the
/// live list is `LiveBrain` in ObserverLive) and profiles whose
/// ``BrainConnection/kind`` is its ``kind`` are routed to it.
///
/// The backend methods get the whole profile; the engine reads its settings
/// from ``Profile/brain``. A profile whose required settings are not all set
/// should get ``BrainNotConnected`` from ``BrainBackend/ingestor(for:)`` and
/// ``BrainBackend/searcher(for:)``, and `notConfigured` from ``BrainBackend/check(_:timeout:)``.
public protocol BrainEngine: BrainBackend {
    /// The engine's identifier in `config.json` (``BrainConnection/kind``), for
    /// example `gbrain`. Lowercase; it must not change once profiles use it.
    var kind: String { get }
    /// The name shown to the user, for example `gbrain`.
    var name: String { get }
    /// The settings a profile gives this engine, in the order they are shown.
    var settings: [ConnectionSetting] { get }
    /// Checks one setting's value and returns the form to store, for example a
    /// normalised URL. `value` is trimmed and not empty. Throws
    /// ``ObserverError/invalidValue(_:)`` with a message for the user.
    func normalize(_ value: String, for setting: ConnectionSetting) throws -> String
    /// Problems with the profiles that use this engine (all of them, so that an
    /// engine can refuse two profiles sharing one store), beyond a missing
    /// required setting, which ``BrainEngines`` reports. Each message names its
    /// profile as "profile <id>" or "profiles <a> and <b>".
    func issues(_ profiles: [Profile]) -> [String]
}

extension BrainEngine {
    /// ``name``, for every profile.
    public func name(for profile: Profile) -> String { name }

    /// The value unchanged.
    public func normalize(_ value: String, for setting: ConnectionSetting) throws -> String { value }

    /// None.
    public func issues(_ profiles: [Profile]) -> [String] { [] }

    /// True when every required setting of `connection` is set.
    public func isConnected(_ connection: BrainConnection) -> Bool {
        settings.allSatisfy { !$0.isRequired || connection[$0.key] != nil }
    }

    /// The setting with this key or alias.
    public func setting(_ key: String) -> ConnectionSetting? {
        settings.first { $0.key == key } ?? settings.first { $0.aliases.contains(key) }
    }
}

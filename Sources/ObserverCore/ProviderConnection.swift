import Foundation

/// Which inference provider the chat model or speech-to-text uses, and that
/// provider's settings. Stored in `config.json` as `llm` and `stt`:
/// `{"kind": "openai-compatible", "settings": {"baseURL": "http://127.0.0.1:11434/v1", "model": "…"}}`.
///
/// It has the shape of a profile's ``BrainConnection``: settings are plain
/// strings keyed by the provider's ``ConnectionSetting/key``, only the
/// provider knows what they mean, and whatever else the object holds (a
/// setting that is not a string, another key) is kept as written but not read,
/// so saving does not lose it, for a kind this build does not include as much
/// as for one it does.
///
/// Configuration files from before providers were named decode: an object
/// with neither `kind` nor `settings`, such as
/// `{"baseURL": "…", "model": "…", "apiKeyFile": "…"}`, is the
/// ``legacyKind`` provider with its keys as the settings. Saving writes the
/// new shape.
public struct ProviderConnection: Codable, Sendable, Equatable {
    /// The kind of `llm` and `stt` written before they named their provider:
    /// both were OpenAI-compatible endpoints.
    public static let legacyKind = "openai-compatible"

    /// The provider's ``InferenceProvider/kind``.
    public var kind: String
    /// The provider's settings by key. A setting that is not set has no entry; no value is empty.
    public private(set) var settings: [String: String]
    /// Settings whose value in the file is not a string, kept as written.
    private var otherSettings: [String: JSONValue] = [:]
    /// Keys other than `kind` and `settings`, kept as written.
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

    /// True when `object` (the `llm` or `stt` object as written) has the shape
    /// from before providers were named: neither `kind` nor `settings`.
    static func isLegacy(_ object: [String: JSONValue]) -> Bool {
        object["kind"] == nil && object["settings"] == nil
    }

    /// Tolerant: a legacy object's keys are its settings; otherwise a missing
    /// or blank kind is ``legacyKind``, settings that are not an object are
    /// dropped, and a setting that is not a string, or any other key, is kept
    /// for ``encode(to:)`` but not read.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: JSONKey.self)
        var object: [String: JSONValue] = [:]
        for key in container.allKeys {
            if let value = try? container.decode(JSONValue.self, forKey: key) { object[key.stringValue] = value }
        }
        if Self.isLegacy(object) {
            let (strings, others) = SettingValues.split(object)
            self.init(kind: Self.legacyKind, settings: strings)
            otherSettings = others
            return
        }
        var kind: String?
        if case .string(let value)? = object["kind"] { kind = SettingValues.nonEmpty(value) }
        var values: [String: JSONValue] = [:]
        if case .object(let settings)? = object["settings"] { values = settings }
        let (strings, others) = SettingValues.split(values)
        self.init(kind: kind ?? Self.legacyKind, settings: strings)
        otherSettings = others
        otherKeys = object.filter { $0.key != "kind" && $0.key != "settings" }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: JSONKey.self)
        for (key, value) in otherKeys { try container.encode(value, forKey: JSONKey(key)) }
        try container.encode(kind, forKey: JSONKey("kind"))
        try container.encode(otherSettings.merging(settings.mapValues(JSONValue.string)) { $1 }, forKey: JSONKey("settings"))
    }
}

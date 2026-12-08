import Foundation

/// One setting a memory engine needs for each profile, or an inference
/// provider needs for the chat model or speech-to-text, described so that the
/// Settings window, `observer profiles` and `observer config` can show and set
/// it without knowing the engine or provider.
public struct ConnectionSetting: Sendable, Equatable {
    /// The key in the connection's settings, for example `url`; also the key
    /// in `observer profiles set` and, after `llm.` or `stt.`, in `observer config set`.
    public var key: String
    /// The label in the Settings form, for example `gbrain server`.
    public var label: String
    /// An example value shown in an empty field.
    public var placeholder: String
    /// One or two sentences on where the value comes from; nil when the label says enough.
    public var help: String?
    /// True when the value is a path on this Mac (a leading `~` is allowed).
    public var isFilePath: Bool
    /// True when the connection does not work until it is set.
    public var isRequired: Bool
    /// Other keys the CLI accepts for this setting (for example older spellings).
    public var aliases: [String]
    /// True when the value names one of the models ``InferenceProvider/models(_:timeout:)``
    /// lists, so the Settings window offers them to pick from.
    public var isModel: Bool

    /// A setting; by default required, not a file path, not a model, with no help and no aliases.
    public init(
        key: String, label: String, placeholder: String = "", help: String? = nil, isFilePath: Bool = false,
        isRequired: Bool = true, aliases: [String] = [], isModel: Bool = false
    ) {
        self.key = key
        self.label = label
        self.placeholder = placeholder
        self.help = help
        self.isFilePath = isFilePath
        self.isRequired = isRequired
        self.aliases = aliases
        self.isModel = isModel
    }

    /// The label as it reads inside a sentence: "Credentials file" becomes
    /// "credentials file", while "URL" and "gbrain server" stay as they are.
    public var labelInSentence: String {
        let characters = Array(label)
        guard characters.count > 1, characters[0].isUppercase, characters[1].isLowercase else { return label }
        return characters[0].lowercased() + String(characters.dropFirst())
    }
}

/// What ``BrainConnection`` and ``ProviderConnection`` share about the
/// settings they store: values are trimmed strings, a blank one is not set,
/// and a value of another JSON type is kept as written but not read.
enum SettingValues {
    /// The trimmed value; nil when it is blank.
    static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Splits a settings object into its strings and the values of other
    /// types (to keep); a null is dropped.
    static func split(_ values: [String: JSONValue]) -> (strings: [String: String], others: [String: JSONValue]) {
        var strings: [String: String] = [:]
        var others: [String: JSONValue] = [:]
        for (key, value) in values {
            switch value {
            case .string(let string): strings[key] = string
            case .null: break
            default: others[key] = value
            }
        }
        return (strings, others)
    }
}

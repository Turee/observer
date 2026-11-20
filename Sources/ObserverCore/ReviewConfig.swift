import Foundation

/// Settings for the transcript review that runs between transcription and the
/// summary (`review` in `config.json`). Missing or malformed fields decode with
/// defaults.
public struct ReviewConfig: Codable, Sendable, Equatable {
    /// Review meetings' transcripts (on by default). When false, `reviewed` is
    /// done at once with a note and no glossary correction is applied.
    public var enabled: Bool
    /// Hours a session with open questions waits for the answers before it is
    /// summarised and sent anyway. 0 = never wait: the session goes on at once
    /// and the questions stay answerable (answers then update the page).
    public var autoIngestHours: Double
    /// The most questions one review may ask the user.
    public var maxQuestions: Int

    public static let defaultAutoIngestHours = 8.0
    public static let defaultMaxQuestions = 5

    public init(
        enabled: Bool = true, autoIngestHours: Double = defaultAutoIngestHours, maxQuestions: Int = defaultMaxQuestions
    ) {
        self.enabled = enabled
        self.autoIngestHours = autoIngestHours
        self.maxQuestions = maxQuestions
    }

    /// Seconds a session waits for answers; nil when it never waits.
    public var waitSeconds: TimeInterval? { autoIngestHours > 0 ? autoIngestHours * 3600 : nil }

    enum CodingKeys: String, CodingKey { case enabled, autoIngestHours, maxQuestions }

    public init(from decoder: any Decoder) throws {
        let defaults = ReviewConfig()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? defaults.enabled
        let hours = (try? container.decodeIfPresent(Double.self, forKey: .autoIngestHours)) ?? nil
        autoIngestHours = hours.flatMap { Self.hoursRange.contains($0) ? $0 : nil } ?? defaults.autoIngestHours
        let questions = (try? container.decodeIfPresent(Int.self, forKey: .maxQuestions)) ?? nil
        maxQuestions = questions.flatMap { Self.questionsRange.contains($0) ? $0 : nil } ?? defaults.maxQuestions
    }

    static let hoursRange = 0.0...720
    static let questionsRange = 0...20

    /// Keys accepted by ``set(key:value:)``, without the `review.` prefix.
    public static let settableKeys = ["enabled", "autoIngestHours", "maxQuestions"]

    /// Sets one of ``settableKeys`` from text.
    public mutating func set(key: String, value: String) throws {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch key {
        case "enabled":
            switch value.lowercased() {
            case "true", "yes", "1": enabled = true
            case "false", "no", "0": enabled = false
            default: throw ObserverError.invalidValue("review.enabled must be true or false")
            }
        case "autoIngestHours":
            guard let hours = Double(value), Self.hoursRange.contains(hours) else {
                throw ObserverError.invalidValue("review.autoIngestHours must be a number of hours from 0 to 720 (0 = never wait)")
            }
            autoIngestHours = hours
        case "maxQuestions":
            guard let count = Int(value), Self.questionsRange.contains(count) else {
                throw ObserverError.invalidValue("review.maxQuestions must be a whole number from 0 to 20")
            }
            maxQuestions = count
        default:
            throw ObserverError.invalidValue("unknown key review.\(key)")
        }
    }

    /// Problems with the values; empty when valid.
    func validate() -> [String] {
        var issues: [String] = []
        if !Self.hoursRange.contains(autoIngestHours) { issues.append("review.autoIngestHours must be in 0...720") }
        if !Self.questionsRange.contains(maxQuestions) { issues.append("review.maxQuestions must be in 0...20") }
        return issues
    }
}

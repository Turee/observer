import Foundation

/// Turns a transcript or a saved text thread into ``Notes`` with the local LLM.
///
/// Meetings up to ``singleCallWordLimit`` words are summarised in one call.
/// Longer ones, and any single call that is cut off (`finish_reason` "length")
/// or returns invalid JSON, go through map-reduce: the transcript is split on
/// line boundaries into parts of about ``chunkWords`` words, each part is
/// summarised with the meeting prompt plus a part note, and the partial notes
/// are merged with the reduce prompt. Calls are strictly sequential (the server
/// is shared and handles one request at a time). The meeting date is passed in
/// the prompt so relative dates ("huomenna", "ensi torstaina") resolve.
public struct Summarizer: Sendable {
    public let chat: any ChatCompleting
    public let prompts: PromptLibrary
    public var singleCallWordLimit: Int
    public var chunkWords: Int
    public var timeZone: TimeZone

    public init(
        chat: any ChatCompleting, prompts: PromptLibrary, singleCallWordLimit: Int = 25_000, chunkWords: Int = 3_000,
        timeZone: TimeZone = .current
    ) {
        self.chat = chat
        self.prompts = prompts
        self.singleCallWordLimit = singleCallWordLimit
        self.chunkWords = chunkWords
        self.timeZone = timeZone
    }

    /// The outcome of one summarisation, before it is wrapped in a ``NotesFile``.
    public struct Result: Sendable {
        public var notes: Notes
        public var mode: NotesFile.Mode
        public var parts: Int
        public var promptTokens: Int
        public var completionTokens: Int
        public var wallSeconds: Double
        public var fallbackReason: String?
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case truncated
        case invalidJSON(String)

        public var description: String {
            switch self {
            case .truncated: "the model's answer was cut off (finish_reason length)"
            case .invalidJSON(let detail): "the model's answer is not valid notes JSON: \(detail)"
            }
        }
    }

    /// Summarises a meeting transcript in the `[hh:mm:ss] Speaker: text` format.
    public func summarizeMeeting(
        transcript: String, meetingDate: Date, progress: @Sendable (String) -> Void = { _ in }
    ) async throws -> Result {
        let started = Date()
        let words = transcript.split(whereSeparator: \.isWhitespace).count
        if words <= singleCallWordLimit {
            progress("summarising \(words) words in one call")
            let user = prompts.user(.meeting, dateValues(meetingDate).merging(["TRANSCRIPT": transcript, "PART_NOTE": ""]) { $1 })
            do {
                let (notes, response) = try await call(system: prompts.system(.meeting), user: user)
                return Result(
                    notes: notes, mode: .single, parts: 1, promptTokens: response.promptTokens ?? 0,
                    completionTokens: response.completionTokens ?? 0, wallSeconds: Date().timeIntervalSince(started))
            } catch let failure as Failure {
                progress("single call failed (\(failure)); falling back to map-reduce")
                var result = try await mapReduce(transcript: transcript, meetingDate: meetingDate, progress: progress)
                result.fallbackReason = failure.description
                result.wallSeconds = Date().timeIntervalSince(started)
                return result
            }
        }
        progress("\(words) words is over the single-call limit of \(singleCallWordLimit); using map-reduce")
        var result = try await mapReduce(transcript: transcript, meetingDate: meetingDate, progress: progress)
        result.wallSeconds = Date().timeIntervalSince(started)
        return result
    }

    /// Summarises a saved thread or note with the Slack prompt. `referenceDate` is used
    /// when the text carries no `[yyyy-mm-dd ...]` message dates.
    public func summarizeThread(text: String, referenceDate: Date) async throws -> Result {
        let started = Date()
        let date = Self.firstMessageDate(in: text, timeZone: timeZone) ?? referenceDate
        let user = prompts.user(
            .slack, dateValues(date).merging(["TRANSCRIPT": text.trimmingCharacters(in: .whitespacesAndNewlines)]) { $1 })
        let (notes, response) = try await call(system: prompts.system(.slack), user: user)
        return Result(
            notes: notes, mode: .single, parts: 1, promptTokens: response.promptTokens ?? 0,
            completionTokens: response.completionTokens ?? 0, wallSeconds: Date().timeIntervalSince(started))
    }

    func mapReduce(transcript: String, meetingDate: Date, progress: @Sendable (String) -> Void) async throws -> Result {
        let parts = Self.split(transcript, chunkWords: chunkWords)
        var partial: [Notes] = []
        var promptTokens = 0
        var completionTokens = 0
        for (index, part) in parts.enumerated() {
            try Task.checkCancellation()
            progress("summarising part \(index + 1)/\(parts.count)")
            let note =
                "This is part \(index + 1) of \(parts.count) of a longer meeting. Extract only what is in this part; do not guess what the other parts contain."
            let user = prompts.user(.meeting, dateValues(meetingDate).merging(["TRANSCRIPT": part, "PART_NOTE": note]) { $1 })
            let (notes, response) = try await call(system: prompts.system(.meeting), user: user)
            partial.append(notes)
            promptTokens += response.promptTokens ?? 0
            completionTokens += response.completionTokens ?? 0
        }
        progress("merging \(parts.count) partial notes")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let joined = try partial.enumerated().map { index, notes in
            "<part \(index + 1)>\n\(String(decoding: try encoder.encode(notes), as: UTF8.self))\n</part \(index + 1)>"
        }.joined(separator: "\n")
        let user = prompts.user(.reduce, dateValues(meetingDate).merging(["PARTS": joined]) { $1 })
        let (notes, response) = try await call(system: prompts.system(.reduce), user: user)
        return Result(
            notes: notes, mode: .chunked, parts: parts.count, promptTokens: promptTokens + (response.promptTokens ?? 0),
            completionTokens: completionTokens + (response.completionTokens ?? 0), wallSeconds: 0)
    }

    private func call(system: String, user: String) async throws -> (Notes, ChatResponse) {
        let response = try await chat.complete(
            ChatRequest(messages: [.system(system), .user(user)], schema: prompts.schema))
        if response.finishReason == "length" { throw Failure.truncated }
        guard let content = response.content, let data = content.data(using: .utf8) else {
            throw Failure.invalidJSON("empty content")
        }
        do {
            return (try JSONDecoder().decode(Notes.self, from: data).sanitized(), response)
        } catch {
            throw Failure.invalidJSON(String(describing: error).prefix(300).description)
        }
    }

    /// `DATE` (YYYY-MM-DD) and `WEEKDAY` (Finnish, lower case) for the prompts, in ``timeZone``.
    public func dateValues(_ date: Date) -> [String: String] {
        ["DATE": Self.isoDay(date, timeZone: timeZone), "WEEKDAY": Self.finnishWeekday(date, timeZone: timeZone)]
    }

    public static func isoDay(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    public static func finnishWeekday(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let names = ["sunnuntai", "maanantai", "tiistai", "keskiviikko", "torstai", "perjantai", "lauantai"]
        return names[(calendar.component(.weekday, from: date) - 1) % 7]
    }

    /// Splits text on line boundaries into parts of at most `chunkWords` words
    /// (a single longer line becomes its own part).
    public static func split(_ text: String, chunkWords: Int) -> [String] {
        var parts: [String] = []
        var current: [Substring] = []
        var count = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let words = line.split(whereSeparator: \.isWhitespace).count
            if !current.isEmpty, count + words > chunkWords {
                parts.append(current.joined(separator: "\n"))
                current = []
                count = 0
            }
            current.append(line)
            count += words
        }
        if !current.isEmpty { parts.append(current.joined(separator: "\n")) }
        return parts
    }

    /// The date of the first `[yyyy-mm-dd ...]` message in a saved thread, at noon in `timeZone`.
    static func firstMessageDate(in text: String, timeZone: TimeZone) -> Date? {
        guard let match = text.firstMatch(of: /\[(\d{4})-(\d{2})-(\d{2})/) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(
            from: DateComponents(year: Int(match.1), month: Int(match.2), day: Int(match.3), hour: 12))
    }
}

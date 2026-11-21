import Foundation

// Hash-anchored lines ("hashline" editing) for the review chat.
//
// The agent sees the transcript and the summary as numbered lines, each with a
// short hash of its content: `12#KTBX|[00:03:15] Matti: ...`. To change a line
// it names the anchor (`12#KTBX`) and gives the new content; it never has to
// reproduce the old text. An anchor whose hash no longer matches the line is
// refused with the line as it is now, so an edit cannot land on text the agent
// has not seen.

/// One line as the agent sees it.
public struct HashLine: Sendable, Equatable {
    /// 1-based.
    public var number: Int
    public var hash: String
    public var content: String

    public init(number: Int, hash: String, content: String) {
        self.number = number
        self.hash = hash
        self.content = content
    }

    /// `12#KTBX`.
    public var anchor: String { "\(number)#\(hash)" }
    /// `12#KTBX|content`.
    public var rendered: String { "\(anchor)|\(content)" }

    /// Letters that do not read as words or digits next to the line number.
    static let alphabet = Array("ZPMQVRWSNKTXJBYH")
    public static let hashLength = 4

    /// A 4-letter hash of `text` (FNV-1a, whitespace runs taken as one space).
    public static func hash(of text: String) -> String {
        let normalized = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var value: UInt32 = 2_166_136_261
        for byte in normalized.utf8 {
            value ^= UInt32(byte)
            value = value &* 16_777_619
        }
        // Fold the high bits in: the low 16 bits pick the letters.
        value ^= value >> 16
        return String((0..<hashLength).map { alphabet[Int((value >> (UInt32($0) * 4)) & 0xF)] })
    }

    /// The lines of `contents`, numbered from 1 and hashed. `salt` gives lines
    /// with the same content different hashes (a transcript line's start time).
    public static func number(_ contents: [String], salt: (Int) -> String = { _ in "" }) -> [HashLine] {
        contents.enumerated().map { index, content in
            HashLine(number: index + 1, hash: hash(of: salt(index) + content), content: content)
        }
    }
}

/// An anchor as the agent gave it.
public struct LineAnchor: Sendable, Equatable {
    public var number: Int
    public var hash: String

    /// Parses `12#KTBX`. Tolerant of what a model adds: spaces, lowercase, the
    /// rest of the line after `|`, quotes or backticks around it.
    public init(_ text: String) throws {
        var token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let bar = token.firstIndex(of: "|") { token = String(token[..<bar]) }
        token = token.trimmingCharacters(in: CharacterSet(charactersIn: "`\"' "))
        let parts = token.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let number = Int(parts[0].trimmingCharacters(in: .whitespaces)), number > 0 else {
            throw ObserverError.invalidValue(
                "\"\(text)\" is not an anchor: give the part before the | of a line, such as 12#KTBX")
        }
        let hash = parts[1].trimmingCharacters(in: .whitespaces).uppercased()
        guard hash.count == HashLine.hashLength, hash.allSatisfy({ HashLine.alphabet.contains($0) }) else {
            throw ObserverError.invalidValue(
                "\"\(text)\" is not an anchor: give the part before the | of a line, such as 12#KTBX")
        }
        self.number = number
        self.hash = hash
    }

    /// The index in `lines` this anchor names.
    ///
    /// The line with that number must have that hash. When it does not, but
    /// exactly one line has the hash, the line moved (lines were added or
    /// removed above it) and that one is meant. Otherwise the anchor is stale:
    /// the error shows the line as it is now.
    public func resolve(in lines: [HashLine], what: String) throws -> Int {
        if lines.indices.contains(number - 1), lines[number - 1].hash == hash { return number - 1 }
        let moved = lines.indices.filter { lines[$0].hash == hash }
        if moved.count == 1 { return moved[0] }
        guard lines.indices.contains(number - 1) else {
            throw ObserverError.invalidValue(
                "there is no line \(number) in \(what) (it has \(lines.count) line(s)); use an anchor as shown")
        }
        throw ObserverError.invalidValue(
            "anchor \(number)#\(hash) is stale: line \(number) of \(what) is now `\(lines[number - 1].rendered)`. "
                + "Use the anchor shown there if that is the line you mean")
    }
}

/// One change to a hash-anchored line.
public struct LineEdit: Sendable, Equatable {
    public enum Operation: String, Sendable, Equatable {
        /// The line gets `text` as its new content.
        case replace
        /// The line is removed.
        case delete
        /// `text` becomes a new line (no anchor).
        case add
    }

    public var operation: Operation
    /// `12#KTBX`; empty for `add`.
    public var anchor: String
    public var text: String

    public init(_ operation: Operation, anchor: String = "", text: String = "") {
        self.operation = operation
        self.anchor = anchor
        self.text = text
    }
}

// MARK: The transcript

extension Transcript {
    /// The transcript as hash-anchored lines, one per segment:
    /// `[HH:MM:SS] Speaker: text`. The hash covers the exact start time too, so
    /// two identical lines ("Joo.") have different anchors.
    public func hashLines() -> [HashLine] {
        HashLine.number(segments.map(Self.lineContent)) { index in "\(segments[index].start)|" }
    }

    static func linePrefix(_ segment: TranscriptSegment) -> String {
        "[\(clock(segment.start))] \(anchorName(segment.speaker)): "
    }

    static func lineContent(_ segment: TranscriptSegment) -> String { linePrefix(segment) + oneLine(segment.text) }

    /// Replaces the text of the lines `edits` name. Every anchor is checked
    /// before anything changes; a line can be edited once. The time and the
    /// speaker of a line stay (a `[time] Speaker:` prefix the agent copied into
    /// the new text is taken off). Returns the indices of the changed segments.
    public mutating func apply(_ edits: [LineEdit]) throws -> [Int] {
        guard !edits.isEmpty else { throw ObserverError.invalidValue("no edits were given") }
        let lines = hashLines()
        var texts: [Int: String] = [:]
        for edit in edits {
            guard edit.operation == .replace else {
                throw ObserverError.invalidValue(
                    "transcript lines can only be replaced: a line is a stretch of the recording, so none is added or deleted")
            }
            let index = try LineAnchor(edit.anchor).resolve(in: lines, what: "the transcript")
            guard texts[index] == nil else {
                throw ObserverError.invalidValue("line \(index + 1) is edited twice in one call; give it once")
            }
            var text = Self.oneLine(edit.text)
            for prefix in [Self.linePrefix(segments[index]), "[\(Self.clock(segments[index].start))] "]
            where text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count))
            }
            text = text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else {
                throw ObserverError.invalidValue("the new text of line \(index + 1) is empty; a transcript line cannot be deleted")
            }
            texts[index] = text
        }
        let changed = texts.keys.sorted().filter { segments[$0].text != texts[$0] }
        for index in changed { segments[index].text = texts[index] ?? segments[index].text }
        return changed
    }
}

// MARK: The summary

/// The summary (``Notes``) as editable lines, one item per line:
///
///     title: Weekly sync
///     summary: The team went through the release.
///     decision: Ship on Friday | rationale: the fix is in
///     action: Send the report | owner: Matti | due: ensi perjantai | date: 2026-11-27
///     question: Who owns the migration?
///     person: Matti Virtanen | role: backend lead
///     topic: Billforge
///
/// The fields after ` | ` are optional. A line parses back to the item it was
/// rendered from, so an edit is "the line as it should read".
public enum NotesLines {
    public enum Item: Sendable, Equatable {
        case title(String)
        case summary(String)
        case decision(Notes.Decision)
        case action(Notes.ActionItem)
        case question(String)
        case person(Notes.Person)
        case topic(String)

        var kind: String {
            switch self {
            case .title: "title"
            case .summary: "summary"
            case .decision: "decision"
            case .action: "action"
            case .question: "question"
            case .person: "person"
            case .topic: "topic"
            }
        }

        /// Where the kind's section comes in the summary.
        var order: Int { NotesLines.kinds.firstIndex(of: kind) ?? 0 }

        public var line: String {
            func field(_ name: String, _ value: String?) -> String {
                guard let value = value.map(NotesLines.oneLine), !value.isEmpty else { return "" }
                return " | \(name): \(value)"
            }
            switch self {
            case .title(let text), .summary(let text), .question(let text), .topic(let text):
                return "\(kind): \(NotesLines.oneLine(text))"
            case .decision(let decision):
                return "decision: \(NotesLines.oneLine(decision.decision))" + field("rationale", decision.rationale)
            case .action(let item):
                return "action: \(NotesLines.oneLine(item.task))" + field("owner", item.owner) + field("due", item.dueText)
                    + field("date", item.dueDate)
            case .person(let person):
                return "person: \(NotesLines.oneLine(person.name))" + field("role", person.role)
            }
        }
    }

    /// How many lines an edit replaced, deleted and added.
    public struct Counts: Sendable, Equatable {
        public var replaced = 0
        public var deleted = 0
        public var added = 0
        public var total: Int { replaced + deleted + added }
    }

    /// The kinds of line, in the order of their sections.
    public static let kinds = ["title", "summary", "decision", "action", "question", "person", "topic"]
    static let fields: [String: [String]] = [
        "decision": ["rationale"], "action": ["owner", "due", "date"], "person": ["role"],
    ]
    /// The line formats, for the agent and for error messages.
    public static let syntax = """
        title: <text>
        summary: <one paragraph>
        decision: <text> | rationale: <text>
        action: <task> | owner: <name> | due: <as said> | date: <YYYY-MM-DD>
        question: <an open question>
        person: <name> | role: <role>
        topic: <text>
        """

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// The notes as items, in the order the summary shows them.
    public static func items(_ notes: Notes) -> [Item] {
        var items: [Item] = [.title(notes.title)]
        items += paragraphs(notes.summary).map(Item.summary)
        items += notes.decisions.map(Item.decision)
        items += notes.actionItems.map(Item.action)
        items += notes.openQuestions.map(Item.question)
        items += notes.people.map(Item.person)
        items += notes.projects.map(Item.topic)
        return items
    }

    static func paragraphs(_ summary: String) -> [String] {
        summary.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The notes as hash-anchored lines.
    public static func hashLines(_ notes: Notes) -> [HashLine] { HashLine.number(items(notes).map(\.line)) }

    /// Parses one line (`kind: text | field: value`).
    public static func parse(_ line: String) throws -> Item {
        let text = oneLine(line)
        guard let colon = text.firstIndex(of: ":") else { throw malformed(line, "it does not start with a kind") }
        let kind = text[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        guard kinds.contains(kind) else { throw malformed(line, "\"\(kind)\" is not a kind of line") }
        var rest = String(text[text.index(after: colon)...])
        var values: [String: String] = [:]
        // Fields are split off from the end, at ` | name: ` for the names this kind has.
        let names = fields[kind] ?? []
        while let marker = names.compactMap({ name -> (Range<String.Index>, String)? in
            rest.range(of: " | \(name): ", options: [.backwards, .caseInsensitive]).map { ($0, name) }
        }).max(by: { $0.0.lowerBound < $1.0.lowerBound }) {
            let value = rest[marker.0.upperBound...].trimmingCharacters(in: .whitespaces)
            guard values[marker.1] == nil else { throw malformed(line, "\"\(marker.1)\" is given twice") }
            values[marker.1] = value
            rest = String(rest[..<marker.0.lowerBound])
        }
        let main = rest.trimmingCharacters(in: .whitespaces)
        guard !main.isEmpty else { throw malformed(line, "it has no text after \"\(kind):\"") }
        func value(_ name: String) -> String? { values[name].flatMap { $0.isEmpty ? nil : $0 } }
        switch kind {
        case "title": return .title(main)
        case "summary": return .summary(main)
        case "decision": return .decision(.init(decision: main, rationale: value("rationale")))
        case "action":
            if let date = value("date"), date.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) == nil {
                throw malformed(line, "the date \"\(date)\" is not YYYY-MM-DD")
            }
            return .action(.init(task: main, owner: value("owner"), dueText: value("due"), dueDate: value("date")))
        case "question": return .question(main)
        case "person": return .person(.init(name: main, role: value("role")))
        default: return .topic(main)
        }
    }

    private static func malformed(_ line: String, _ why: String) -> ObserverError {
        .invalidValue("\"\(oneLine(line))\" is not a summary line: \(why). The line formats:\n\(syntax)")
    }

    /// Applies `edits` to `notes`. Every anchor and line is checked before
    /// anything changes; a line can be edited once. A replaced line keeps its
    /// kind and place; an added line goes to the end of its kind's section. The
    /// title cannot be added or deleted, and one summary paragraph must stay.
    /// Returns how many lines were replaced, deleted and added.
    public static func apply(_ edits: [LineEdit], to notes: inout Notes) throws -> Counts {
        guard !edits.isEmpty else { throw ObserverError.invalidValue("no edits were given") }
        let original = items(notes)
        let lines = HashLine.number(original.map(\.line))
        var replacements: [Int: Item] = [:]
        var deletions = Set<Int>()
        var additions: [Item] = []
        for edit in edits {
            switch edit.operation {
            case .add:
                let item = try parse(edit.text)
                if case .title = item { throw ObserverError.invalidValue("the summary has one title; replace its line instead") }
                additions.append(item)
            case .replace, .delete:
                let index = try LineAnchor(edit.anchor).resolve(in: lines, what: "the summary")
                guard replacements[index] == nil, !deletions.contains(index) else {
                    throw ObserverError.invalidValue("line \(index + 1) is edited twice in one call; give it once")
                }
                if edit.operation == .delete {
                    if case .title = original[index] { throw ObserverError.invalidValue("the title cannot be deleted; replace it") }
                    deletions.insert(index)
                } else {
                    let item = try parse(edit.text)
                    guard item.kind == original[index].kind else {
                        throw ObserverError.invalidValue(
                            "line \(index + 1) is a \(original[index].kind) line and stays one; "
                                + "to change the kind, delete it and add a \(item.kind) line")
                    }
                    replacements[index] = item
                }
            }
        }
        var result = original.enumerated().compactMap { index, item in
            deletions.contains(index) ? nil : (replacements[index] ?? item)
        }
        for item in additions {
            let after = result.lastIndex { $0.order <= item.order } ?? result.count - 1
            result.insert(item, at: after + 1)
        }
        let summary = result.compactMap { item -> String? in if case .summary(let text) = item { text } else { nil } }
        guard !summary.isEmpty else { throw ObserverError.invalidValue("the summary needs at least one summary line") }

        var updated = notes
        for item in result { if case .title(let text) = item { updated.title = text } }
        // The paragraphs are joined again only when one changed, so untouched text keeps its line breaks.
        if summary != paragraphs(notes.summary) { updated.summary = summary.joined(separator: "\n\n") }
        updated.decisions = result.compactMap { if case .decision(let value) = $0 { value } else { nil } }
        updated.actionItems = result.compactMap { if case .action(let value) = $0 { value } else { nil } }
        updated.openQuestions = result.compactMap { if case .question(let value) = $0 { value } else { nil } }
        updated.people = result.compactMap { if case .person(let value) = $0 { value } else { nil } }
        updated.projects = result.compactMap { if case .topic(let value) = $0 { value } else { nil } }
        let changed = replacements.filter { original[$0.key] != $0.value }.count
        notes = updated
        return Counts(replaced: changed, deleted: deletions.count, added: additions.count)
    }
}

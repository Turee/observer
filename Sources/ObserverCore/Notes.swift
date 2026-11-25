import Foundation

/// Structured notes produced by the summariser; mirrors `schema.json`.
public struct Notes: Codable, Sendable, Equatable {
    public struct Decision: Codable, Sendable, Equatable {
        public var decision: String
        public var rationale: String?

        public init(decision: String, rationale: String? = nil) {
            self.decision = decision
            self.rationale = rationale
        }
    }

    public struct ActionItem: Codable, Sendable, Equatable {
        public var task: String
        /// The responsible person as named in the source; "Minä" is the user; nil when not stated.
        public var owner: String?
        public var dueText: String?
        /// ISO date (YYYY-MM-DD) resolved by the model from the meeting date; a hint, not a fact.
        public var dueDate: String?

        public init(task: String, owner: String? = nil, dueText: String? = nil, dueDate: String? = nil) {
            self.task = task
            self.owner = owner
            self.dueText = dueText
            self.dueDate = dueDate
        }

        enum CodingKeys: String, CodingKey {
            case task, owner
            case dueText = "due_text"
            case dueDate = "due_date"
        }
    }

    public struct Person: Codable, Sendable, Equatable {
        public var name: String
        public var role: String?

        public init(name: String, role: String? = nil) {
            self.name = name
            self.role = role
        }
    }

    public var title: String
    public var summary: String
    public var decisions: [Decision]
    public var actionItems: [ActionItem]
    public var openQuestions: [String]
    public var people: [Person]
    public var projects: [String]

    public init(
        title: String, summary: String, decisions: [Decision] = [], actionItems: [ActionItem] = [],
        openQuestions: [String] = [], people: [Person] = [], projects: [String] = []
    ) {
        self.title = title
        self.summary = summary
        self.decisions = decisions
        self.actionItems = actionItems
        self.openQuestions = openQuestions
        self.people = people
        self.projects = projects
    }

    enum CodingKeys: String, CodingKey {
        case title, summary, decisions, people, projects
        case actionItems = "action_items"
        case openQuestions = "open_questions"
    }

    /// The anonymous label of the system track; never a person or an owner.
    public static let othersLabel = "Muut"
    /// The prompts' label for the user.
    public static let userLabel = "Minä"

    /// A speaker label that names nobody: "Muut", or an unnamed diarized voice ("Puhuja 3").
    static func isAnonymousLabel(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespaces)
        return name.caseInsensitiveCompare(othersLabel) == .orderedSame || name.wholeMatch(of: /(?i)puhuja\s*\d+/) != nil
    }

    /// Applies the safety nets the evaluation showed are needed: an owner "Muut"
    /// becomes nil (a "Puhuja N" owner stays, so naming that speaker names the
    /// owner), anonymous labels and "Minä" are removed from people, empty strings
    /// become nil, and a `due_date` that is not `YYYY-MM-DD` is dropped.
    public func sanitized() -> Notes {
        func clean(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
        var copy = self
        copy.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.actionItems = actionItems.map { item in
            var item = item
            item.owner = clean(item.owner).flatMap { $0.caseInsensitiveCompare(Self.othersLabel) == .orderedSame ? nil : $0 }
            item.dueText = clean(item.dueText)
            item.dueDate = clean(item.dueDate).flatMap { $0.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) == nil ? nil : $0 }
            return item
        }
        copy.decisions = decisions.filter { !Self.isPlaceholder($0.decision) }
            .map { Decision(decision: $0.decision, rationale: clean($0.rationale)) }
        copy.actionItems.removeAll { Self.isPlaceholder($0.task) }
        copy.people = people.filter {
            let name = $0.name.trimmingCharacters(in: .whitespaces)
            return !name.isEmpty && name != Self.userLabel && !Self.isAnonymousLabel(name)
        }.map { Person(name: $0.name.trimmingCharacters(in: .whitespaces), role: clean($0.role)) }
        copy.openQuestions = openQuestions.compactMap(clean)
        copy.projects = projects.compactMap(clean)
        return copy
    }

    /// A model's way of saying "none", such as "No decisions were made." or the
    /// Finnish "Ei kirjattuja päätöksiä.", which must not be stored as an item.
    static func isPlaceholder(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "-"
            || trimmed.wholeMatch(
                of: /(?i)(ei|no)\s+(kirjattuja\s+|tehtyjä\s+|erityisiä\s+|uusia\s+|recorded\s+)?(päätöksiä|tehtäviä|toimenpiteitä|decisions|action items)\.?/
            ) != nil
            || trimmed.wholeMatch(
                of: /(?i)(none|n\/a|no\s+(explicit\s+|specific\s+|new\s+|clear\s+)?(decisions|action items|tasks)(\s+(were|was)\s+(made|recorded|identified|assigned|mentioned|agreed))?)\.?/
            ) != nil
    }

    /// Notes for a recording in which no speech was recognised (no model call is made).
    public static func empty(title: String) -> Notes {
        Notes(title: title.isEmpty ? "Recording without speech" : title, summary: "No speech was recognised in the recording.")
    }
}

/// The contents of `notes.json`: the notes plus how they were made.
public struct NotesFile: Codable, Sendable, Equatable {
    public static let fileName = "notes.json"
    public static let summaryFileName = "summary.md"

    public enum Mode: String, Codable, Sendable {
        /// One model call.
        case single
        /// Map-reduce over transcript parts.
        case chunked
        /// No speech, no model call.
        case empty
    }

    public var version = 1
    public var sessionID: SessionID
    public var kind: SessionKind
    public var mode: Mode
    public var model: String?
    /// The date the prompt resolved relative dates against (YYYY-MM-DD).
    public var referenceDate: String
    public var parts: Int
    public var promptTokens: Int
    public var completionTokens: Int
    public var wallSeconds: Double
    /// Why a single call was abandoned for map-reduce, when it was.
    public var fallbackReason: String?
    public var notes: Notes

    public init(
        sessionID: SessionID, kind: SessionKind, mode: Mode, model: String?, referenceDate: String, parts: Int,
        promptTokens: Int, completionTokens: Int, wallSeconds: Double, fallbackReason: String? = nil, notes: Notes
    ) {
        self.sessionID = sessionID
        self.kind = kind
        self.mode = mode
        self.model = model
        self.referenceDate = referenceDate
        self.parts = parts
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.wallSeconds = wallSeconds
        self.fallbackReason = fallbackReason
        self.notes = notes
    }

    public static func load(from directory: URL) throws -> NotesFile {
        let url = directory.appending(path: fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw ObserverError.notFound("\(url.path) does not exist")
        }
        return try JSONDecoder().decode(NotesFile.self, from: data)
    }

    /// Writes `notes.json` and the human-readable `summary.md`.
    public func write(to directory: URL, userDisplayName: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try writeAtomically(try encoder.encode(self), to: directory.appending(path: Self.fileName))
        try writeAtomically(
            Data(NotesRenderer(userDisplayName: userDisplayName).summaryMarkdown(notes).utf8),
            to: directory.appending(path: Self.summaryFileName))
    }
}

/// Renders notes as Finnish Markdown sections (used by `summary.md` and the gbrain pages).
public struct NotesRenderer: Sendable {
    public var userDisplayName: String

    public init(userDisplayName: String) { self.userDisplayName = userDisplayName }

    /// "Minä" (the prompts' name for the user) shown as the user's display name.
    public func displayName(_ name: String) -> String { name == Notes.userLabel ? userDisplayName : name }

    public func summaryMarkdown(_ notes: Notes) -> String {
        var lines = ["# \(notes.title)", ""]
        lines += sections(notes, includePeople: true)
        return lines.joined(separator: "\n") + "\n"
    }

    /// `## Summary`, then, when present, `## Decisions`, `## Action items`, open questions, people and projects.
    public func sections(_ notes: Notes, includePeople: Bool) -> [String] {
        var lines = ["## Summary", notes.summary.isEmpty ? "-" : notes.summary, ""]
        // Empty sections are left out, so no placeholder text reads like a decision.
        if !notes.decisions.isEmpty {
            lines.append("## Decisions")
            lines += notes.decisions.map { decision in
                "- \(decision.decision)" + (decision.rationale.map { " (rationale: \($0))" } ?? "")
            }
            lines.append("")
        }
        if !notes.actionItems.isEmpty {
            lines.append("## Action items")
            lines += notes.actionItems.map(actionLine)
            lines.append("")
        }
        if !notes.openQuestions.isEmpty {
            lines.append("## Open questions")
            lines += notes.openQuestions.map { "- \($0)" }
            lines.append("")
        }
        if includePeople, !notes.people.isEmpty {
            lines.append("## People")
            lines += notes.people.map { "- \($0.name)" + ($0.role.map { " (\($0))" } ?? "") }
            lines.append("")
        }
        if !notes.projects.isEmpty {
            lines.append("## Topics")
            lines += notes.projects.map { "- \($0)" }
            lines.append("")
        }
        return lines
    }

    func actionLine(_ item: Notes.ActionItem) -> String {
        var line = "- [ ] "
        if let owner = item.owner { line += "\(displayName(owner)): " }
        line += item.task
        switch (item.dueText, item.dueDate) {
        case let (text?, date?): line += " (due: \(text), \(date))"
        case let (text?, nil): line += " (due: \(text))"
        case let (nil, date?): line += " (due \(date))"
        case (nil, nil): break
        }
        return line
    }
}

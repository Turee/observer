import CryptoKit
import Foundation

/// A gbrain page ready to be written: its slug and complete Markdown with frontmatter.
public struct BrainPage: Sendable, Equatable {
    public var slug: String
    public var markdown: String
}

/// Renders sessions as gbrain pages with stable slugs.
///
/// Slugs (always lower case, `[a-z0-9-/]`):
/// - meeting: `meetings/<YYYY-MM-DD>-<title slug, ≤60>-<first 6 hex of sha256(session id)>`
/// - saved Slack thread: `slack/saved/<YYYY-MM-DD>-<title slug>-<hash>` (channel and thread ids are
///   usually unknown, and one page per thread never collides with gbrain's per-day Slack pages)
/// - note: `notes/<YYYY-MM-DD>-<title slug>-<hash>`
///
/// The date is the session start in ``timeZone`` (for a saved thread, the first message's day). The pipeline stores the slug
/// in `meta.json` on first ingestion and reuses it, so a later change of the
/// title (for example after re-summarising) still updates the same page.
public struct PageRenderer: Sendable {
    public var userDisplayName: String
    public var timeZone: TimeZone

    public init(userDisplayName: String, timeZone: TimeZone = .current) {
        self.userDisplayName = userDisplayName
        self.timeZone = timeZone
    }

    // MARK: Slugs

    /// The slug prefix Observer writes a session kind under (`meetings/`,
    /// `slack/saved/`, `notes/`). A credential's slug fence must cover it.
    public static func slugRoot(for kind: SessionKind) -> String {
        switch kind {
        case .meeting: "meetings/"
        case .slackThread: "slack/saved/"
        case .note: "notes/"
        }
    }

    /// The slug for a session. For a saved thread, pass its `source` text so the
    /// date is the first message's day when the text has `[yyyy-mm-dd ...]` lines.
    public func slug(for meta: SessionMeta, title: String, source: String? = nil) -> String {
        let fallback: String
        switch meta.kind {
        case .meeting: fallback = "kokous"
        case .slackThread: fallback = "ketju"
        case .note: fallback = "muistiinpano"
        }
        let prefix = Self.slugRoot(for: meta.kind)
        let titleSlug = Self.slugify(title, maxLength: 60)
        let date = source.flatMap { Self.parseMessages($0).first?.day } ?? day(meta.startedAt)
        return "\(prefix)\(date)-\(titleSlug.isEmpty ? fallback : titleSlug)-\(Self.shortHash(meta.id.rawValue))"
    }

    /// Lower-case ASCII slug: Finnish and other accents folded (ä→a, ö→o, å→a),
    /// other characters replaced by '-', cut at a word boundary to `maxLength`.
    public static func slugify(_ text: String, maxLength: Int) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        var slug = ""
        var pendingHyphen = false
        for scalar in folded.unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
                if pendingHyphen, !slug.isEmpty { slug.append("-") }
                pendingHyphen = false
                slug.unicodeScalars.append(scalar)
            } else {
                pendingHyphen = true
            }
        }
        guard slug.count > maxLength else { return slug }
        let cut = String(slug.prefix(maxLength))
        if let hyphen = cut.lastIndex(of: "-"), cut.distance(from: cut.startIndex, to: hyphen) >= maxLength / 2 {
            return String(cut[..<hyphen])
        }
        return cut.hasSuffix("-") ? String(cut.dropLast()) : cut
    }

    public static func shortHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Pages

    /// The page title: the session's own title when it has one, else the notes' title.
    public func title(meta: SessionMeta, notes: Notes) -> String {
        let own = meta.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return own.isEmpty ? notes.title : own
    }

    /// A `type: meeting` page: frontmatter, summary, decisions, action items, and the transcript.
    public func meetingPage(
        meta: SessionMeta, notes: Notes, transcript: Transcript, slug: String
    ) -> BrainPage {
        let title = title(meta: meta, notes: notes)
        let duration = durationMinutes(meta)
        let attendees = transcript.speakers.filter { Self.isNamedPerson($0, userDisplayName: userDisplayName) }
        var front: [String] = [
            "type: meeting",
            "title: \(Self.yaml(title))",
            "date: \(day(meta.startedAt))",
            "started_at: \(Self.yaml(timestamp(meta.startedAt)))",
            "duration_min: \(duration)",
        ]
        if !attendees.isEmpty { front.append("attendees: [\(attendees.map(Self.yaml).joined(separator: ", "))]") }
        front += [
            "language: fi",
            "connector: observer",
            "observer_id: \(Self.yaml(meta.id.rawValue))",
            "audio_tracks: [\(meta.tracks.map(\.role.rawValue).joined(separator: ", "))]",
            "tags: [observer]",
        ]

        let renderer = NotesRenderer(userDisplayName: userDisplayName)
        var body = ["# \(title)", ""]
        var header = "**Date:** \(day(meta.startedAt)) \(clock(meta.startedAt)) (\(timeZone.identifier)) · **Duration:** \(duration) min"
        if !attendees.isEmpty {
            header +=
                "\n**Attendees:** "
                + attendees.map { "[[people/\(Self.slugify($0, maxLength: 80))|\($0)]]" }.joined(separator: ", ")
        }
        body += [header, ""]
        body += renderer.sections(notes, includePeople: true)
        body.append("## Transcript")
        let lines = transcript.markdown().trimmingCharacters(in: .newlines)
        body.append(lines.isEmpty ? "_Ei tunnistettua puhetta._" : lines)
        return BrainPage(slug: slug, markdown: Self.document(front: front, body: body))
    }

    /// A saved-thread page (`type: slack`) or a note (`type: note`) with the source text.
    public func textPage(meta: SessionMeta, notes: Notes, source: String, slug: String) -> BrainPage {
        let title = title(meta: meta, notes: notes)
        let messages = Self.parseMessages(source)
        let date = messages.first.map(\.day) ?? day(meta.startedAt)
        var front: [String] = [
            "type: \(meta.kind == .slackThread ? "slack" : "note")",
            "title: \(Self.yaml(title))",
            "date: \(date)",
            "timezone: \(Self.yaml(timeZone.identifier))",
            "connector: observer",
            "observer_id: \(Self.yaml(meta.id.rawValue))",
        ]
        // Threads pasted without timestamps ("Name: text") still count their messages.
        let authors = messages.isEmpty ? Self.untimedAuthors(source) : messages.map(\.author)
        let participants = Self.unique(authors)
        if meta.kind == .slackThread {
            if !participants.isEmpty { front.append("participants: [\(participants.map(Self.yaml).joined(separator: ", "))]") }
            if !authors.isEmpty { front.append("messages: \(authors.count)") }
        }
        front.append("tags: [observer]")

        var body = ["# \(title)", ""]
        if meta.kind == .slackThread {
            body += [
                "**Day:** \(date) (\(timeZone.identifier))" + (authors.isEmpty ? "" : " · **Messages:** \(authors.count)"), "",
            ]
        } else {
            body += ["**Saved:** \(day(meta.startedAt)) \(clock(meta.startedAt)) (\(timeZone.identifier))", ""]
        }
        body += NotesRenderer(userDisplayName: userDisplayName).sections(notes, includePeople: true)
        if meta.kind == .slackThread {
            body.append("## Messages")
            body.append(Self.renderMessages(source))
        } else {
            body.append("## Text")
            body.append(source.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return BrainPage(slug: slug, markdown: Self.document(front: front, body: body))
    }

    // MARK: Helpers

    struct Message: Equatable {
        var day: String
        var time: String
        var author: String
        var text: String
    }

    /// Lines in the `[yyyy-mm-dd hh:mm] Name: text` format of saved threads.
    static func parseMessages(_ source: String) -> [Message] {
        source.split(separator: "\n").compactMap { line in
            guard let match = line.wholeMatch(of: /\s*\[(\d{4}-\d{2}-\d{2})\s+(\d{1,2}:\d{2})\]\s*([^:]{1,80}):\s?(.*)/)
            else { return nil }
            return Message(
                day: String(match.1), time: String(match.2), author: String(match.3).trimmingCharacters(in: .whitespaces),
                text: String(match.4))
        }
    }

    /// Authors of `Name: text` and `[hh:mm] Name: text` lines (a thread pasted
    /// without dates, or read from a screenshot that shows only times); a name
    /// is at most 40 characters and contains no digits, brackets or URL.
    static func untimedAuthors(_ source: String) -> [String] {
        source.split(separator: "\n").compactMap { line in
            guard let match = line.wholeMatch(of: /\s*(?:\[\d{1,2}:\d{2}\]\s*)?([^:\[\]\d\/]{1,40}):\s+\S.*/)
            else { return nil }
            let name = String(match.1).trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : name
        }
    }

    /// Message lines in gbrain's anchor style `**Name** (yyyy-mm-dd hh:mm): text`; other lines unchanged.
    static func renderMessages(_ source: String) -> String {
        source.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                guard let message = parseMessages(String(line)).first else { return String(line) }
                return "**\(Transcript.anchorName(message.author))** (\(message.day) \(message.time)): \(message.text)"
            }.joined(separator: "\n")
    }

    /// Speakers that name a person: not the anonymous "Muut", the user's own
    /// label, or a generic "Puhuja N".
    static func isNamedPerson(_ name: String, userDisplayName: String) -> Bool {
        let generic = [TranscriptAssembler.othersLabel, Notes.userLabel, userDisplayName]
        return !generic.contains(name) && name.wholeMatch(of: /(?i)(puhuja|speaker)\s*\d*/) == nil
    }

    static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    static func document(front: [String], body: [String]) -> String {
        "---\n" + front.joined(separator: "\n") + "\n---\n\n" + body.joined(separator: "\n")
            .trimmingCharacters(in: .newlines) + "\n"
    }

    /// A YAML double-quoted scalar (JSON string syntax, which YAML accepts).
    static func yaml(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    func durationMinutes(_ meta: SessionMeta) -> Int {
        let fromTracks = meta.tracks.map { $0.startOffsetSeconds + $0.durationSeconds }.max() ?? 0
        let fromDates = meta.endedAt.map { $0.timeIntervalSince(meta.startedAt) } ?? 0
        return max(1, Int((max(fromTracks, fromDates) / 60).rounded()))
    }

    func day(_ date: Date) -> String { format(date, "yyyy-MM-dd") }
    func clock(_ date: Date) -> String { format(date, "HH:mm") }
    func timestamp(_ date: Date) -> String { format(date, "yyyy-MM-dd'T'HH:mm:ssxxx") }

    private func format(_ date: Date, _ pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}

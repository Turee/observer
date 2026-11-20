import Foundation

/// Replaces a misrecognised term with the right one in free text, the way a
/// careful person would with search and replace on a Finnish transcript.
///
/// Matching rules:
/// - Letter case is ignored (`kuperneetes`, `Kuperneetes` and `KUPERNEETES` all match).
/// - The term must start a word: it never matches inside a longer word
///   (`ala` does not touch `palaa`), and a closed compound that ends in the term
///   (`tuotantokuperneetes`) is left alone.
/// - The term must end a word, except for an inflection ending glued to it.
///   A hyphen ends a word, so a hyphenated compound keeps its tail:
///   `kuperneetes-klusteriin` becomes `Kubernetes-klusteriin`.
/// - A Finnish case ending attached directly to a term of at least
///   ``minimumInflectedLength`` characters is kept as spoken and the stem is
///   replaced: `kuperneetesissa` becomes `Kubernetesissa`,
///   `kuperneetesin` becomes `Kubernetesin`, `API:n` keeps its `:n`. The endings
///   are a fixed list (``caseEndings``, optionally after a linking `i` or a
///   colon); anything else glued to the term is a different word and is left
///   alone. Stem changes (consonant gradation, `-nen` → `-sen`) and vowel
///   harmony are not handled: such forms stay as they were.
/// - When the right form is the wrong one with letters added (`Kafk` →
///   `Kafka`), a word that already starts with the right form (`Kafka`,
///   `Kafkaa`) is right and is left alone.
/// - Several words in the term match any run of whitespace between them.
/// - The replacement is used as written, except that a lowercase replacement
///   gets an initial capital when the matched text started with one (a
///   sentence start).
public struct TermCorrector: Sendable {
    public let wrong: String
    public let right: String
    private let pattern: NSRegularExpression
    /// Whether the right form is the wrong one with letters added (Kafk → Kafka).
    private let extendsWrong: Bool

    /// Shorter terms match only as whole words, never with an attached ending,
    /// so a short word is not mistaken for the stem of another.
    public static let minimumInflectedLength = 4

    /// Finnish case endings (and the plural `t`) kept when glued to a term.
    public static let caseEndings = [
        "n", "a", "ä", "ta", "tä", "na", "nä", "ksi", "ssa", "ssä", "sta", "stä", "lla", "llä", "lta", "ltä", "lle",
        "in", "han", "hen", "hin", "hon", "hun", "hyn", "hän", "hön", "seen", "t", "ja", "jä", "en", "iden", "ien",
    ]

    /// The longest term or replacement accepted, in characters.
    public static let maximumLength = 80

    /// - Throws: ``ObserverError/invalidValue(_:)`` for an empty or overlong
    ///   term or replacement, one with a line break, a term without a letter or
    ///   digit, or a replacement identical to the term.
    public init(wrong rawWrong: String, right rawRight: String) throws {
        try self.init(wrong: rawWrong, right: rawRight, finding: false)
    }

    /// A matcher that only finds `term` (``occurrences(in:)``, ``contexts(in:limit:radius:)``).
    public init(finding term: String) throws { try self.init(wrong: term, right: term, finding: true) }

    private init(wrong rawWrong: String, right rawRight: String, finding: Bool) throws {
        let wrong = Self.normalized(rawWrong)
        let right = Self.normalized(rawRight)
        guard !wrong.isEmpty, !right.isEmpty else {
            throw ObserverError.invalidValue("a correction needs both the wrong and the right term")
        }
        guard wrong.count <= Self.maximumLength, right.count <= Self.maximumLength else {
            throw ObserverError.invalidValue("a term may have at most \(Self.maximumLength) characters")
        }
        guard wrong.contains(where: { $0.isLetter || $0.isNumber }) else {
            throw ObserverError.invalidValue("the wrong term \"\(wrong)\" has no letters")
        }
        guard finding || wrong != right else { throw ObserverError.invalidValue("\"\(wrong)\" is already right") }
        self.wrong = wrong
        self.right = right
        extendsWrong = right.count > wrong.count && right.lowercased().hasPrefix(wrong.lowercased())
        let words = wrong.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
        var tail = ""
        if wrong.count >= Self.minimumInflectedLength, let last = wrong.last, last.isLetter {
            let endings = Self.caseEndings.sorted { $0.count > $1.count }.joined(separator: "|")
            tail = "((?::|i)?(?:\(endings)))?"
        } else {
            tail = "()"
        }
        let source = #"(?<![\p{L}\p{N}])("# + words.joined(separator: #"\s+"#) + ")" + tail + #"(?![\p{L}\p{N}])"#
        pattern = try NSRegularExpression(pattern: source, options: [.caseInsensitive])
    }

    /// Whitespace collapsed to single spaces, trimmed, in canonical (NFC) form.
    public static func normalized(_ term: String) -> String {
        term.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `text` with every match replaced, and the number of replacements.
    public func apply(to text: String) -> (text: String, count: Int) {
        let source = text.precomposedStringWithCanonicalMapping
        let whole = source as NSString
        let matches = pattern.matches(in: source, range: NSRange(location: 0, length: whole.length))
        guard !matches.isEmpty else { return (text, 0) }
        var result = ""
        var cursor = 0
        var count = 0
        for match in matches {
            let term = whole.substring(with: match.range(at: 1))
            let tailRange = match.range(at: 2)
            let tail = tailRange.location == NSNotFound ? "" : whole.substring(with: tailRange)
            // When the right form is the wrong one plus letters that read as a
            // case ending (Kafk → Kafka), the right form itself matches: leave it.
            let alreadyRight = extendsWrong && (term + tail).lowercased().hasPrefix(right.lowercased())
            let replaced = alreadyRight ? term : replacement(for: term)
            // A case-only correction also matches text that is already right.
            if replaced != term { count += 1 }
            result += whole.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += replaced + tail
            cursor = match.range.location + match.range.length
        }
        result += whole.substring(from: cursor)
        return count == 0 ? (text, 0) : (result, count)
    }

    /// How many places in `text` the correction would change.
    public func count(in text: String) -> Int { apply(to: text).count }

    /// How many times the term occurs in `text`, whatever its spelling there.
    public func occurrences(in text: String) -> Int {
        let source = text.precomposedStringWithCanonicalMapping
        return pattern.numberOfMatches(in: source, range: NSRange(location: 0, length: (source as NSString).length))
    }

    private func replacement(for matched: String) -> String {
        guard let first = matched.first, first.isUppercase, let head = right.first, head.isLowercase else { return right }
        return head.uppercased() + right.dropFirst()
    }

    // MARK: Session files

    /// Applies the correction to every segment's text (never to speaker
    /// names). Returns the number of replacements.
    @discardableResult
    public func apply(to transcript: inout Transcript) -> Int {
        var total = 0
        for index in transcript.segments.indices {
            let (text, count) = apply(to: transcript.segments[index].text)
            guard count > 0 else { continue }
            transcript.segments[index].text = text
            total += count
        }
        return total
    }

    /// Applies the correction to every text field of the notes. Returns the
    /// number of replacements.
    @discardableResult
    public func apply(to notes: inout Notes) -> Int {
        var total = 0
        func fix(_ text: String) -> String {
            let (fixed, count) = apply(to: text)
            total += count
            return fixed
        }
        notes.title = fix(notes.title)
        notes.summary = fix(notes.summary)
        notes.decisions = notes.decisions.map { Notes.Decision(decision: fix($0.decision), rationale: $0.rationale.map(fix)) }
        notes.actionItems = notes.actionItems.map {
            var item = $0
            item.task = fix(item.task)
            item.owner = item.owner.map(fix)
            item.dueText = item.dueText.map(fix)
            return item
        }
        notes.openQuestions = notes.openQuestions.map(fix)
        notes.people = notes.people.map { Notes.Person(name: fix($0.name), role: $0.role.map(fix)) }
        notes.projects = notes.projects.map(fix)
        return total
    }

    /// Up to `limit` short excerpts of `transcript` around the term, each
    /// `[hh:mm:ss] Speaker: …text…`, for showing the user where it was said.
    public func contexts(in transcript: Transcript, limit: Int = 3, radius: Int = 60) -> [String] {
        var excerpts: [String] = []
        for segment in transcript.segments where excerpts.count < limit {
            let text = Transcript.oneLine(segment.text).precomposedStringWithCanonicalMapping
            let whole = text as NSString
            guard let match = pattern.firstMatch(in: text, range: NSRange(location: 0, length: whole.length)) else {
                continue
            }
            let start = max(0, match.range.location - radius)
            let end = min(whole.length, match.range.location + match.range.length + radius)
            var excerpt = whole.substring(with: NSRange(location: start, length: end - start))
            if start > 0 { excerpt = "…" + excerpt }
            if end < whole.length { excerpt += "…" }
            excerpts.append("[\(Transcript.clock(segment.start))] \(segment.speaker): \(excerpt)")
        }
        return excerpts
    }
}

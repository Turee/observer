import Foundation

/// Where a correction of a misrecognised term came from.
public enum CorrectionSource: String, Codable, Sendable, CaseIterable {
    /// An entry of the profile's glossary (an earlier correction).
    case glossary
    /// The reviewer found the right name in the profile's gbrain.
    case gbrain
    /// The user said so.
    case user
    /// The reviewer was sure from the transcript alone.
    case agent
}

/// One glossary entry: what the speech recogniser writes, and what was meant.
public struct GlossaryEntry: Codable, Sendable, Equatable {
    /// The misrecognised form, as the recogniser writes it (matched ignoring case).
    public var wrong: String
    /// The right form, with its capitalisation.
    public var right: String
    /// Where the entry came from (usually ``CorrectionSource/user``).
    public var source: CorrectionSource
    /// The session the correction was first made in, if any.
    public var sessionID: SessionID?
    public var addedAt: Date
    public var updatedAt: Date

    public init(
        wrong: String, right: String, source: CorrectionSource, sessionID: SessionID? = nil, addedAt: Date,
        updatedAt: Date
    ) {
        self.wrong = wrong
        self.right = right
        self.source = source
        self.sessionID = sessionID
        self.addedAt = addedAt
        self.updatedAt = updatedAt
    }

    /// A corrector for this entry; nil when the entry is not a valid correction.
    public var corrector: TermCorrector? { try? TermCorrector(wrong: wrong, right: right) }
}

/// A profile's glossary of misrecognised terms, `profiles/<id>/glossary.json`
/// (``ObserverPaths/glossaryFile(_:)``). The review stage applies every entry
/// to a new transcript before the reviewer sees it; corrections the user
/// confirms are added.
///
/// Terms are compared ignoring case and with whitespace collapsed, so
/// "Kuperneetes" and "kuperneetes " are the same entry. Every call reads the
/// file and every change rewrites it atomically. Changes from the pipeline and
/// the review entry points happen under the pipeline lock; a missing file is
/// an empty glossary, and an unreadable one is an error (it is never silently
/// replaced).
public struct TermGlossary: Sendable {
    public static let fileName = "glossary.json"

    public let fileURL: URL

    public init(fileURL: URL) { self.fileURL = fileURL }

    /// The glossary of `profile`.
    public init(paths: ObserverPaths, profile: ProfileID) { self.init(fileURL: paths.glossaryFile(profile)) }

    private struct File: Codable {
        var version = 1
        var entries: [GlossaryEntry]
    }

    /// All entries, sorted by the wrong term.
    public func entries() throws -> [GlossaryEntry] {
        guard let data = FileManager.default.contents(atPath: fileURL.path) else { return [] }
        do {
            return try SessionMeta.decoder.decode(File.self, from: data).entries
                .sorted { $0.wrong.localizedStandardCompare($1.wrong) == .orderedAscending }
        } catch {
            throw ObserverError.invalidValue("\(fileURL.path) is not a valid glossary: \(error.localizedDescription)")
        }
    }

    /// The entry for `wrong` (ignoring case), if any.
    public func lookup(_ wrong: String) throws -> GlossaryEntry? {
        let key = Self.key(wrong)
        return try entries().first { Self.key($0.wrong) == key }
    }

    /// Adds `wrong → right`, or updates the entry for `wrong` (its right form
    /// and source change; when it was added stays). Returns the stored entry.
    /// - Throws: when the pair is not a valid correction (see ``TermCorrector``).
    @discardableResult
    public func add(
        wrong: String, right: String, source: CorrectionSource, session: SessionID? = nil, now: Date = Date()
    ) throws -> GlossaryEntry {
        let corrector = try TermCorrector(wrong: wrong, right: right)
        var all = try entries()
        let now = now.roundedToMilliseconds
        let key = Self.key(corrector.wrong)
        if let index = all.firstIndex(where: { Self.key($0.wrong) == key }) {
            all[index].wrong = corrector.wrong
            all[index].right = corrector.right
            all[index].source = source
            if all[index].sessionID == nil { all[index].sessionID = session }
            all[index].updatedAt = now
            try save(all)
            return all[index]
        }
        let entry = GlossaryEntry(
            wrong: corrector.wrong, right: corrector.right, source: source, sessionID: session, addedAt: now, updatedAt: now)
        all.append(entry)
        try save(all)
        return entry
    }

    /// Removes the entry for `wrong` (ignoring case). Returns whether there was one.
    @discardableResult
    public func remove(_ wrong: String) throws -> Bool {
        var all = try entries()
        let key = Self.key(wrong)
        let before = all.count
        all.removeAll { Self.key($0.wrong) == key }
        guard all.count != before else { return false }
        try save(all)
        return true
    }

    /// The comparison key of a term: whitespace collapsed, canonical form, lowercased.
    static func key(_ term: String) -> String { TermCorrector.normalized(term).lowercased() }

    private func save(_ entries: [GlossaryEntry]) throws {
        try writeAtomically(try SessionMeta.encoder.encode(File(entries: entries)), to: fileURL)
    }
}

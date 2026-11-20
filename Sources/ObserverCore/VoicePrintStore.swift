import Foundation

/// A named voice kept for recognising a speaker across meetings.
public struct VoicePrint: Sendable, Codable, Equatable, Identifiable {
    /// Stable identifier.
    public var id: UUID
    /// Display name chosen by the user.
    public var name: String
    /// Unit-length mean of the enrolled embeddings, weighted by speech time.
    public var embedding: [Float]
    /// Total speech seconds behind ``embedding``.
    public var speechSeconds: Double
    /// Number of recordings enrolled into this print.
    public var enrolmentCount: Int
    /// When the print was created.
    public var createdAt: Date
    /// When the print was last enrolled into or renamed.
    public var updatedAt: Date
}

/// A suggested identity for one diarized speaker.
public struct VoicePrintMatch: Sendable, Equatable {
    /// The speaker index in the diarized recording.
    public var speaker: Int
    /// The matched print.
    public var print: VoicePrint
    /// Cosine similarity between the speaker's embedding and the print.
    public var similarity: Double
}

/// Errors from ``VoicePrintStore``.
public enum VoicePrintStoreError: Error, Equatable {
    /// No print has this identifier.
    case notFound(UUID)
    /// The embedding is empty or its length differs from the stored prints'.
    case invalidEmbedding
}

/// Voice prints for one profile, kept in `voiceprints.json` inside a
/// directory the caller chooses (one directory per profile).
///
/// Every call reads the file and every change rewrites it atomically, so the
/// file is always the source of truth. The actor serialises calls within one
/// process; do not share a directory between processes.
public actor VoicePrintStore {
    /// Default cosine similarity a speaker must reach to match a print.
    ///
    /// Measured on FluidAudio 0.18.4 speaker centroids from Finnish
    /// VoxPopuli recordings: the same speaker in different recordings scored
    /// 0.85-0.99 (0.87 with only 8-10 s of speech), different speakers at
    /// most 0.68. 0.75 sits in that gap.
    public static let defaultThreshold = 0.75

    /// The JSON file holding the prints.
    public nonisolated let fileURL: URL
    private let threshold: Double

    /// Creates a store in `directory` (created on first write).
    /// - Parameter threshold: minimum cosine similarity for ``match(_:)``.
    public init(directory: URL, threshold: Double = VoicePrintStore.defaultThreshold) {
        self.fileURL = directory.appending(path: "voiceprints.json")
        self.threshold = threshold
    }

    /// All prints, sorted by name.
    public func all() throws -> [VoicePrint] {
        try load().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Creates a new print named `name` from one speaker's embedding.
    @discardableResult
    public func enrol(name: String, embedding: [Float], speechSeconds: Double, now: Date = Date()) throws -> VoicePrint {
        var prints = try load()
        try validate(embedding, against: prints)
        let now = Self.storable(now)
        let print = VoicePrint(
            id: UUID(), name: name, embedding: VoicePrintMath.normalized(embedding),
            speechSeconds: speechSeconds, enrolmentCount: 1, createdAt: now, updatedAt: now
        )
        prints.append(print)
        try save(prints)
        return print
    }

    /// Folds another recording of a known voice into print `id`, weighting
    /// the old and new embeddings by their speech time.
    @discardableResult
    public func reinforce(id: UUID, embedding: [Float], speechSeconds: Double, now: Date = Date()) throws -> VoicePrint {
        var prints = try load()
        try validate(embedding, against: prints)
        guard let index = prints.firstIndex(where: { $0.id == id }) else { throw VoicePrintStoreError.notFound(id) }
        var print = prints[index]
        let oldWeight = Float(max(print.speechSeconds, 1))
        let newWeight = Float(max(speechSeconds, 1))
        let incoming = VoicePrintMath.normalized(embedding)
        let mixed = zip(print.embedding, incoming).map { ($0 * oldWeight + $1 * newWeight) / (oldWeight + newWeight) }
        print.embedding = VoicePrintMath.normalized(mixed)
        print.speechSeconds += speechSeconds
        print.enrolmentCount += 1
        print.updatedAt = Self.storable(now)
        prints[index] = print
        try save(prints)
        return print
    }

    /// The best print for `embedding` if its similarity reaches the threshold.
    public func match(_ embedding: [Float]) throws -> (print: VoicePrint, similarity: Double)? {
        let scored = try load().map { ($0, VoicePrintMath.cosineSimilarity($0.embedding, embedding)) }
        guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= threshold else { return nil }
        return best
    }

    /// Matches every speaker of one recording, one-to-one: two speakers of the
    /// same recording never get the same print. Pairs are taken greedily in
    /// order of similarity; speakers below the threshold get no match.
    public func match(speakers: [DiarizedSpeaker]) throws -> [VoicePrintMatch] {
        let prints = try load()
        var candidates: [VoicePrintMatch] = []
        for speaker in speakers {
            for print in prints {
                let similarity = VoicePrintMath.cosineSimilarity(print.embedding, speaker.embedding)
                if similarity >= threshold {
                    candidates.append(VoicePrintMatch(speaker: speaker.index, print: print, similarity: similarity))
                }
            }
        }
        var usedSpeakers = Set<Int>()
        var usedPrints = Set<UUID>()
        var matches: [VoicePrintMatch] = []
        for candidate in candidates.sorted(by: { $0.similarity > $1.similarity })
        where !usedSpeakers.contains(candidate.speaker) && !usedPrints.contains(candidate.print.id) {
            usedSpeakers.insert(candidate.speaker)
            usedPrints.insert(candidate.print.id)
            matches.append(candidate)
        }
        return matches.sorted { $0.speaker < $1.speaker }
    }

    /// Renames print `id`.
    public func rename(id: UUID, to name: String, now: Date = Date()) throws {
        var prints = try load()
        guard let index = prints.firstIndex(where: { $0.id == id }) else { throw VoicePrintStoreError.notFound(id) }
        prints[index].name = name
        prints[index].updatedAt = Self.storable(now)
        try save(prints)
    }

    /// Deletes print `id`; the file keeps no trace of it.
    public func delete(id: UUID) throws {
        var prints = try load()
        guard let index = prints.firstIndex(where: { $0.id == id }) else { throw VoicePrintStoreError.notFound(id) }
        prints.remove(at: index)
        try save(prints)
    }

    /// The file stores ISO-8601 dates in whole seconds; values returned by the
    /// store use the same precision, so they equal what a later load returns.
    private static func storable(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    private func validate(_ embedding: [Float], against prints: [VoicePrint]) throws {
        guard !embedding.isEmpty, embedding.contains(where: { $0 != 0 }) else {
            throw VoicePrintStoreError.invalidEmbedding
        }
        if let existing = prints.first, existing.embedding.count != embedding.count {
            throw VoicePrintStoreError.invalidEmbedding
        }
    }

    private struct FileContents: Codable {
        var version: Int
        var prints: [VoicePrint]
    }

    private func load() throws -> [VoicePrint] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(FileContents.self, from: Data(contentsOf: fileURL)).prints
    }

    private func save(_ prints: [VoicePrint]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(FileContents(version: 1, prints: prints)).write(to: fileURL, options: [.atomic])
    }
}

import Foundation
import Testing

@testable import ObserverCore

@Suite struct VoicePrintStoreTests {
    private let directory = FileManager.default.temporaryDirectory
        .appending(path: "voiceprints-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func vector(_ angle: Double) -> [Float] {
        // 4-dimensional unit vector; cosine similarity between two = cos(angle difference).
        [Float(cos(angle)), Float(sin(angle)), 0, 0]
    }

    @Test func enrolPersistsAndMatchesAcrossInstances() async throws {
        let store = VoicePrintStore(directory: directory)
        let print = try await store.enrol(name: "Matti", embedding: vector(0), speechSeconds: 30)
        let reopened = VoicePrintStore(directory: directory)
        let match = try await reopened.match(vector(0.3))  // cos(0.3) = 0.955
        #expect(match?.print.id == print.id)
        #expect(try await reopened.match(vector(1.2)) == nil)  // cos(1.2) = 0.36
    }

    @Test func renameAndDelete() async throws {
        let store = VoicePrintStore(directory: directory)
        let print = try await store.enrol(name: "Puhuja 1", embedding: vector(0), speechSeconds: 10)
        try await store.rename(id: print.id, to: "Liisa")
        #expect(try await store.all().map(\.name) == ["Liisa"])
        try await store.delete(id: print.id)
        #expect(try await store.all().isEmpty)
        await #expect(throws: VoicePrintStoreError.notFound(print.id)) {
            try await store.delete(id: print.id)
        }
    }

    @Test func matchesSpeakersOneToOne() async throws {
        let store = VoicePrintStore(directory: directory)
        let anna = try await store.enrol(name: "Anna", embedding: vector(0), speechSeconds: 30)
        // Two speakers both close to Anna: only the closer one gets her.
        let speakers = [
            DiarizedSpeaker(index: 0, embedding: vector(0.5), speechSeconds: 20),  // 0.878
            DiarizedSpeaker(index: 1, embedding: vector(0.1), speechSeconds: 20),  // 0.995
        ]
        let matches = try await store.match(speakers: speakers)
        #expect(matches.map(\.speaker) == [1])
        #expect(matches.first?.print.id == anna.id)
    }

    @Test func reinforceMovesThePrintTowardsTheNewEmbedding() async throws {
        let store = VoicePrintStore(directory: directory)
        let print = try await store.enrol(name: "Pekka", embedding: vector(0), speechSeconds: 10)
        let updated = try await store.reinforce(id: print.id, embedding: vector(0.4), speechSeconds: 10)
        #expect(updated.enrolmentCount == 2)
        #expect(updated.speechSeconds == 20)
        let similarity = VoicePrintMath.cosineSimilarity(updated.embedding, vector(0.2))
        #expect(similarity > 0.999)
    }

    @Test func rejectsEmptyOrMismatchedEmbeddings() async throws {
        let store = VoicePrintStore(directory: directory)
        await #expect(throws: VoicePrintStoreError.invalidEmbedding) {
            try await store.enrol(name: "x", embedding: [], speechSeconds: 1)
        }
        try await store.enrol(name: "a", embedding: vector(0), speechSeconds: 1)
        await #expect(throws: VoicePrintStoreError.invalidEmbedding) {
            try await store.enrol(name: "b", embedding: [1, 0], speechSeconds: 1)
        }
    }

    @Test func cosineSimilarityEdgeCases() {
        #expect(VoicePrintMath.cosineSimilarity([], []) == 0)
        #expect(VoicePrintMath.cosineSimilarity([1, 0], [1, 0, 0]) == 0)
        #expect(VoicePrintMath.cosineSimilarity([0, 0], [1, 0]) == 0)
        #expect(abs(VoicePrintMath.cosineSimilarity([2, 0], [-3, 0]) + 1) < 1e-9)
    }
}

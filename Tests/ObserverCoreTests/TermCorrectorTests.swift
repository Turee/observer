import Foundation
import ObserverTestSupport
import Testing

@testable import ObserverCore

@Suite struct TermCorrectorTests {
    func fix(_ wrong: String, _ right: String, _ text: String) throws -> (String, Int) {
        let result = try TermCorrector(wrong: wrong, right: right).apply(to: text)
        return (result.text, result.count)
    }

    @Test func ignoresCase() throws {
        #expect(try fix("kuperneetes", "Kubernetes", "KUPERNEETES ja kuperneetes") == ("Kubernetes ja Kubernetes", 2))
    }

    @Test func neverReplacesInsideALongerWord() throws {
        #expect(try fix("ala", "Ala", "palaa alas ala-aste") == ("palaa alas Ala-aste", 1))
        // A closed compound that ends in the term is another word.
        #expect(try fix("kuperneetes", "Kubernetes", "tuotantokuperneetes") == ("tuotantokuperneetes", 0))
        // An ending that is not a Finnish case ending makes another word.
        #expect(try fix("kuperneetes", "Kubernetes", "kuperneetesxyz") == ("kuperneetesxyz", 0))
    }

    @Test func hyphenatedCompoundKeepsItsTail() throws {
        #expect(try fix("kuperneetes", "Kubernetes", "Asennetaan kuperneetes-klusteriin.") == ("Asennetaan Kubernetes-klusteriin.", 1))
        #expect(try fix("kuperneetes", "Kubernetes", "tuotanto-kuperneetes") == ("tuotanto-Kubernetes", 1))
    }

    @Test func caseEndingIsKeptAndTheStemReplaced() throws {
        #expect(try fix("kuperneetes", "Kubernetes", "kuperneetesin päivitys") == ("Kubernetesin päivitys", 1))
        #expect(try fix("kuperneetes", "Kubernetes", "kuperneetesissa ja kuperneetesiin") == ("Kubernetesissa ja Kubernetesiin", 2))
        #expect(try fix("apii", "API", "apii:n kautta") == ("API:n kautta", 1))
        // Short terms match only as whole words.
        #expect(try fix("ci", "CI", "ci ja cin") == ("CI ja cin", 1))
    }

    @Test func multiWordTermsMatchAnyWhitespace() throws {
        #expect(try fix("jarvis palvelu", "Jarvis-palvelu", "uusi Jarvis\n palvelu on valmis") == ("uusi Jarvis-palvelu on valmis", 1))
        #expect(try fix("jarvis palvelu", "Jarvis-palvelu", "jarvis palvelut") == ("Jarvis-palvelut", 1))
    }

    @Test func capitalisesALowercaseReplacementAtASentenceStart() throws {
        #expect(try fix("kubectlii", "kubectl", "Kubectlii ajettiin. sitten kubectlii") == ("Kubectl ajettiin. sitten kubectl", 2))
    }

    @Test func caseOnlyCorrectionCountsOnlyWhatChanged() throws {
        #expect(try fix("observer", "Observer", "Observer ja observer") == ("Observer ja Observer", 1))
    }

    @Test func leavesTheRightFormAloneWhenItExtendsTheWrongOne() throws {
        // "Kafka" reads as "Kafk" plus the partitive "a"; it is right already.
        #expect(try fix("Kafk", "Kafka", "Kafka ja kafk") == ("Kafka ja Kafka", 1))
        #expect(try fix("Grafan", "Grafana", "Grafana toimii, grafanan kanta") == ("Grafana toimii, grafanan kanta", 0))
        #expect(try fix("Azur", "Azure", "Azuren hinta ja azur") == ("Azuren hinta ja Azure", 1))
        #expect(try fix("Team", "Teams", "Teamsta ja team") == ("Teamsta ja Teams", 1))
        #expect(try fix("Kafk", "Kafka", "Kafkaa ja kafk") == ("Kafkaa ja Kafka", 1))
    }

    @Test func rejectsInvalidPairs() {
        for (wrong, right) in [("", "x"), ("x", " "), ("!!", "x"), ("same", "same"), (String(repeating: "a", count: 81), "b")] {
            #expect(throws: ObserverError.self, "\(wrong) → \(right)") { try TermCorrector(wrong: wrong, right: right) }
        }
    }

    @Test func correctsTranscriptTextButNotSpeakers() throws {
        var transcript = Transcript(
            sessionID: SessionID.make(startedAt: Date(), kind: .meeting),
            segments: [
                TranscriptSegment(start: 1, end: 2, speaker: "Jarvis", track: .system, text: "jarvis toimii"),
                TranscriptSegment(start: 3, end: 4, speaker: "Minä", track: .mic, text: "Hyvä."),
            ])
        let count = try TermCorrector(wrong: "jarvis", right: "Jarviz").apply(to: &transcript)
        #expect(count == 1)
        #expect(transcript.segments.map(\.speaker) == ["Jarvis", "Minä"])
        #expect(transcript.segments[0].text == "Jarviz toimii")
    }

    @Test func correctsEveryTextFieldOfTheNotes() throws {
        var notes = Notes(
            title: "Kuperneetes upgrade", summary: "The kuperneetes cluster was discussed.",
            decisions: [.init(decision: "Upgrade kuperneetes", rationale: "kuperneetes is old")],
            actionItems: [.init(task: "Patch kuperneetes", owner: "Minä")], openQuestions: ["When kuperneetes?"],
            people: [.init(name: "Matti", role: "kuperneetes admin")], projects: ["kuperneetes"])
        let count = try TermCorrector(wrong: "kuperneetes", right: "Kubernetes").apply(to: &notes)
        #expect(count == 8)
        #expect(notes.title == "Kubernetes upgrade")
        #expect(notes.projects == ["Kubernetes"])
        #expect(notes.actionItems.first?.owner == "Minä")
    }

    @Test func contextsShowWhereTheTermWasSaid() throws {
        let transcript = Transcript(
            sessionID: SessionID.make(startedAt: Date(), kind: .meeting),
            segments: [TranscriptSegment(start: 65, end: 70, speaker: "Muut", track: .system, text: "Siirretään jarvis tuotantoon.")])
        let excerpts = try TermCorrector(finding: "Jarvis").contexts(in: transcript)
        #expect(excerpts == ["[00:01:05] Muut: Siirretään jarvis tuotantoon."])
    }
}

@Suite struct TermGlossaryTests {
    @Test func addUpdateLookUpAndRemoveIgnoringCase() throws {
        let root = TempRoot()
        let profile = ObserverConfig.defaultProfileID
        let glossary = TermGlossary(paths: root.paths, profile: profile)
        #expect(glossary.fileURL.path.hasSuffix("/profiles/default/glossary.json"))
        #expect(try glossary.entries().isEmpty)
        let first = try glossary.add(wrong: " Kuperneetes ", right: "Kubernetes", source: .user, now: Date(timeIntervalSince1970: 10))
        #expect(first.wrong == "Kuperneetes")
        let updated = try glossary.add(wrong: "kuperneetes", right: "Kubernetes (k8s)", source: .gbrain, now: Date(timeIntervalSince1970: 20))
        #expect(updated.addedAt == first.addedAt)
        #expect(updated.updatedAt == Date(timeIntervalSince1970: 20))
        #expect(try glossary.entries().count == 1)
        #expect(try glossary.lookup("KUPERNEETES")?.right == "Kubernetes (k8s)")
        try glossary.add(wrong: "jarvis", right: "Jarviz", source: .user)
        #expect(try TermGlossary(paths: root.paths, profile: profile).entries().map(\.wrong) == ["jarvis", "kuperneetes"])
        #expect(try glossary.remove("JARVIS"))
        #expect(try !glossary.remove("jarvis"))
        #expect(try glossary.lookup("jarvis") == nil)
        #expect(throws: ObserverError.self) { try glossary.add(wrong: "x", right: "x", source: .user) }
    }

    @Test func profilesHaveSeparateGlossaries() throws {
        let root = TempRoot()
        try TermGlossary(paths: root.paths, profile: ObserverConfig.defaultProfileID).add(wrong: "a1", right: "A1", source: .user)
        #expect(try TermGlossary(paths: root.paths, profile: try ProfileID("work")).entries().isEmpty)
    }

    @Test func aDamagedFileIsAnErrorAndIsNotReplaced() throws {
        let root = TempRoot()
        let glossary = TermGlossary(paths: root.paths, profile: ObserverConfig.defaultProfileID)
        try writeAtomically(Data("not json".utf8), to: glossary.fileURL)
        #expect(throws: ObserverError.self) { try glossary.entries() }
        #expect(throws: ObserverError.self) { try glossary.add(wrong: "a1", right: "A1", source: .user) }
        #expect(String(decoding: try Data(contentsOf: glossary.fileURL), as: UTF8.self) == "not json")
    }
}

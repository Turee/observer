import Foundation
import Testing

@testable import ObserverCore

@Suite struct PageRendererTests {
    let helsinki = TimeZone(identifier: "Europe/Helsinki") ?? .current
    // 2026-11-18 09:00 Helsinki.
    let start = Date(timeIntervalSince1970: 1_794_985_200)

    func meta(_ kind: SessionKind, title: String = "") -> SessionMeta {
        let id = SessionID(rawValue: "20261118-090000-\(kind.rawValue)-ab12cd") ?? SessionID.make(startedAt: start, kind: kind)
        var meta = SessionMeta(id: id, profileID: ObserverConfig.defaultProfileID, kind: kind, title: title, startedAt: start)
        meta.endedAt = start.addingTimeInterval(32 * 60)
        if kind == .meeting {
            meta.tracks = [
                TrackInfo(role: .mic, file: "mic.wav", sampleRate: 16_000, channels: 1, startOffsetSeconds: 0.2, frames: 16_000 * 60),
                TrackInfo(role: .system, file: "system.wav", sampleRate: 16_000, channels: 1, startOffsetSeconds: 0.3, frames: 16_000 * 60),
            ]
        }
        return meta
    }

    @Test func slugify() {
        #expect(PageRenderer.slugify("Kuusamo-projektin viikkopalaveri: Äänitesti ÖÅ!", maxLength: 60) == "kuusamo-projektin-viikkopalaveri-aanitesti-oa")
        #expect(PageRenderer.slugify("  ", maxLength: 60) == "")
        let long = PageRenderer.slugify(String(repeating: "pitkä otsikko ", count: 10), maxLength: 60)
        #expect(long.count <= 60)
        #expect(!long.hasSuffix("-"))
        #expect(long.hasPrefix("pitka-otsikko"))
    }

    @Test func slugsAreStablePerSessionAndKind() {
        let renderer = PageRenderer(userDisplayName: "Ture", timeZone: helsinki)
        let hash = PageRenderer.shortHash("20261118-090000-meeting-ab12cd")
        #expect(hash.count == 6)
        #expect(renderer.slug(for: meta(.meeting), title: "Viikkopalaveri") == "meetings/2026-11-18-viikkopalaveri-\(hash)")
        #expect(renderer.slug(for: meta(.meeting), title: "Viikkopalaveri") == renderer.slug(for: meta(.meeting), title: "Viikkopalaveri"))
        #expect(renderer.slug(for: meta(.slackThread), title: "Staging jumissa").hasPrefix("slack/saved/2026-11-18-staging-jumissa-"))
        #expect(renderer.slug(for: meta(.note), title: "").hasPrefix("notes/2026-11-18-muistiinpano-"))
    }

    @Test func meetingPage() {
        let renderer = PageRenderer(userDisplayName: "Ture", timeZone: helsinki)
        let notes = Notes(
            title: "Julkaisupalaveri \"v2\"", summary: "Sovittiin julkaisusta.",
            decisions: [Notes.Decision(decision: "Julkaistaan tiistaina.")],
            actionItems: [Notes.ActionItem(task: "Testata versio.", owner: "Minä", dueText: "maanantaina", dueDate: "2026-11-23")],
            people: [Notes.Person(name: "Matti")])
        let transcript = Transcript(
            sessionID: meta(.meeting).id,
            segments: [
                TranscriptSegment(start: 5, end: 7, speaker: "Ture", track: .mic, text: "Aloitetaan."),
                TranscriptSegment(start: 12, end: 14, speaker: "Aino Virtanen", track: .system, text: "Selvä."),
                TranscriptSegment(start: 15, end: 16, speaker: "Muut", track: .system, text: "Joo."),
            ])
        let page = renderer.meetingPage(meta: meta(.meeting), notes: notes, transcript: transcript, slug: "meetings/x")
        let text = page.markdown
        #expect(text.hasPrefix("---\ntype: meeting\ntitle: \"Julkaisupalaveri \\\"v2\\\"\"\ndate: 2026-11-18\nstarted_at: \"2026-11-18T09:00:00+02:00\"\nduration_min: 32\nattendees: [\"Aino Virtanen\"]\n"))
        for line in [
            "connector: observer", "observer_id: \"20261118-090000-meeting-ab12cd\"", "audio_tracks: [mic, system]",
            "language: fi", "## Summary\nSovittiin julkaisusta.", "## Decisions\n- Julkaistaan tiistaina.",
            "- [ ] Ture: Testata versio. (due: maanantaina, 2026-11-23)",
            "**Attendees:** [[people/aino-virtanen|Aino Virtanen]]",
            "## Transcript\n**Ture** (00:00:05): Aloitetaan.\n**Aino Virtanen** (00:00:12): Selvä.\n**Muut** (00:00:15): Joo.\n",
        ] {
            #expect(text.contains(line), "missing: \(line)")
        }
        // Whether facts are extracted is the server's decision: the page does not opt out.
        #expect(!text.contains("facts_backstop"))
    }

    @Test func savedThreadPage() {
        let renderer = PageRenderer(userDisplayName: "Ture", timeZone: helsinki)
        let source = """
            [2026-11-16 09:12] Laura Heikkinen: Staging on jumissa.
            [2026-11-16 09:15] Jari Nieminen: Levy on täynnä.
            jatkoa edelliseen
            [2026-11-16 09:16] Laura Heikkinen: Kiitos!
            """
        let notes = Notes(title: "Staging jumissa", summary: "Levy siivottiin.")
        let page = renderer.textPage(meta: meta(.slackThread), notes: notes, source: source, slug: "slack/saved/x")
        let text = page.markdown
        for line in [
            "type: slack", "date: 2026-11-16", "participants: [\"Laura Heikkinen\", \"Jari Nieminen\"]", "messages: 3",
            "timezone: \"Europe/Helsinki\"", "## Messages\n**Laura Heikkinen** (2026-11-16 09:12): Staging on jumissa.\n**Jari Nieminen** (2026-11-16 09:15): Levy on täynnä.\njatkoa edelliseen\n",
        ] {
            #expect(text.contains(line), "missing: \(line)")
        }
        let note = renderer.textPage(meta: meta(.note, title: "Oma muistiinpano"), notes: notes, source: "vapaata tekstiä", slug: "notes/x")
        #expect(note.markdown.contains("type: note"))
        #expect(note.markdown.contains("title: \"Oma muistiinpano\""))
        #expect(note.markdown.contains("## Text\nvapaata tekstiä"))
    }

    /// Acceptance finding: a thread pasted as "Name: text" lines said "Messages: 0".
    @Test func threadWithoutTimestampsCountsItsMessages() {
        let renderer = PageRenderer(userDisplayName: "Ture", timeZone: helsinki)
        let source = "Pekka: Siirretään migraatio tammikuulle.\nLaura: Sopii.\nPekka: Teen tiketin.\nTure: Kiitos!"
        let page = renderer.textPage(
            meta: meta(.slackThread), notes: Notes(title: "Migraatio", summary: "Siirretään."), source: source,
            slug: "slack/saved/x")
        #expect(page.markdown.contains("messages: 4"))
        #expect(page.markdown.contains("**Messages:** 4"))
        #expect(page.markdown.contains("participants: [\"Pekka\", \"Laura\", \"Ture\"]"))
        let prose = renderer.textPage(
            meta: meta(.slackThread), notes: Notes(title: "X", summary: "Y."), source: "pelkkää tekstiä ilman nimiä",
            slug: "slack/saved/y")
        #expect(!prose.markdown.contains("**Messages:**"))
        #expect(!prose.markdown.contains("messages:"))
    }

    /// Review finding: a thread read from a screenshot that shows only times
    /// ("[hh:mm] Name: text") lost its participants and message count.
    @Test func threadWithOnlyTimesCountsItsMessages() {
        let renderer = PageRenderer(userDisplayName: "Ture", timeZone: helsinki)
        let source = "Tiistai 24.11.\n[10:42] Matti Virtanen: Vesijohto vuotaa.\n[10:44] Liisa Korhonen: Soitan putkimiehelle.\n[9:05] Matti Virtanen: Kiitos!"
        let page = renderer.textPage(
            meta: meta(.slackThread), notes: Notes(title: "Vesijohto", summary: "Vuoto."), source: source,
            slug: "slack/saved/x")
        #expect(page.markdown.contains("messages: 3"))
        #expect(page.markdown.contains("**Messages:** 3"))
        #expect(page.markdown.contains("participants: [\"Matti Virtanen\", \"Liisa Korhonen\"]"))
        #expect(page.markdown.contains("[10:42] Matti Virtanen: Vesijohto vuotaa."))
    }

    /// Acceptance finding: "Ei kirjattuja päätöksiä." was stored as if it were a decision.
    @Test func noPlaceholderDecisions() {
        let renderer = NotesRenderer(userDisplayName: "Ture")
        let empty = renderer.summaryMarkdown(Notes(title: "Muistiinpano", summary: "Mökin sähköt."))
        #expect(!empty.contains("## Decisions"))
        #expect(!empty.contains("Ei kirjattuja"))
        let fromModel = Notes(
            title: "X", summary: "Y.",
            decisions: [Notes.Decision(decision: "Ei kirjattuja päätöksiä."), Notes.Decision(decision: "Ei julkaista ennen testejä.")],
            actionItems: [Notes.ActionItem(task: "Ei tehtäviä.")]
        ).sanitized()
        #expect(fromModel.decisions.map(\.decision) == ["Ei julkaista ennen testejä."])
        #expect(fromModel.actionItems.isEmpty)
        // The notes are written in English now; the English ways of saying "none" are dropped too.
        let english = Notes(
            title: "X", summary: "Y.",
            decisions: [
                Notes.Decision(decision: "No decisions were made."), Notes.Decision(decision: "None"),
                Notes.Decision(decision: "No release before the tests pass."),
            ],
            actionItems: [Notes.ActionItem(task: "No action items."), Notes.ActionItem(task: "N/A")]
        ).sanitized()
        #expect(english.decisions.map(\.decision) == ["No release before the tests pass."])
        #expect(english.actionItems.isEmpty)
    }

    @Test func yamlEscaping() {
        #expect(PageRenderer.yaml("a\"b\\c\nd") == "\"a\\\"b\\\\c\\nd\"")
    }
}

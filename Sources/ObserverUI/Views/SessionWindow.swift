import ObserverCore
import SwiftUI

/// A session window: notes, transcript, speakers and the review chat.
public struct SessionWindow: View {
    @Bindable var model: SessionDetailModel
    let app: AppModel

    public init(model: SessionDetailModel, app: AppModel) {
        self.model = model
        self.app = app
    }

    public var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 12)
            Picker("View", selection: $model.tab) {
                ForEach(SessionDetailModel.Tab.allCases) { tab in Text(model.label(tab)).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 460)
            .padding(.bottom, 12)
            Divider()
            if model.tab == .review {
                // The chat scrolls by itself and keeps its answer field at the bottom.
                ReviewTab(chat: model.chat, app: app)
            } else {
                ScrollView {
                    Group {
                        switch model.tab {
                        case .summary: SummaryTab(model: model)
                        case .transcript: TranscriptTab(model: model)
                        case .speakers: SpeakersTab(model: model)
                        case .review: EmptyView()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                }
            }
        }
        .frame(minWidth: 560, minHeight: 480)
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear { model.load() }
        .task { await model.chat.load() }
        .onDisappear { model.stopClip() }
        .onChange(of: app.sessions) {
            model.load()
            Task { await model.chat.load() }
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if let row = model.row { StatusPill(row: row) }
        }
    }

    private var subtitle: String {
        guard let meta = model.meta else { return model.error ?? "" }
        var parts = [Formatting.day(meta.startedAt, now: app.services.now())]
        if let duration = SessionRow.duration(meta), !meta.kind.isText { parts.append(Formatting.duration(duration)) }
        parts.append(app.config.profile(meta.profileID)?.name ?? meta.profileID.rawValue)
        if let slug = meta.pageSlug { parts.append(slug) }
        return parts.joined(separator: " · ")
    }
}

/// Summary, decisions, action items and open questions (Finnish content).
struct SummaryTab: View {
    let model: SessionDetailModel

    var body: some View {
        if let notes = model.notes {
            VStack(alignment: .leading, spacing: 22) {
                NotesSection(title: "Summary") {
                    Text(notes.summary.isEmpty ? "–" : notes.summary)
                        .font(.body).lineSpacing(3).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                NotesSection(title: "Decisions", empty: notes.decisions.isEmpty) {
                    ForEach(Array(notes.decisions.enumerated()), id: \.offset) { _, decision in
                        Bullet(symbol: "checkmark.seal", text: decision.decision, detail: decision.rationale)
                    }
                }
                NotesSection(title: "Action items", empty: notes.actionItems.isEmpty) {
                    ForEach(Array(notes.actionItems.enumerated()), id: \.offset) { _, item in
                        Bullet(symbol: "square", text: item.task, detail: actionDetail(item))
                    }
                }
                NotesSection(title: "Open questions", empty: notes.openQuestions.isEmpty) {
                    ForEach(Array(notes.openQuestions.enumerated()), id: \.offset) { _, question in
                        Bullet(symbol: "questionmark.circle", text: question, detail: nil)
                    }
                }
                if !notes.people.isEmpty {
                    NotesSection(title: "People") {
                        Text(notes.people.map { person in
                            person.role.map { "\(displayName(person.name)) (\($0))" } ?? displayName(person.name)
                        }.joined(separator: " · "))
                        .foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }
        } else {
            Placeholder(
                symbol: "text.badge.star",
                text: model.row.map { "The summary appears here when processing finishes (\($0.statusText.lowercased()))." }
                    ?? "This session has no summary yet.")
        }
    }

    private func displayName(_ name: String) -> String {
        name == Notes.userLabel ? model.userDisplayName : name
    }

    private func actionDetail(_ item: Notes.ActionItem) -> String? {
        let parts = [item.owner.map(displayName), item.dueText ?? item.dueDate].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The transcript, or the saved text of a thread (with its image, when it was saved from one).
struct TranscriptTab: View {
    let model: SessionDetailModel

    var body: some View {
        if model.imageURL != nil {
            ImageRecordView(model: model)
        } else if !model.lines.isEmpty {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let warning = model.diarizationWarning {
                    Hint(symbol: "person.crop.circle.badge.questionmark", text: "Speaker diarization: \(warning)", color: .orange)
                }
                ForEach(model.lines) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(line.time)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 58, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.speaker)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(line.isUser ? Color.accentColor : .primary)
                            Text(line.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        } else if let text = model.sourceText {
            Text(text).font(.body.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } else {
            Placeholder(symbol: "text.quote", text: "The transcript appears here when transcription finishes.")
        }
    }
}

/// A session saved from an image: the image (click to open it) and the user's
/// note beside the text record the chat model made of it.
struct ImageRecordView: View {
    let model: SessionDetailModel

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 14) {
                if let preview = model.imagePreview {
                    Button {
                        model.openImage()
                    } label: {
                        Image(decorative: preview, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(maxWidth: 240, maxHeight: 320, alignment: .topLeading)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                    }
                    .buttonStyle(.plain)
                    .help("Open the image")
                }
                Text(imageCaption).font(.caption).foregroundStyle(.secondary)
                if let note = model.imageNote {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Your note").font(.callout.weight(.semibold))
                        Text(note).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let reading = model.imageReading {
                    Hint(symbol: "text.viewfinder", text: reading)
                }
            }
            .frame(width: 240, alignment: .leading)
            VStack(alignment: .leading, spacing: 12) {
                Text("Read from the image").font(.title3.weight(.semibold))
                if let text = model.sourceText {
                    Text(text).font(.body.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Placeholder(
                        symbol: "text.viewfinder",
                        text: model.row.map { "The text appears here when the image has been read (\($0.statusText.lowercased()))." }
                            ?? "The text appears here when the image has been read.")
                }
                if let recognized = model.recognizedText {
                    DisclosureGroup("Text recognised on this Mac") {
                        Text(recognized.isEmpty ? "No text was recognised in the image." : recognized)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 6)
                    }
                    .font(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var imageCaption: String {
        let size = model.imageSize.map { "\($0.width) × \($0.height) pixels · " } ?? ""
        return size + "click to open"
    }
}

/// The meeting's other speakers, with a sample quote and a field to name each.
struct SpeakersTab: View {
    @Bindable var model: SessionDetailModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Play a sample to hear who a speaker is. Naming a speaker saves their voice print in this profile, so later meetings recognise them, and updates the transcript, the summary and the page in \(model.row?.brainName ?? StageText.genericBrain).")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let message = model.message { Hint(symbol: "checkmark.circle.fill", text: message, color: .green) }
            if let error = model.error { Hint(symbol: "exclamationmark.circle.fill", text: error, color: .red) }
            if let reason = model.speakersUnavailable {
                Placeholder(symbol: "person.2.slash", text: reason)
            }
            ForEach(model.speakers, id: \.index) { speaker in
                SpeakerCard(speaker: speaker, model: model)
            }
        }
    }
}

struct SpeakerCard: View {
    let speaker: SessionSpeaker
    @Bindable var model: SessionDetailModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "person.crop.circle.fill").font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(speaker.label).font(.headline)
                    Text(facts).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if speaker.speechSeconds < model.minimumEnrolSeconds {
                Hint(symbol: "info.circle", text: "Too little speech for a voice print: naming relabels this meeting only.")
            }
            if let quote = speaker.sampleQuote {
                Text("“\(quote)”")
                    .font(.callout).italic()
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if !speaker.clips.isEmpty {
                HStack(spacing: 8) {
                    ForEach(Array(speaker.clips.enumerated()), id: \.offset) { position, clip in
                        let isPlaying = model.playing == .init(speaker: speaker.index, clip: position)
                        Button {
                            model.toggleClip(speaker: speaker.index, clip: position)
                        } label: {
                            Label(
                                "Sample \(position + 1) · \(Formatting.duration(clip.duration))",
                                systemImage: isPlaying ? "stop.fill" : "play.fill")
                        }
                        .help(
                            isPlaying
                                ? "Stop" : "Play \(Formatting.duration(clip.duration)) of this voice, from \(Formatting.clock(clip.start)) in the recording")
                    }
                }
                .controlSize(.small)
            }
            if !speaker.candidates.isEmpty {
                HStack(spacing: 8) {
                    Text("Closest voices").font(.caption).foregroundStyle(.secondary)
                    ForEach(speaker.candidates, id: \.printID) { candidate in
                        Toggle(
                            "\(candidate.name) \(Int((candidate.similarity * 100).rounded())) %",
                            isOn: Binding(
                                get: { draft.wrappedValue == candidate.name },
                                set: { draft.wrappedValue = $0 ? candidate.name : "" })
                        )
                        .toggleStyle(.button)
                        .help("Fill in \(candidate.name); Save Name adds this voice to their voice print")
                    }
                }
                .controlSize(.small)
                .disabled(model.namingIndex != nil)
            }
            HStack(spacing: 8) {
                TextField(speaker.labelSource == .user ? "Rename" : "Name this speaker", text: draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await model.nameSpeaker(speaker.index) } }
                Button(model.namingIndex == speaker.index ? "Saving…" : "Save Name") {
                    Task { await model.nameSpeaker(speaker.index) }
                }
                .disabled(model.namingIndex != nil || (model.nameDrafts[speaker.index] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(14)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private var draft: Binding<String> {
        Binding(get: { model.nameDrafts[speaker.index] ?? "" }, set: { model.nameDrafts[speaker.index] = $0 })
    }

    private var facts: String {
        var parts = [Formatting.duration(speaker.speechSeconds) + " of speech", Formatting.count(speaker.segmentCount, "segment")]
        switch speaker.labelSource {
        case .user: parts.append("named by you")
        case .voicePrint:
            if let match = speaker.match { parts.append("recognised (\(Int((match.similarity * 100).rounded())) %)") }
        case .generic: break
        }
        return parts.joined(separator: " · ")
    }
}

struct NotesSection<Content: View>: View {
    let title: String
    var empty = false
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.title3.weight(.semibold))
            if empty {
                Text("None").foregroundStyle(.secondary)
            } else {
                content
            }
        }
    }
}

struct Bullet: View {
    let symbol: String
    let text: String
    let detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}

struct Placeholder: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(.tertiary)
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }
}

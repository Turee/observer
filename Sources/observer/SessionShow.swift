import ArgumentParser
import Foundation
import ObserverCore

extension Sessions {
    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show one session: stages, tracks, transcript, notes and page.",
            discussion: "The session can be its full id, \"latest\", or a unique part of the id.")
        @Argument(help: "Session id, \"latest\" or a unique part of the id.") var session: String
        @Option(help: "Profile id (default: the active profile).") var profile: String?

        func run() throws {
            let (_, config) = try loadConfig()
            let profile = try resolveProfile(profile, in: config)
            let store = SessionStore(paths: paths())
            let meta = try resolveSession(session, profile: profile.id, store: store)
            let directory = store.directory(for: meta)
            print("session   \(meta.id)")
            print("profile   \(meta.profileID)")
            print("kind      \(meta.kind.rawValue)")
            print("title     \(meta.title.isEmpty ? "-" : meta.title)")
            print("started   \(meta.startedAt.formatted(.iso8601))")
            if let ended = meta.endedAt {
                print("duration  \(String(format: "%.1f", ended.timeIntervalSince(meta.startedAt))) s")
            }
            print("directory \(directory.path)")
            for track in meta.tracks {
                print(
                    "track     \(track.role.rawValue): \(track.file), \(String(format: "%.1f", track.durationSeconds)) s, offset \(String(format: "%.3f", track.startOffsetSeconds)) s"
                )
            }
            for stage in PipelineStage.allCases {
                let status = meta.status[stage]
                var line = "stage     \(stage.rawValue)=\(status.state.rawValue)"
                if let time = status.timestamp { line += " at \(time.formatted(.iso8601))" }
                if let error = status.error { line += " — \(error)" }
                print(line)
            }
            if let transcript = try? Transcript.load(from: directory) {
                let speakers = transcript.speakers.joined(separator: ", ")
                print(
                    "transcript \(transcript.segments.count) segment(s), \(transcript.wordCount) words, speakers: \(speakers.isEmpty ? "-" : speakers), echo removed: \(transcript.dropped.count)"
                )
                for track in transcript.tracks {
                    print(
                        "           \(track.role.rawValue): \(track.mode.rawValue), \(track.requests) request(s), \(track.segments) segment(s), \(String(format: "%.1f", track.wallSeconds)) s"
                    )
                }
            }
            if SessionImage.exists(in: directory) {
                let size = SessionImage.size(of: directory.appending(path: SessionImage.fileName))
                var line = "image     \(SessionImage.fileName) \(size?.description ?? "(unreadable)")"
                if SessionImage.note(in: directory) != nil { line += ", note in \(SessionImage.noteFileName)" }
                if let recognized = SessionImage.recognizedText(in: directory) {
                    line += ", \(recognized.split(whereSeparator: \.isWhitespace).count) word(s) recognised"
                }
                print(line)
            }
            if let record = try? DiarizationRecord.load(from: directory) {
                let speakers = record.speakers.map { "\($0.index + 1)=\($0.label)" }.joined(separator: ", ")
                print(
                    "diarization \(record.status.rawValue), \(record.speakers.count) speaker(s)\(speakers.isEmpty ? "" : ": \(speakers)"), \(String(format: "%.1f", record.processingSeconds)) s"
                )
                if let warning = record.warning { print("           warning: \(warning)") }
            }
            if let notes = try? NotesFile.load(from: directory) {
                print(
                    "notes     \"\(notes.notes.title)\" (\(notes.mode.rawValue), \(notes.notes.decisions.count) decision(s), \(notes.notes.actionItems.count) action item(s), \(String(format: "%.1f", notes.wallSeconds)) s)"
                )
            }
            if let review = try? SessionReview.load(from: directory) {
                var line = "review    \(review.corrections.count) correction(s), \(review.questions.count) question(s)"
                if review.isWaiting(at: Date(), waits: config.review.waitSeconds != nil) {
                    line += ", waiting for \(review.openQuestions.count) answer(s) until \(review.deadline?.formatted(.iso8601) ?? "-")"
                } else if !review.openQuestions.isEmpty {
                    line += ", \(review.openQuestions.count) open"
                    if let release = review.release { line += release.reason == .sentAsIs ? " (sent as it is)" : " (the wait ran out)" }
                }
                print(line + " (observer review \(meta.id))")
            }
            if let slug = meta.pageSlug { print("page      \(slug)") }
            let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path).filter { !$0.hasPrefix(".") }.sorted()) ?? []
            print("files     \(files.joined(separator: " "))")
        }
    }
}

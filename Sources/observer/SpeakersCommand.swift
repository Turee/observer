import ArgumentParser
import Foundation
import ObserverCore
import ObserverDiarization

struct Speakers: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "speakers",
        abstract: "List and name the diarized speakers of a meeting; manage voice prints and diarization models.",
        discussion: """
            Speakers are numbered from 1 as in "Puhuja N". Naming a speaker enrols a voice print in the session's \
            profile (never in another profile), so the voice is recognised in later meetings of that profile.
            """,
        subcommands: [List.self, Name.self, VoicePrints.self, Forget.self, Models.self], defaultSubcommand: List.self)

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show a session's speakers: number, label, speech time and a sample quote.")
        @Argument(help: "Session id, \"latest\" or a unique part of the id.") var session: String
        @Option(help: "Profile id (default: the active profile).") var profile: String?

        func run() throws {
            let (_, config) = try loadConfig()
            let profile = try resolveProfile(profile, in: config)
            let paths = paths()
            let meta = try resolveSession(session, profile: profile.id, store: SessionStore(paths: paths))
            let speakers: [SessionSpeaker]
            do {
                speakers = try SpeakerNaming(paths: paths, config: config).speakers(profile: profile.id, session: meta.id)
            } catch { throw CLIError("\(error)") }
            print("\(meta.id): \(speakers.count) speaker(s)")
            for speaker in speakers {
                var line = String(format: "%2d  %@  %.1f s, %d segment(s)", speaker.index + 1, speaker.label, speaker.speechSeconds, speaker.segmentCount)
                switch speaker.labelSource {
                case .generic: break
                case .voicePrint:
                    line += String(format: ", recognised (similarity %.2f)", speaker.match?.similarity ?? 0)
                case .user: line += ", named"
                }
                if speaker.labelSource == .generic, let best = speaker.bestScore {
                    line += String(format: ", closest voice print %@ %.2f", best.name, best.similarity)
                }
                print(line)
                if let quote = speaker.sampleQuote { print("    \"\(quote)\"") }
            }
        }
    }

    struct Name: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Name a speaker: enrol its voice print, relabel the transcript and notes, mark ingestion pending.",
            discussion: "Run `observer process <session>` afterwards to update the gbrain page.")
        @Argument(help: "Session id, \"latest\" or a unique part of the id.") var session: String
        @Argument(help: "Speaker number as shown by `observer speakers list` (1 = Puhuja 1).") var number: Int
        @Argument(help: "The person's name.") var name: String
        @Option(help: "Profile id (default: the active profile).") var profile: String?

        func run() async throws {
            let (_, config) = try loadConfig()
            let profile = try resolveProfile(profile, in: config)
            let paths = paths()
            let meta = try resolveSession(session, profile: profile.id, store: SessionStore(paths: paths))
            let result: SpeakerNamingResult
            do {
                result = try await SpeakerNaming(paths: paths, config: config)
                    .name(profile: profile.id, session: meta.id, index: number - 1, as: name)
            } catch { throw CLIError("\(error)") }
            print("speaker \(number): \(result.previousLabel) → \(result.speaker.label), \(result.relabelledSegments) segment(s) relabelled")
            switch result.voicePrint {
            case .enrolled(let voicePrint):
                print("voice print enrolled in profile \(profile.id): \(voicePrint.name) (\(voicePrint.id))")
            case .reinforced(let voicePrint):
                print("voice print \(voicePrint.name) updated in profile \(profile.id) (\(voicePrint.enrolmentCount) recordings)")
            case .unchanged(let voicePrint): print("voice print \(voicePrint.name) already holds this speaker")
            case .skipped(let reason): print("no voice print: \(reason)")
            }
            print("updated \(result.updatedFiles.joined(separator: " "))")
            if result.ingestionPending { print("ingestion pending: run `observer process \(meta.id)` to update the page") }
        }
    }

    struct VoicePrints: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "voiceprints", abstract: "List the voice prints of a profile.")
        @Option(help: "Profile id (default: the active profile).") var profile: String?

        func run() async throws {
            let (_, config) = try loadConfig()
            let profile = try resolveProfile(profile, in: config)
            let store = SpeakerNaming(paths: paths(), config: config).voicePrints(profile: profile.id)
            let prints = try await store.all()
            if prints.isEmpty { print("no voice prints in profile \(profile.id)") }
            for print in prints {
                Swift.print(
                    String(format: "%@  %@  %.0f s, %d recording(s), updated %@", print.id.uuidString, print.name,
                           print.speechSeconds, print.enrolmentCount, print.updatedAt.formatted(.iso8601)))
            }
        }
    }

    struct Forget: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete a voice print of a profile (by id or exact name). Transcripts keep their labels.")
        @Argument(help: "Voice print id or name.") var print: String
        @Option(help: "Profile id (default: the active profile).") var profile: String?

        func run() async throws {
            let (_, config) = try loadConfig()
            let profile = try resolveProfile(profile, in: config)
            let store = SpeakerNaming(paths: paths(), config: config).voicePrints(profile: profile.id)
            let matches = try await store.all().filter {
                $0.id.uuidString.caseInsensitiveCompare(print) == .orderedSame || $0.name == print
            }
            guard matches.count == 1, let target = matches.first else {
                throw CLIError(matches.isEmpty ? "no voice print \(print) in profile \(profile.id)" : "\(print) is ambiguous; use the id")
            }
            try await store.delete(id: target.id)
            Swift.print("deleted voice print \(target.name) (\(target.id)) from profile \(profile.id)")
        }
    }

    struct Models: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show the diarization models; --download fetches missing ones (the only network use).")
        @Flag(help: "Download missing models from Hugging Face, then load them.") var download = false

        func run() async throws {
            let (_, config) = try loadConfig()
            let diarizer = LocalSpeakerDiarizer(config: config.diarization, paths: paths())
            let store = diarizer.store
            print("models \(store.repositoryURL.path)")
            let missing = store.missingFiles
            print(missing.isEmpty ? "installed" : "missing: \(missing.joined(separator: ", "))")
            guard download else { return }
            let started = Date()
            do {
                if !missing.isEmpty { try await store.download() }
                try await LocalSpeakerDiarizer(store: store, autoDownload: false).prepare()
            } catch { throw CLIError("\(error)") }
            print(String(format: "ready (%.1f s)", Date().timeIntervalSince(started)))
        }
    }
}

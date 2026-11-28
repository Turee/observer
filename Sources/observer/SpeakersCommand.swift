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
        subcommands: [List.self, Name.self, VoicePrints.self, Forget.self, Models.self, Probe.self], defaultSubcommand: List.self)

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
                if !speaker.clips.isEmpty {
                    let clips = speaker.clips.map { String(format: "%@ (%.0f s)", Transcript.clock($0.start), $0.duration) }
                    print("    samples in \(speaker.clips[0].track.fileName): \(clips.joined(separator: ", "))")
                }
            }
        }
    }

    struct Name: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Name a speaker: enrol its voice print, relabel the transcript and notes, mark ingestion pending.",
            discussion: "Run `observer process <session>` afterwards to update the page in the memory engine.")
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

    struct Probe: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Diarize an audio file with the given settings and print the speakers found (changes nothing).",
            discussion: """
                For tuning: runs every combination of the comma-separated --threshold and --fa values on one file, \
                for example the system.wav of a recorded session, and prints the speakers with their seconds of \
                speech and how similar their voices are (cosine similarity, 1 = identical).
                """)
        @Argument(help: "Audio file, for example a session's system.wav.") var file: String
        @Option(help: "Clustering cut distance(s), comma-separated; larger merges more.") var threshold: String = "0.6"
        @Option(help: "VBx Fa value(s), comma-separated.") var fa: String = "0.2"
        @Option(help: "VBx Fb.") var fb: Double = 0.8
        @Option(help: "Speakers with less speech than this many seconds are merged into the closest one.")
        var minSpeakerSeconds: Double = 15
        @Option(help: "Speakers at least this similar are merged into one; 0 keeps them all.")
        var mergeSimilarity: Double = 0.8
        @Option(help: "Exact speaker count.") var speakers: Int?
        @Option(help: "Lower bound on the speaker count.") var minSpeakers: Int?
        @Option(help: "Upper bound on the speaker count.") var maxSpeakers: Int?
        @Option(help: "A second audio file (for example mic.wav): also print how similar its speakers are to this file's.")
        var compare: String?

        func run() async throws {
            let (_, config) = try loadConfig()
            let store = DiarizationModelStore(directory: config.diarization.resolvedModelDirectory(paths: paths()))
            let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url.path) else { throw CLIError("no such file: \(url.path)") }
            func numbers(_ text: String, _ name: String) throws -> [Double] {
                let values = text.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard !values.isEmpty else { throw CLIError("--\(name) needs numbers, got \(text)") }
                return values
            }
            for cut in try numbers(threshold, "threshold") {
                for precision in try numbers(fa, "fa") {
                    var options = DiarizationOptions()
                    options.clusteringThreshold = cut
                    options.vbxFa = precision
                    options.vbxFb = fb
                    options.minSpeakerSeconds = minSpeakerSeconds
                    options.mergeSimilarity = mergeSimilarity > 0 ? mergeSimilarity : nil
                    options.speakerCount = speakers
                    options.minSpeakers = minSpeakers
                    options.maxSpeakers = maxSpeakers
                    let output: DiarizationOutput
                    do {
                        output = try await SpeakerDiarizer(store: store, options: options).diarize(wavURL: url)
                    } catch { throw CLIError("\(error)") }
                    let seconds = output.speakers.map { String(format: "%.0f", $0.speechSeconds) }.joined(separator: " ")
                    print(
                        String(
                            format: "threshold %.2f fa %.2f: %d speaker(s), %d turn(s), seconds: %@ (%.1f s)", cut, precision,
                            output.speakers.count, output.turns.count, seconds, output.processingSeconds))
                    if output.speakers.count > 1, output.speakers.count <= 10 {
                        for speaker in output.speakers {
                            let row = output.speakers.map {
                                String(format: "%5.2f", VoicePrintMath.cosineSimilarity(speaker.embedding, $0.embedding))
                            }
                            print("  \(speaker.index + 1): \(row.joined(separator: " "))")
                        }
                    }
                    guard let compare else { continue }
                    let other = URL(fileURLWithPath: (compare as NSString).expandingTildeInPath)
                    let reference: DiarizationOutput
                    do {
                        reference = try await SpeakerDiarizer(store: store, options: DiarizationOptions()).diarize(wavURL: other)
                    } catch { throw CLIError("\(error)") }
                    let seconds2 = reference.speakers.map { String(format: "%.0f", $0.speechSeconds) }.joined(separator: " ")
                    print("  \(other.lastPathComponent): \(reference.speakers.count) speaker(s), seconds: \(seconds2); rows = its speakers, columns = this file's")
                    for speaker in reference.speakers {
                        let row = output.speakers.map {
                            String(format: "%5.2f", VoicePrintMath.cosineSimilarity(speaker.embedding, $0.embedding))
                        }
                        print("  \(speaker.index + 1): \(row.joined(separator: " "))")
                    }
                }
            }
        }
    }
}

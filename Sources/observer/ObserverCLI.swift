import ArgumentParser
import Foundation
import ObserverCore

// There is deliberately no `record` command: a process started from a terminal
// would have its microphone and system-audio permissions attributed to the
// terminal app. Recording happens only in Observer.app.

@main
struct Observer: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "observer",
        abstract: "Manage Observer profiles, sessions, processing and configuration.",
        discussion: "Data lives under $OBSERVER_HOME (default: ~/Library/Application Support/Observer).",
        subcommands: [
            Profiles.self, Sessions.self, ProcessCommand.self, Speakers.self, ImportAudio.self, CaptureText.self, Brain.self,
            ConfigCommand.self, Doctor.self,
        ]
    )
}

func paths() -> ObserverPaths { ObserverPaths.fromEnvironment() }

func loadConfig() throws -> (ConfigStore, ObserverConfig) {
    let store = ConfigStore(paths: paths())
    let result = try store.loadWithWarnings()
    for warning in result.warnings { FileHandle.standardError.write(Data("warning: \(warning)\n".utf8)) }
    return (store, result.config)
}

func parseProfileID(_ value: String) throws -> ProfileID {
    do { return try ProfileID(value) } catch { throw CLIError("\(error)") }
}

/// A runtime failure: printed as "Error: <message>" without the usage text.
struct CLIError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: profiles

struct Profiles: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "profiles", abstract: "List and manage profiles (isolated gbrain installations).",
        subcommands: [List.self, Add.self, Use.self, Remove.self, Set.self], defaultSubcommand: List.self)

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List profiles; * marks the active one.")
        func run() throws {
            let (_, config) = try loadConfig()
            for profile in config.profiles {
                let marker = profile.id == config.activeProfileID ? "*" : " "
                let managed = profile.managed ? "managed" : "unmanaged"
                print("\(marker) \(profile.id)\t\(profile.name)\t\(profile.gbrainHome)\t\(managed)")
            }
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Add a profile.")
        @Argument(help: "Profile id: lowercase letters, digits and hyphens.") var id: String
        @Option(help: "Display name (default: the id).") var name: String?
        @Option(help: "Absolute GBRAIN_HOME for this profile (default: <root>/profiles/<id>/gbrain).")
        var gbrainHome: String?
        @Flag(help: "Never initialise or migrate this brain; only put pages, embed and extract.")
        var unmanaged = false
        @Option(help: "Provider base URL for gbrain's embeddings and chat (default: llm.baseURL).")
        var providerBaseUrl: String?
        @Option(help: "Provider key file (default: llm.apiKeyFile).")
        var providerKeyFile: String?
        @Option(help: "Embedding model for a new brain (default: \(Profile.defaultEmbeddingModel)).")
        var embeddingModel: String?
        @Option(help: "Embedding dimensions for a new brain (default: \(Profile.defaultEmbeddingDimensions)).")
        var embeddingDimensions: Int?

        func run() throws {
            let (store, config) = try loadConfig()
            var updated = config
            let id = try parseProfileID(id)
            do {
                try updated.addProfile(id: id, name: name ?? id.rawValue, gbrainHome: gbrainHome, paths: store.paths) {
                    profile in
                    profile.managed = !unmanaged
                    profile.providerBaseURL = providerBaseUrl
                    profile.providerAPIKeyFile = providerKeyFile
                    if let embeddingModel { profile.embeddingModel = embeddingModel }
                    if let embeddingDimensions { profile.embeddingDimensions = embeddingDimensions }
                }
            } catch { throw CLIError("\(error)") }
            try store.save(updated)
            print("added profile \(id) (gbrainHome \(updated.profile(id)?.gbrainHome ?? ""))")
        }
    }

    struct Use: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Make a profile active.")
        @Argument var id: String
        func run() throws {
            let (store, config) = try loadConfig()
            var updated = config
            try updated.useProfile(try parseProfileID(id))
            try store.save(updated)
            print("active profile: \(id)")
        }
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Change one setting of a profile.",
            discussion: "Keys: \(Profile.settableKeys.joined(separator: ", ")). An empty value resets a provider setting to the llm default.")
        @Argument var id: String
        @Argument var key: String
        @Argument var value: String
        func run() throws {
            let (store, config) = try loadConfig()
            var updated = config
            let id = try parseProfileID(id)
            guard let index = updated.profiles.firstIndex(where: { $0.id == id }) else { throw CLIError("no profile \(id)") }
            do { try updated.profiles[index].set(key: key, value: value) } catch { throw CLIError("\(error)") }
            let issues = updated.validate(paths: store.paths)
            if !issues.isEmpty { throw CLIError("refusing to save: \(issues.joined(separator: "; "))") }
            try store.save(updated)
            print("profile \(id): \(key) = \(value)")
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a profile from the configuration.",
            discussion: "Session data and the gbrain home on disk are left untouched. The id cannot be reused until that profile directory is moved or deleted.")
        @Argument var id: String
        func run() throws {
            let (store, config) = try loadConfig()
            var updated = config
            let profileID = try parseProfileID(id)
            try updated.removeProfile(profileID)
            try store.save(updated)
            print(
                "removed profile \(id) from the configuration; its data is kept in "
                    + "\(store.paths.profileDirectory(profileID).path) (move it away before reusing the id)")
        }
    }
}

// MARK: sessions

struct Sessions: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sessions", abstract: "Inspect recorded sessions.",
        subcommands: [List.self, Show.self], defaultSubcommand: List.self)

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List sessions of a profile.")
        @Option(help: "Profile id (default: the active profile).") var profile: String?

        func run() throws {
            let (_, config) = try loadConfig()
            let id = try profile.map(parseProfileID) ?? config.activeProfileID
            guard config.profile(id) != nil else { throw CLIError("no profile \(id)") }
            let store = SessionStore(paths: paths())
            let (sessions, errors) = try store.listWithErrors(profile: id)
            if sessions.isEmpty { print("no sessions in profile \(id)") }
            for meta in sessions {
                let duration = meta.endedAt.map { String(format: "%.0fs", $0.timeIntervalSince(meta.startedAt)) } ?? "-"
                let stages = PipelineStage.allCases.map { "\($0.rawValue)=\(meta.status[$0].state.rawValue)" }
                    .joined(separator: " ")
                let tracks = meta.tracks.map(\.role.rawValue).joined(separator: ",")
                print("\(meta.id)\t\(meta.kind.rawValue)\t\(duration)\t[\(tracks)]\t\(stages)\t\(meta.title)")
            }
            for error in errors { FileHandle.standardError.write(Data("warning: \(error)\n".utf8)) }
        }
    }
}

// MARK: config

struct ConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config", abstract: "Show or change configuration.",
        subcommands: [Show.self, Set.self], defaultSubcommand: Show.self)

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the effective configuration as JSON.")
        func run() throws {
            let (store, config) = try loadConfig()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            print("# \(store.paths.configFile.path)")
            print(String(decoding: try encoder.encode(config), as: UTF8.self))
        }
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Set a configuration value.",
            discussion: "Keys: \(ObserverConfig.settableKeys.joined(separator: ", ")). Key files are paths; never pass a key itself.")
        @Argument var key: String
        @Argument var value: String
        func run() throws {
            let (store, config) = try loadConfig()
            var updated = config
            do { try updated.set(key: key, value: value) } catch { throw CLIError("\(error)") }
            let issues = updated.validate(paths: store.paths)
            if !issues.isEmpty { throw CLIError("refusing to save: \(issues.joined(separator: "; "))") }
            try store.save(updated)
            print("\(key) = \(value)")
        }
    }
}


// MARK: shared helpers

/// The profile named by `--profile`, or the active one; it must exist.
func resolveProfile(_ value: String?, in config: ObserverConfig) throws -> Profile {
    let id = try value.map(parseProfileID) ?? config.activeProfileID
    guard let profile = config.profile(id) else { throw CLIError("no profile \(id)") }
    return profile
}

/// A session given as its full id, "latest", or a unique part of its id.
func resolveSession(_ value: String, profile: ProfileID, store: SessionStore) throws -> SessionMeta {
    if let id = SessionID(rawValue: value), let meta = try? store.load(profile: profile, id: id) { return meta }
    let sessions = try store.list(profile: profile)
    if value == "latest", let last = sessions.last { return last }
    let matches = sessions.filter { $0.id.rawValue.contains(value) }
    guard matches.count == 1, let match = matches.first else {
        throw CLIError(
            matches.isEmpty
                ? "no session \(value) in profile \(profile)"
                : "\(value) matches \(matches.count) sessions; give more of the id")
    }
    return match
}

func printError(_ message: String) {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
}

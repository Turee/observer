import ArgumentParser
import Foundation
import ObserverCore
import ObserverLive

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
            Profiles.self, Sessions.self, ProcessCommand.self, ReviewCommand.self, ChatCommand.self, Speakers.self,
            ImportAudio.self,
            CaptureText.self,
            ConfigCommand.self, Doctor.self,
        ]
    )
}

func paths() -> ObserverPaths { ObserverPaths.fromEnvironment() }

/// The memory engines the commands write to, search and check: the same ones
/// the live pipeline uses (``LiveBrain/backend()``).
func brainBackend() -> BrainEngines { LiveBrain.backend() }

/// The chat and speech-to-text providers the commands configure and check:
/// the same ones the live pipeline uses (``LiveInference``).
func inferenceProviders() -> InferenceProviders { LiveInference.providers() }

/// The configuration store, putting a first run on this build's default memory engine and providers.
func configStore(paths: ObserverPaths) -> ConfigStore {
    let providers = inferenceProviders()
    return ConfigStore(
        paths: paths, brainKind: brainBackend().defaultKind,
        chatKind: providers.chat.defaultKind, speechKind: providers.speech.defaultKind)
}

/// "llm.provider, llm.baseURL, llm.model, …" for the help text of `config set`:
/// each role's provider key and the settings of every provider of that role.
func settableConfigKeys(_ providers: InferenceProviders) -> String {
    var keys: [String] = []
    for registry in [providers.chat, providers.speech] {
        keys.append("\(registry.role.configKey).\(ProviderRegistry.providerKey)")
        for provider in registry.all {
            for setting in provider.settings where !keys.contains("\(registry.role.configKey).\(setting.key)") {
                keys.append("\(registry.role.configKey).\(setting.key)")
            }
        }
    }
    return (keys + ObserverConfig.settableKeys).joined(separator: ", ")
}

/// "gbrain url=http://127.0.0.1:7433 credentialsFile=~/work.json", or
/// "not connected to gbrain".
func describeConnection(_ profile: Profile, engines: BrainEngines) -> String {
    guard let engine = engines.engine(for: profile) else { return "memory engine \(profile.brain.kind) (not in this build)" }
    guard engines.isConnected(profile) else { return "not connected to \(engine.name)" }
    let values = engine.settings.compactMap { setting in profile.brain[setting.key].map { "\(setting.key)=\($0)" } }
    return ([engine.name] + values).joined(separator: " ")
}

/// The engine options of `profiles add` and `profiles set`, as (key, value) changes in the order they apply.
struct EngineOptions: ParsableArguments {
    @Option(help: "The memory engine (default for a new profile: the first in this build).") var engine: String?
    @Option(
        name: .customLong("setting"),
        help: ArgumentHelp("One of the engine's settings, as KEY=VALUE (repeatable; an empty value clears it).", valueName: "key=value"))
    var settings: [String] = []
    @Option(help: "gbrain: the server, for example http://127.0.0.1:7433 (the same as --setting url=URL).")
    var gbrainUrl: String?
    @Option(help: "gbrain: the credentials file from `gbrain mcp grant --credentials-out` (the same as --setting credentialsFile=FILE).")
    var gbrainCredentials: String?

    var isEmpty: Bool { engine == nil && settings.isEmpty && gbrainUrl == nil && gbrainCredentials == nil }

    func validate() throws {
        if let bad = settings.first(where: { !$0.contains("=") }) {
            throw ValidationError("--setting takes KEY=VALUE: \(bad)")
        }
    }

    /// The changes, engine first. The gbrain options use the gbrain settings' older key spellings.
    var changes: [(String, String)] {
        var changes: [(String, String)] = []
        if let engine { changes.append(("engine", engine)) }
        for setting in settings {
            let parts = setting.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            changes.append((String(parts[0]), parts.count > 1 ? String(parts[1]) : ""))
        }
        if let gbrainUrl { changes.append(("gbrainURL", gbrainUrl)) }
        if let gbrainCredentials { changes.append(("gbrainCredentials", gbrainCredentials)) }
        return changes
    }
}

/// "name, engine, url, credentialsFile (gbrain; also gbrainURL, …)" for the help texts.
func settableProfileKeys(_ engines: BrainEngines) -> String {
    let engineKeys = engines.all.map { engine in
        let aliases = engine.settings.flatMap(\.aliases)
        let note = aliases.isEmpty ? engine.name : "\(engine.name); also \(aliases.joined(separator: ", "))"
        return "\(engine.settings.map(\.key).joined(separator: ", ")) (\(note))"
    }
    return (Profile.settableKeys + engineKeys).joined(separator: ", ")
}

func loadConfig() throws -> (ConfigStore, ObserverConfig) {
    let store = configStore(paths: paths())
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

struct Profiles: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "profiles",
        abstract: "List and manage profiles (isolated sessions and voice prints, each with its own memory engine connection).",
        subcommands: [List.self, Add.self, Use.self, Remove.self, Set.self, Check.self], defaultSubcommand: List.self)

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List profiles; * marks the active one.",
            discussion: "Columns: id, name, memory engine, and its settings (or \"not connected\").")
        func run() throws {
            let (_, config) = try loadConfig()
            let engines = brainBackend()
            for profile in config.profiles {
                let marker = profile.id == config.activeProfileID ? "*" : " "
                var columns = [profile.id.rawValue, profile.name, engines.name(for: profile)]
                if let engine = engines.engine(for: profile) {
                    columns += engines.isConnected(profile)
                        ? engine.settings.map { profile.brain[$0.key] ?? "-" } : ["not connected"]
                } else {
                    columns.append("not in this build")
                }
                print("\(marker) \(columns.joined(separator: "\t"))")
            }
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add a profile.",
            discussion: """
                Without the engine's settings the profile is not connected: its sessions are transcribed and \
                summarised, and sent once you connect it with `observer profiles set`. For example: \
                observer profiles add work --setting url=http://127.0.0.1:7433 --setting credentialsFile=FILE \
                (or, for gbrain, --gbrain-url URL --gbrain-credentials FILE).
                """)
        @Argument(help: "Profile id: lowercase letters, digits and hyphens.") var id: String
        @Option(help: "Display name (default: the id).") var name: String?
        @OptionGroup var connection: EngineOptions

        func run() throws {
            let (store, config) = try loadConfig()
            var updated = config
            let id = try parseProfileID(id)
            let engines = brainBackend()
            do {
                try updated.addProfile(id: id, name: name ?? id.rawValue, paths: store.paths, engines: engines) {
                    profile in
                    for (key, value) in connection.changes { try profile.set(key: key, value: value, engines: engines) }
                }
            } catch { throw CLIError("\(error)") }
            try store.save(updated)
            let description = updated.profile(id).map { describeConnection($0, engines: engines) } ?? ""
            print("added profile \(id) (\(description))")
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
            abstract: "Change a profile's name, memory engine or the engine's settings.",
            discussion: """
                Either options (observer profiles set work --setting url=URL --setting credentialsFile=FILE, or \
                for gbrain --gbrain-url URL --gbrain-credentials FILE) or one key and value (keys: \
                \(settableProfileKeys(brainBackend()))). \
                Settings an engine needs together are set together; empty values for all of them disconnect \
                the profile. Changing the engine clears the previous engine's settings.
                """)
        @Argument var id: String
        @Argument(help: "A key to set (instead of the options).") var key: String?
        @Argument(help: "The key's value.") var value: String?
        @Option(help: "Display name.") var name: String?
        @OptionGroup var connection: EngineOptions

        func validate() throws {
            if (key == nil) != (value == nil) { throw ValidationError("give a key and a value, or use the options") }
            if key == nil, name == nil, connection.isEmpty { throw ValidationError("nothing to change") }
        }

        func run() throws {
            let (store, config) = try loadConfig()
            var updated = config
            let id = try parseProfileID(id)
            guard let index = updated.profiles.firstIndex(where: { $0.id == id }) else { throw CLIError("no profile \(id)") }
            let engines = brainBackend()
            var changes: [(String, String)] = []
            if let key, let value { changes.append((key, value)) }
            if let name { changes.append(("name", name)) }
            changes += connection.changes
            do {
                for (key, value) in changes { try updated.profiles[index].set(key: key, value: value, engines: engines) }
            } catch { throw CLIError("\(error)") }
            let issues = updated.validate(paths: store.paths, engines: engines, providers: inferenceProviders())
            if !issues.isEmpty { throw CLIError("refusing to save: \(issues.joined(separator: "; "))") }
            try store.save(updated)
            let profile = updated.profiles[index]
            print("profile \(id): name \(profile.name), \(describeConnection(profile, engines: engines))")
        }
    }

    struct Check: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Check profiles' memory engine connections and print what each credential may do.",
            discussion: "Asks each profile's engine (gbrain: the server's /health and `whoami` with the profile's credential). Never prints a secret or token.")
        @Argument(help: "Profile id (default: every profile).") var id: String?

        func run() async throws {
            let (_, config) = try loadConfig()
            let profiles = try id.map { [try resolveProfile($0, in: config)] } ?? config.profiles
            var failed = false
            let brain = brainBackend()
            for profile in profiles {
                let check = await brain.check(profile, timeout: BrainConnectionCheck.defaultTimeout)
                let mark: String
                switch check.outcome {
                case .connected: mark = "ok  "
                case .notConfigured: mark = "info"
                case .limited, .failed:
                    mark = "FAIL"
                    failed = true
                }
                print("\(mark) profile \(profile.id): \(check.summary)")
                for setting in brain.engine(for: profile)?.settings ?? [] where setting.isFilePath {
                    if let file = profile.brain[setting.key] { print("     \(setting.labelInSentence): \(expandTilde(file))") }
                }
                for line in check.details { print("     \(line)") }
            }
            if failed { throw ExitCode(1) }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a profile from the configuration.",
            discussion: "Session data on disk is left untouched; nothing is deleted in its memory engine. The id cannot be reused until that profile directory is moved or deleted.")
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

struct Sessions: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sessions", abstract: "Inspect and delete recorded sessions.",
        subcommands: [List.self, Show.self, Delete.self], defaultSubcommand: List.self)

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete a session: its folder goes to the Trash.",
            discussion: """
                The recording, transcript, summary, review and chat of the session go to the Trash. The page it \
                sent to the memory engine, the voice prints enrolled from it and the glossary terms learned from it stay. \
                It waits while the app or another command processes a session, and refuses a session that is \
                still being recorded. To delete only the review chat, use `observer chat <session> --delete`.
                """)
        @Argument(help: "Session id, \"latest\" or a unique part of the id.") var session: String
        @Option(help: "Profile id (default: the active profile).") var profile: String?
        @Flag(name: [.customShort("y"), .long], help: "Do not ask before deleting.") var yes = false
        @Flag(help: "Remove the folder for good instead of moving it to the Trash.") var permanently = false

        func run() async throws {
            let (_, config) = try loadConfig()
            let profile = try resolveProfile(profile, in: config)
            let paths = paths()
            let meta = try resolveSession(session, profile: profile.id, store: SessionStore(paths: paths))
            if !yes {
                let title = meta.title.isEmpty ? "" : " (\(meta.title))"
                print("Delete \(meta.id)\(title)\(permanently ? " for good" : "")? [y/N] ", terminator: "")
                fflush(stdout)
                guard let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased(), ["y", "yes"].contains(answer)
                else {
                    print("not deleted")
                    return
                }
            }
            do {
                try await SessionRemoval(paths: paths, discard: permanently ? SessionRemoval.erase : SessionRemoval.moveToTrash)
                    .remove(profile: profile.id, session: meta.id)
            } catch {
                throw CLIError("\(error)")
            }
            print(permanently ? "deleted \(meta.id)" : "moved \(meta.id) to the Trash")
        }
    }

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
        subcommands: [Show.self, Set.self, Models.self], defaultSubcommand: Show.self)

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

    struct Models: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the models the chat and speech-to-text endpoints offer.",
            discussion: """
                Asks each configured provider (an OpenAI-compatible endpoint: GET <baseURL>/models); * marks the \
                configured model. Choose one with observer config set llm.model NAME (or stt.model).
                """)
        @Argument(help: "llm or stt (default: both).") var role: ProviderRole?
        @Option(help: "Seconds to wait for each endpoint.") var timeout: Double = 10

        func run() async throws {
            let (_, config) = try loadConfig()
            let providers = inferenceProviders()
            var failed = false
            for role in role.map { [$0] } ?? [.chat, .speech] {
                let registry = providers.registry(role)
                let connection = role == .chat ? config.llm : config.stt
                let modelKey = registry.provider(for: connection)?.settings.first(where: \.isModel)?.key
                let configured = modelKey.flatMap { connection[$0] }
                print("\(role.configKey): \(registry.name(for: connection))")
                do {
                    guard let models = try await registry.models(for: connection, timeout: timeout) else {
                        print("  this provider cannot list its models")
                        continue
                    }
                    if models.isEmpty { print("  the endpoint lists no models") }
                    for model in models { print("\(model == configured ? "*" : " ") \(model)") }
                    if let configured, !models.contains(configured) {
                        print("  the configured model \(configured) is not listed; the endpoint may still accept it")
                    }
                } catch {
                    failed = true
                    print("  error: \(error)")
                }
            }
            if failed { throw ExitCode(1) }
        }
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Set a configuration value.",
            discussion: """
                Keys: \(settableConfigKeys(inferenceProviders())). llm.provider and stt.provider choose the provider \
                (choosing another clears the previous one's settings); an empty value clears a provider setting. \
                Key files are paths; never pass a key itself.
                """)
        @Argument var key: String
        @Argument var value: String
        func run() throws {
            let (store, config) = try loadConfig()
            var updated = config
            let providers = inferenceProviders()
            do { try updated.set(key: key, value: value, providers: providers) } catch { throw CLIError("\(error)") }
            let issues = updated.validate(paths: store.paths, engines: brainBackend(), providers: providers)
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

extension ProviderRole: ExpressibleByArgument {}

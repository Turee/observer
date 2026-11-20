import ArgumentParser
import Foundation
import ObserverCore

struct Brain: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "brain",
        abstract: "Run gbrain for a profile with the isolated environment.",
        discussion: """
            Example: observer brain --profile work -- search-exact "Kuusamo" --json
            gbrain starts from an empty environment with only the profile's GBRAIN_HOME, provider endpoint and key, \
            in the profile's gbrain home. A managed brain is initialised first if needed. Commands that set up \
            agents, background jobs or upgrades are refused, and an unmanaged brain is never initialised or migrated.
            """)
    @Option(help: "Profile id (default: the active profile).") var profile: String?
    @Option(help: "Seconds before gbrain is stopped.") var timeout: Double = 600
    @Argument(parsing: .captureForPassthrough, help: "Arguments for gbrain (after --).") var arguments: [String] = []

    /// Never run from Observer: they reach outside the profile or install background services.
    static let refused: Set<String> = ["setup", "bootstrap", "autopilot", "upgrade", "self-upgrade", "serve", "dream", "agent"]
    /// Never run on an unmanaged brain.
    static let refusedUnmanaged: Set<String> = ["init", "apply-migrations", "migrate"]

    func run() async throws {
        let arguments = arguments.first == "--" ? Array(arguments.dropFirst()) : arguments
        guard let command = arguments.first else { throw CLIError("give gbrain arguments after --") }
        if Self.refused.contains(command) { throw CLIError("observer brain does not run `gbrain \(command)`") }
        let (_, config) = try loadConfig()
        let profile = try resolveProfile(profile, in: config)
        let brain: GbrainBrain
        do {
            brain = GbrainBrain(client: try GbrainClient(profile: profile, config: config, paths: paths()))
        } catch { throw CLIError("\(error)") }
        let state: GbrainBrain.State
        do {
            state = try await brain.ensureReady { printError("observer: \($0)") }
        } catch { throw CLIError("\(error)") }
        if !state.isManaged, Self.refusedUnmanaged.contains(command) {
            throw CLIError("profile \(profile.id) is unmanaged: Observer does not run `gbrain \(command)` on it")
        }
        let result: GbrainResult
        do {
            result = try await brain.client.run(arguments, timeout: timeout, managed: state.isManaged)
        } catch { throw CLIError("\(error)") }
        FileHandle.standardOutput.write(result.output.stdout)
        FileHandle.standardError.write(result.output.stderr)
        if result.output.timedOut { printError("observer: gbrain timed out after \(Int(timeout)) s") }
        if result.output.exitCode != 0 { throw ExitCode(result.output.exitCode) }
    }
}

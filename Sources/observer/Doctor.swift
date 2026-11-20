import ArgumentParser
import Foundation
import ObserverCore
import ObserverDiarization

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check configuration, prompts, gbrain profiles, endpoints and key files. Never prints a key.",
        discussion: "With --deep, each initialised brain is also opened with `gbrain stats` (isolated environment).")

    @Option(help: "Seconds to wait for each endpoint.") var timeout: Double = 3
    @Flag(help: "Also open every initialised brain with `gbrain stats`.") var deep = false

    func run() async throws {
        var failures = 0
        func report(_ ok: Bool, _ message: String) {
            print("\(ok ? "ok  " : "FAIL") \(message)")
            if !ok { failures += 1 }
        }
        func info(_ message: String) { print("info \(message)") }

        let paths = paths()
        info("root \(paths.root.path)")
        let store = ConfigStore(paths: paths)
        let result: ConfigStore.LoadResult
        do {
            result = try store.loadWithWarnings()
        } catch {
            report(false, "config: \(error)")
            throw ExitCode(1)
        }
        report(true, result.isDefault ? "config: no config.json yet, using defaults" : "config: \(paths.configFile.path) parsed")
        for warning in result.warnings { report(false, "config: \(warning)") }
        let issues = result.config.validate(paths: paths)
        report(issues.isEmpty, issues.isEmpty ? "config: valid" : "config: \(issues.joined(separator: "; "))")
        let config = result.config
        info("active profile \(config.activeProfileID) (\(config.profiles.count) profile(s))")
        info("user display name \(config.userDisplayName)")

        do {
            let prompts = try PromptLibrary.load()
            report(true, "prompts: \(prompts.directory.path)")
        } catch {
            report(false, "prompts: \(error)")
        }

        if let gbrain = GbrainClient.findExecutable(configured: config.gbrainPath) {
            report(true, "gbrain binary: \(gbrain.path)")
        } else {
            report(false, "gbrain binary: not found (set gbrainPath, or install it on PATH or in ~/.bun/bin)")
        }
        let models = DiarizationModelStore(directory: config.diarization.resolvedModelDirectory(paths: paths))
        if !config.diarization.enabled {
            info("diarization: disabled")
        } else if models.isInstalled {
            report(true, "diarization models: \(models.repositoryURL.path)")
        } else {
            let action = config.diarization.autoDownload
                ? "downloaded on first use, or now with `observer speakers models --download`"
                : "run `observer speakers models --download`"
            info("diarization models: missing in \(models.repositoryURL.path) (\(action))")
        }
        for profile in config.profiles {
            await checkBrain(profile, config: config, paths: paths, report: report, info: info)
        }

        let llmKey = checkKeyFile(label: "llm.apiKeyFile", config.llm.apiKeyFile, report: report)
        var sttKey: String?
        if let file = config.stt.apiKeyFile {
            sttKey = checkKeyFile(label: "stt.apiKeyFile", file, report: report)
        } else {
            info("stt.apiKeyFile: none configured")
        }
        await checkEndpoint(label: "llm", baseURL: config.llm.baseURL, key: llmKey, report: report)
        await checkEndpoint(label: "stt", baseURL: config.stt.baseURL, key: sttKey, report: report)

        if failures > 0 {
            print("\(failures) check(s) failed")
            throw ExitCode(1)
        }
        print("all checks passed")
    }

    private func checkBrain(
        _ profile: Profile, config: ObserverConfig, paths: ObserverPaths, report: (Bool, String) -> Void,
        info: (String) -> Void
    ) async {
        let label = "profile \(profile.id)"
        let provider =
            !profile.managed && profile.providerBaseURL == nil
            ? "the brain's own setting" : profile.resolvedProviderBaseURL(llm: config.llm)
        info("\(label): gbrainHome \(profile.gbrainHome), provider \(provider)")
        guard let client = try? GbrainClient(profile: profile, config: config, paths: paths) else { return }
        let brain = GbrainBrain(client: client)
        let state = brain.state
        switch state {
        case .absent: info("\(label): brain not created yet (Observer creates it on first ingestion)")
        case .incomplete: info("\(label): initialisation unfinished (resumes on next ingestion)")
        case .ready: report(true, "\(label): managed brain initialised")
        case .unmanaged(let reason): info("\(label): unmanaged (\(reason)); only put/embed/extract")
        case .foreign(let owner): report(false, "\(label): the brain belongs to profile \(owner); ingestion is refused")
        }
        let usable: Bool
        switch state {
        case .ready, .unmanaged: usable = true
        case .absent, .incomplete, .foreign: usable = false
        }
        guard deep, usable else { return }
        do {
            let result = try await client.run(["stats"], timeout: 60, managed: state.isManaged)
            let ok = result.output.exitCode == 0
            report(ok, "\(label): gbrain stats exit \(result.output.exitCode)")
        } catch {
            report(false, "\(label): gbrain stats: \(error)")
        }
    }

    /// Returns the key for use in a request; it is never printed.
    private func checkKeyFile(label: String, _ file: String, report: (Bool, String) -> Void) -> String? {
        let resolved = expandTilde(file)
        guard FileManager.default.isReadableFile(atPath: resolved),
            let data = FileManager.default.contents(atPath: resolved)
        else {
            report(false, "\(label): \(resolved) is not readable")
            return nil
        }
        let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        report(!key.isEmpty, "\(label): \(resolved) is readable\(key.isEmpty ? " but empty" : "")")
        return key.isEmpty ? nil : key
    }

    private func checkEndpoint(label: String, baseURL: String, key: String?, report: (Bool, String) -> Void) async {
        guard let base = URL(string: baseURL) else {
            report(false, "\(label) endpoint: invalid URL \(baseURL)")
            return
        }
        var request = URLRequest(url: base.appending(path: "models"), timeoutInterval: timeout)
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let ok = (200..<300).contains(code)
            report(ok, "\(label) endpoint: \(request.url?.absoluteString ?? baseURL) answered HTTP \(code)")
        } catch {
            report(false, "\(label) endpoint: \(request.url?.absoluteString ?? baseURL) unreachable (\(error.localizedDescription))")
        }
    }
}


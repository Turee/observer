import Foundation
import Synchronization
import Testing

@testable import ObserverCore

/// A stand-in for the gbrain CLI: logs its arguments, environment and working
/// directory into the working directory (the profile's gbrain home) and answers like gbrain.
private let fakeGbrainScript = #"""
    #!/bin/sh
    { printf 'ARGS:'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >> "$PWD/fake-gbrain.log"
    env | sort > "$PWD/fake-env.txt"
    pwd -P > "$PWD/fake-cwd.txt"
    case "$1" in
      init) mkdir -p "$GBRAIN_HOME/.gbrain"; echo '{"status":"success","engine":"pglite"}';;
      put) cat > "$PWD/fake-put.md"; echo "{\"slug\":\"$2\",\"status\":\"created_or_updated\",\"noop\":false,\"revision\":\"r1\"}";;
      embed) echo 'embedding...'; echo '{"embedded":3}';;
      extract) echo '{"timeline_entries_created":2}';;
      slow) echo start >> "$PWD/fake-order.log"; sleep 1; echo end >> "$PWD/fake-order.log"; echo '{}';;
      hang) sleep 30;;
      fail) echo '{"error":{"code":"pglite_busy","message":"brain is busy"}}'; exit 1;;
      *) echo '{}';;
    esac
    """#

private struct GbrainFixture {
    let root = TempRoot()
    let executable: URL
    var profile: Profile
    var config: ObserverConfig

    init(managed: Bool = true) throws {
        executable = root.url.appending(path: "bin/gbrain")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(fakeGbrainScript.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        config = ObserverConfig.defaults(paths: root.paths)
        profile = Profile(
            id: try ProfileID("work"), name: "Work", gbrainHome: root.url.appending(path: "brain").path, managed: managed,
            providerBaseURL: "http://gateway.test/v1", providerAPIKeyFile: try makeKeyFile(in: root, key: "provider-key"))
    }

    func client() throws -> GbrainClient {
        try GbrainClient(profile: profile, config: config, paths: root.paths, executable: executable)
    }

    var home: URL { URL(fileURLWithPath: profile.gbrainHome) }
    func log() -> [String] {
        ((try? String(contentsOf: home.appending(path: "fake-gbrain.log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    func childEnvironment() throws -> [String: String] {
        let text = try String(contentsOf: home.appending(path: "fake-env.txt"), encoding: .utf8)
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { result[parts[0]] = parts[1] }
        }
        // Variables the shell running the fake script adds itself.
        for key in ["PWD", "SHLVL", "_", "OLDPWD"] { result[key] = nil }
        return result
    }
}

@Suite(.serialized) struct GbrainClientTests {
    @Test func childGetsOnlyTheWhitelistAndRunsInTheHome() async throws {
        let fixture = try GbrainFixture()
        setenv("GBRAIN_DATABASE_URL", "postgres://must-not-leak", 1)
        defer { unsetenv("GBRAIN_DATABASE_URL") }
        let client = try fixture.client()
        let result = try await client.runChecked(["stats"])
        #expect(result.output.exitCode == 0)
        let environment = try fixture.childEnvironment()
        #expect(Set(environment.keys) == GbrainClient.allowedEnvironmentKeys)
        #expect(environment["GBRAIN_HOME"] == GbrainClient.standardHome(fixture.home.path))
        #expect(environment["GBRAIN_COORDINATION_HOME"] == GbrainClient.standardHome(fixture.home.path) + "/coordination")
        #expect(environment["OLLAMA_BASE_URL"] == "http://gateway.test/v1")
        #expect(environment["OLLAMA_API_KEY"] == "provider-key")
        #expect(environment["GBRAIN_SKIP_STARTUP_HOOKS"] == "1")
        #expect(environment["GBRAIN_SELF_UPGRADE_MODE"] == "off")
        #expect(environment["GBRAIN_NO_AUTOPILOT_INSTALL"] == "1")
        #expect(environment["PATH"]?.hasPrefix(fixture.executable.deletingLastPathComponent().path + ":") == true)
        let cwd = try String(contentsOf: fixture.home.appending(path: "fake-cwd.txt"), encoding: .utf8)
        let resolved = try #require(realpath(fixture.home.path, nil))
        defer { free(resolved) }
        #expect(cwd.trimmingCharacters(in: .newlines) == String(cString: resolved))
        // The key is never part of the displayable environment.
        #expect(try client.environment(includeKey: false)["OLLAMA_API_KEY"] == nil)
    }

    @Test func providerSettingsDefaultToLLMConfig() throws {
        var fixture = try GbrainFixture()
        fixture.profile.providerBaseURL = nil
        fixture.config.llm.baseURL = "http://llm.test/v1"
        #expect(try fixture.client().environment(includeKey: false)["OLLAMA_BASE_URL"] == "http://llm.test/v1")
        let environment = try fixture.client().environment(includeKey: false, managed: false)
        #expect(environment["OLLAMA_BASE_URL"] == nil)  // an existing brain keeps its own provider
        #expect(environment["GBRAIN_COORDINATION_HOME"] == nil)  // unmanaged brains keep gbrain's default
    }

    @Test func rejectsRelativeOrDotDotHomes() throws {
        var fixture = try GbrainFixture()
        fixture.profile.gbrainHome = "/tmp/x/../y"
        #expect(throws: ObserverError.self) { try fixture.client().environment(includeKey: false) }
    }

    @Test func parsesJSONAfterLogLinesAndReportsErrors() async throws {
        let fixture = try GbrainFixture()
        let client = try fixture.client()
        let embed = try await client.runChecked(["embed", "--stale", "--json"])
        #expect(embed.jsonObject()?["embedded"] as? Int == 3)
        do {
            _ = try await client.runChecked(["fail"])
            Issue.record("expected an error")
        } catch let error as GbrainError {
            #expect(error.description.contains("pglite_busy"))
            #expect(error.description.contains("exit code 1"))
        }
    }

    @Test func timeoutStopsTheProcess() async throws {
        let fixture = try GbrainFixture()
        let result = try await fixture.client().run(["hang"], timeout: 1)
        #expect(result.output.timedOut)
        #expect(result.output.wallSeconds < 10)
    }

    @Test func callsForOneHomeAreSerialised() async throws {
        let fixture = try GbrainFixture()
        let client = try fixture.client()
        async let first = client.run(["slow"])
        async let second = client.run(["slow"])
        _ = try await (first, second)
        let order = try String(contentsOf: fixture.home.appending(path: "fake-order.log"), encoding: .utf8)
        #expect(order == "start\nend\nstart\nend\n")
    }
}

@Suite(.serialized) struct GbrainBrainTests {
    @Test func managedBrainIsInitialisedLazilyAndOnce() async throws {
        let fixture = try GbrainFixture()
        let brain = GbrainBrain(client: try fixture.client())
        #expect(brain.state == .absent)
        #expect(try await brain.ensureReady() == .ready)
        let steps = fixture.log()
        #expect(steps.count == 6)
        #expect(steps[0].hasPrefix("ARGS: [init] [--pglite] [--non-interactive] [--json] [--embedding-model] [ollama:qwen3-embedding-4b] [--embedding-dimensions] [2560] [--chat-model] [ollama:qwen3.8-flash-next]"))
        #expect(steps[1] == "ARGS: [apply-migrations] [--yes] [--no-autopilot-install]")
        #expect(steps[2] == "ARGS: [config] [set] [self_upgrade.mode] [off]")
        #expect(steps[3] == "ARGS: [config] [set] [maintenance.auto] [false]")
        #expect(steps[4] == "ARGS: [config] [set] [provider_base_urls.ollama] [http://gateway.test/v1]")
        #expect(steps[5] == "ARGS: [transcripts] [archive] [off]")
        #expect(brain.state == .ready)
        #expect(FileManager.default.fileExists(atPath: fixture.home.appending(path: GbrainBrain.markerFileName).path))
        _ = try await brain.ensureReady()
        #expect(fixture.log().count == 6)  // idempotent
    }

    @Test func foreignBrainIsUnmanagedAndNeverInitialised() async throws {
        let fixture = try GbrainFixture()
        try FileManager.default.createDirectory(at: fixture.home.appending(path: ".gbrain"), withIntermediateDirectories: true)
        let brain = GbrainBrain(client: try fixture.client())
        guard case .unmanaged = brain.state else {
            Issue.record("expected unmanaged, got \(brain.state)")
            return
        }
        _ = try await brain.ensureReady()
        #expect(fixture.log().isEmpty)
        let report = try await GbrainIngestor(brain: brain).ingest(
            BrainPage(slug: "notes/x", markdown: "# X\n", isMeeting: false)) { _ in }
        #expect(fixture.log() == ["ARGS: [put] [notes/x] [--force] [--content-origin] [tool_output] [--json]", "ARGS: [embed] [--stale] [--json]"])
        #expect(report.managed == false)
        #expect(report.embeddedChunks == 3)
        #expect(try fixture.childEnvironment()["GBRAIN_COORDINATION_HOME"] == nil)
    }

    /// Review finding: two profiles pointed at one brain (through another spelling of the path)
    /// must not both write to it. The marker names the owner.
    @Test func brainOfAnotherProfileIsRefused() async throws {
        let fixture = try GbrainFixture()
        _ = try await GbrainBrain(client: try fixture.client()).ensureReady()
        for managed in [true, false] {
            var other = fixture.profile
            other.id = try ProfileID("other")
            other.managed = managed
            let brain = GbrainBrain(
                client: try GbrainClient(
                    profile: other, config: fixture.config, paths: fixture.root.paths, executable: fixture.executable))
            #expect(brain.state == .foreign(owner: "work"))
            await #expect(throws: ObserverError.self) { try await brain.ensureReady() }
            await #expect(throws: ObserverError.self) { try await brain.put(slug: "notes/x", markdown: "# X\n") }
            await #expect(throws: ObserverError.self) { try await brain.embedStale() }
        }
        #expect(fixture.log().count == 6)  // only the owner's init ran
    }

    /// Review finding: an existing brain inherited llm.baseURL as OLLAMA_BASE_URL.
    @Test func existingBrainKeepsItsOwnProviderUnlessTheProfileNamesOne() throws {
        var fixture = try GbrainFixture(managed: false)
        fixture.profile.providerBaseURL = nil
        #expect(try fixture.client().environment(includeKey: false, managed: false)["OLLAMA_BASE_URL"] == nil)
        fixture.profile.providerBaseURL = "http://127.0.0.1:8001/v1"
        #expect(
            try fixture.client().environment(includeKey: false, managed: false)["OLLAMA_BASE_URL"]
                == "http://127.0.0.1:8001/v1")
    }

    @Test func unmanagedProfileWithoutBrainIsAnError() async throws {
        let fixture = try GbrainFixture(managed: false)
        let brain = GbrainBrain(client: try fixture.client())
        await #expect(throws: ObserverError.self) { try await brain.ensureReady() }
        #expect(fixture.log().isEmpty)
    }

    @Test func meetingIngestionPutsEmbedsAndExtracts() async throws {
        let fixture = try GbrainFixture()
        let brain = GbrainBrain(client: try fixture.client())
        let page = BrainPage(slug: "meetings/2026-11-18-x-abc123", markdown: "---\ntype: meeting\n---\n\n# X\n", isMeeting: true)
        let report = try await GbrainIngestor(brain: brain).ingest(page) { _ in }
        #expect(fixture.log().suffix(3) == [
            "ARGS: [put] [meetings/2026-11-18-x-abc123] [--force] [--content-origin] [tool_output] [--json]",
            "ARGS: [embed] [--stale] [--json]",
            "ARGS: [extract] [timeline] [--from-meetings] [--source] [db] [--json]",
        ])
        #expect(try String(contentsOf: fixture.home.appending(path: "fake-put.md"), encoding: .utf8) == page.markdown)
        #expect(report.slug == page.slug)
        #expect(report.putStatus == "created_or_updated")
        #expect(report.timelineEntries == 2)
        #expect(report.managed)
    }
}

@Suite(.serialized) struct ChildProcessesTests {
    /// Review finding: quitting during ingestion left the gbrain child running.
    @Test func terminateStopsARunningChild() async throws {
        let root = TempRoot()
        let started = Mutex<pid_t?>(nil)
        let run = Task {
            try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], environment: [:],
                workingDirectory: root.url, stdin: nil, timeout: 60, onStart: { pid in started.withLock { $0 = pid } })
        }
        let deadline = Date().addingTimeInterval(5)
        while started.withLock({ $0 }) == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let pid = try #require(started.withLock { $0 })
        #expect(ChildProcesses.running.contains(pid))
        let stopping = Date()
        // terminateAll() does the same for every child; only this one is stopped
        // here because other suites run gbrain fakes in parallel.
        ChildProcesses.terminate([pid], grace: 2)
        let output = try await run.value
        #expect(Date().timeIntervalSince(stopping) < 1.5)  // SIGTERM worked, no SIGKILL needed
        #expect(output.exitCode == 128 + SIGTERM)
        #expect(!ChildProcesses.running.contains(pid))
    }
}

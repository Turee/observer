import Foundation
import Testing

@testable import ObserverCore

/// A throwaway root under $TMPDIR, removed when the test ends.
final class TempRoot {
    let url: URL
    var paths: ObserverPaths { ObserverPaths(root: url) }

    init() {
        url = FileManager.default.temporaryDirectory.appending(path: "observer-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

@Suite struct ProfileIDTests {
    @Test(arguments: ["default", "work", "a-b-1", "x", String(repeating: "a", count: 64)])
    func accepts(_ value: String) throws {
        #expect(try ProfileID(value).rawValue == value)
    }

    @Test(arguments: ["", "Work", "a_b", "../x", "a/b", "a b", "ä", String(repeating: "a", count: 65)])
    func rejects(_ value: String) {
        #expect(throws: ObserverError.self) { try ProfileID(value) }
        #expect(ProfileID(rawValue: value) == nil)
    }

    @Test func decodingValidates() {
        #expect(throws: (any Error).self) { try JSONDecoder().decode(ProfileID.self, from: Data("\"../evil\"".utf8)) }
    }
}

@Suite struct PathsTests {
    @Test func environmentOverride() {
        let paths = ObserverPaths.fromEnvironment(["OBSERVER_HOME": "/tmp/obs-x"])
        #expect(paths.root.path == "/tmp/obs-x")
        #expect(paths.configFile.path == "/tmp/obs-x/config.json")
        let id = try! ProfileID("work")
        #expect(paths.sessionsDirectory(id).path == "/tmp/obs-x/profiles/work/sessions")
    }

    @Test func defaultRoot() {
        let paths = ObserverPaths.fromEnvironment([:])
        #expect(paths.root.path.hasSuffix("/Library/Application Support/Observer"))
    }

    @Test func tildeExpansion() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(expandTilde("~/x/y") == home + "/x/y")
        #expect(expandTilde("/abs") == "/abs")
    }
}

@Suite struct ConfigTests {
    @Test func defaultsMatchSpecification() {
        let root = TempRoot()
        let config = ObserverConfig.defaults(paths: root.paths)
        #expect(config.version == 1)
        #expect(config.activeProfileID.rawValue == "default")
        #expect(config.profiles.count == 1)
        #expect(config.profiles[0].gbrainURL == nil && !config.profiles[0].isConnected)
        #expect(config.llm.baseURL == "http://agentgateway.dokploy.internal/v1")
        #expect(config.llm.model == "qwen3.8-flash-next")
        #expect(config.llm.apiKeyFile == "~/.secrets/agentgateway.dokploy.internal.api-key")
        #expect(config.stt.baseURL == "http://127.0.0.1:8178/v1")
        #expect(config.stt.model == "whisper-fi")
        #expect(config.stt.language == "fi")
        #expect(config.stt.apiKeyFile == nil)
        #expect(config.validate(paths: root.paths).isEmpty)
    }

    @Test func missingFileGivesDefaultsWithoutWriting() throws {
        let root = TempRoot()
        let result = try ConfigStore(paths: root.paths).loadWithWarnings()
        #expect(result.isDefault)
        #expect(!FileManager.default.fileExists(atPath: root.paths.configFile.path))
    }

    @Test func roundTrip() throws {
        let root = TempRoot()
        let store = ConfigStore(paths: root.paths)
        var config = ObserverConfig.defaults(paths: root.paths)
        try config.addProfile(id: ProfileID("work"), name: "Work", paths: root.paths)
        try config.set(key: "stt.apiKeyFile", value: "/keys/stt")
        try store.save(config)
        #expect(try store.load() == config)
        // No stray temp files from the atomic write.
        let names = try FileManager.default.contentsOfDirectory(atPath: root.url.path)
        #expect(names == ["config.json"])
    }

    @Test func tolerantDecoding() throws {
        let root = TempRoot()
        let json = """
            {
              "version": 1,
              "futureField": {"anything": true},
              "activeProfileID": "missing",
              "profiles": [
                {"id": "work", "name": "Work"},
                {"id": "Bad ID", "name": "x", "gbrainHome": "/x"},
                {"name": "no id"},
                {"id": "work", "name": "dup"},
                {"id": "home", "gbrainHome": "/Users/x/brains/home"}
              ],
              "llm": {"model": "other-model", "baseURL": 42},
              "stt": {"apiKeyFile": ""}
            }
            """
        try FileManager.default.createDirectory(at: root.url, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: root.paths.configFile)
        let result = try ConfigStore(paths: root.paths).loadWithWarnings()
        let config = result.config
        #expect(config.profiles.map(\.id.rawValue) == ["work", "home"])
        #expect(config.profiles[0].name == "Work")
        #expect(config.profiles[1].name == "home")
        #expect(config.activeProfileID.rawValue == "work")
        #expect(config.llm.model == "other-model")
        #expect(config.llm.baseURL == LLMConfig.defaultBaseURL)
        #expect(config.stt == STTConfig())
        #expect(result.warnings.count == 4)  // two invalid, one duplicate, one missing active profile
    }

    @Test func emptyObjectDecodesToDefaults() throws {
        let root = TempRoot()
        try Data("{}".utf8).write(to: root.paths.configFile)
        let config = try ConfigStore(paths: root.paths).load()
        #expect(config == ObserverConfig.defaults(paths: root.paths))
    }

    @Test func invalidJSONIsAnError() throws {
        let root = TempRoot()
        try Data("{not json".utf8).write(to: root.paths.configFile)
        #expect(throws: ObserverError.self) { try ConfigStore(paths: root.paths).load() }
    }

    @Test func profileManagement() throws {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        let work = try ProfileID("work")
        try config.addProfile(id: work, name: "Work", paths: root.paths) {
            try $0.set(key: "gbrainURL", value: "http://127.0.0.1:7433/mcp/")
            try $0.set(key: "gbrainCredentials", value: "/keys/work.json")
        }
        #expect(config.profile(work)?.gbrainURL == "http://127.0.0.1:7433")
        #expect(config.profile(work)?.isConnected == true)
        #expect(throws: ObserverError.self) { try config.addProfile(id: work, name: "again", paths: root.paths) }
        #expect(throws: ObserverError.self) {
            try config.addProfile(id: ProfileID("rel"), name: "r", paths: root.paths) {
                try $0.set(key: "gbrainURL", value: "http://127.0.0.1:7433")
                try $0.set(key: "gbrainCredentials", value: "relative/creds.json")
            }
        }
        #expect(throws: ObserverError.self) {
            try config.addProfile(id: ProfileID("ftp"), name: "f", paths: root.paths) {
                try $0.set(key: "gbrainURL", value: "ftp://brain")
            }
        }
        // Half a connection is refused.
        #expect(throws: ObserverError.self) {
            try config.addProfile(id: ProfileID("half"), name: "h", paths: root.paths) {
                try $0.set(key: "gbrainURL", value: "http://127.0.0.1:7433")
            }
        }
        try config.useProfile(work)
        #expect(config.activeProfile?.name == "Work")
        #expect(throws: ObserverError.self) { try config.removeProfile(work) }
        try config.removeProfile(ObserverConfig.defaultProfileID)
        #expect(config.profiles.map(\.id) == [work])
        #expect(throws: ObserverError.self) { try config.useProfile(ProfileID("nope")) }
    }

    /// Profiles never share a credentials file (through case or a symlink) nor a
    /// server (whatever the client): each profile is its own brain.
    @Test func profilesCannotShareACredential() throws {
        let root = TempRoot()
        let directory = root.url.appending(path: "creds")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func credential(_ name: String, client: String) throws -> String {
            let url = directory.appending(path: name)
            try Data(#"{"client_id":"\#(client)","client_secret":"s","mcp_url":"http://127.0.0.1:7533/mcp"}"#.utf8)
                .write(to: url)
            return url.path
        }
        let first = try credential("A.json", client: "gbrain_cl_one")
        let copy = try credential("copy.json", client: "gbrain_cl_one")
        let other = try credential("other.json", client: "gbrain_cl_two")
        let link = directory.appending(path: "link.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: first)
        var config = ObserverConfig.defaults(paths: root.paths)
        func add(_ id: String, url: String = "http://127.0.0.1:7533", file: String) throws {
            try config.addProfile(id: ProfileID(id), name: id, paths: root.paths) {
                try $0.set(key: "gbrainURL", value: url)
                try $0.set(key: "gbrainCredentials", value: file)
            }
        }
        try add("a", file: first)
        for (id, file) in [("b", directory.appending(path: "a.json").path), ("c", link.path), ("d", copy)] {
            #expect(throws: ObserverError.self, "\(id)") { try add(id, file: file) }
        }
        // The same server under another spelling, even with another client, would share a brain.
        #expect(throws: ObserverError.self) { try add("f", url: "http://localhost:7533/", file: other) }
        #expect(throws: ObserverError.self) { try add("g", file: other) }
        // Another client on another server is fine.
        try add("e", url: "http://127.0.0.1:7534", file: other)
        #expect(config.profiles.map(\.id.rawValue) == ["default", "a", "e"])
        #expect(config.validate(paths: root.paths).isEmpty)
    }

    /// Review finding: a new profile with a removed profile's id inherited its sessions and voice prints.
    @Test func refusesToReuseALeftoverProfileDirectory() throws {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        let work = try ProfileID("work")
        try FileManager.default.createDirectory(
            at: root.paths.sessionsDirectory(work), withIntermediateDirectories: true)
        #expect(throws: ObserverError.self) {
            try config.addProfile(id: work, name: "Work", paths: root.paths)
        }
        #expect(config.profile(work) == nil)
    }

    @Test func setKeys() throws {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        try config.set(key: "llm.model", value: "m2")
        try config.set(key: "stt.language", value: "sv")
        try config.set(key: "stt.apiKeyFile", value: "/k")
        #expect(config.llm.model == "m2")
        #expect(config.stt.language == "sv")
        #expect(config.stt.apiKeyFile == "/k")
        try config.set(key: "stt.apiKeyFile", value: "")
        #expect(config.stt.apiKeyFile == nil)
        #expect(throws: ObserverError.self) { try config.set(key: "llm.apiKey", value: "secret") }
    }

    @Test func validationFindsProblems() {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        config.llm.baseURL = "not a url"
        config.stt.model = ""
        config.version = 99
        let issues = config.validate(paths: root.paths)
        #expect(issues.count == 3)
    }
}

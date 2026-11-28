import Foundation
import ObserverTestSupport
import Testing

@testable import ObserverCore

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
        #expect(config.profiles[0].brain == BrainConnection() && !BrainEngines.fake.isConnected(config.profiles[0]))
        // The chat model and speech-to-text are on the OpenAI-compatible provider with its defaults and no key file.
        #expect(config.llm == ProviderConnection(kind: "openai-compatible"))
        #expect(config.stt == ProviderConnection(kind: "openai-compatible"))
        #expect(config.validate(paths: root.paths, engines: .fake, providers: .fake).isEmpty)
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
        try config.addProfile(id: ProfileID("work"), name: "Work", paths: root.paths, engines: .fake)
        try config.set(key: "stt.model", value: "other", providers: .fake)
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
        #expect(config.llm["model"] == "other-model")
        #expect(config.llm["baseURL"] == nil)
        #expect(config.llm["apiKeyFile"] == ObserverConfig.legacyLLMKeyFile)
        #expect(config.stt == ProviderConnection())
        #expect(result.warnings.count == 4)  // two invalid, one duplicate, one missing active profile
    }

    @Test func emptyObjectDecodesToDefaults() throws {
        let root = TempRoot()
        try Data("{}".utf8).write(to: root.paths.configFile)
        let config = try ConfigStore(paths: root.paths).load()
        // A file without `llm` is from before the key file became optional and keeps the default one.
        var expected = ObserverConfig.defaults(paths: root.paths)
        expected.llm["apiKeyFile"] = ObserverConfig.legacyLLMKeyFile
        #expect(config == expected)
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
        let engines = BrainEngines.fake
        try config.addProfile(id: work, name: "Work", paths: root.paths, engines: engines) {
            try $0.set(key: "url", value: "http://one/", engines: engines)
            try $0.set(key: "token", value: "/keys/work.json", engines: engines)
        }
        #expect(config.profile(work)?.brain["url"] == "http://one")
        #expect(config.profile(work).map(engines.isConnected) == true)
        #expect(throws: ObserverError.self) {
            try config.addProfile(id: work, name: "again", paths: root.paths, engines: engines)
        }
        // The engine refuses a value, or two profiles on one store.
        #expect(throws: ObserverError.self) {
            try config.addProfile(id: ProfileID("bad"), name: "b", paths: root.paths, engines: engines) {
                try $0.set(key: "url", value: "http://bad", engines: engines)
            }
        }
        #expect(throws: ObserverError.self) {
            try config.addProfile(id: ProfileID("same"), name: "s", paths: root.paths, engines: engines) {
                try $0.set(key: "url", value: "http://one", engines: engines)
                try $0.set(key: "token", value: "/keys/same.json", engines: engines)
            }
        }
        // Half a connection is refused.
        #expect(throws: ObserverError.self) {
            try config.addProfile(id: ProfileID("half"), name: "h", paths: root.paths, engines: engines) {
                try $0.set(key: "url", value: "http://two", engines: engines)
            }
        }
        try config.useProfile(work)
        #expect(config.activeProfile?.name == "Work")
        #expect(throws: ObserverError.self) { try config.removeProfile(work) }
        try config.removeProfile(ObserverConfig.defaultProfileID)
        #expect(config.profiles.map(\.id) == [work])
        #expect(throws: ObserverError.self) { try config.useProfile(ProfileID("nope")) }
    }

    /// Review finding: a new profile with a removed profile's id inherited its sessions and voice prints.
    @Test func refusesToReuseALeftoverProfileDirectory() throws {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        let work = try ProfileID("work")
        try FileManager.default.createDirectory(
            at: root.paths.sessionsDirectory(work), withIntermediateDirectories: true)
        #expect(throws: ObserverError.self) {
            try config.addProfile(id: work, name: "Work", paths: root.paths, engines: .fake)
        }
        #expect(config.profile(work) == nil)
    }

    @Test func setKeys() throws {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        try config.set(key: "llm.model", value: "m2", providers: .fake)
        try config.set(key: "stt.address", value: "http://stt/", providers: .fake)  // an alias, normalised
        try config.set(key: "userDisplayName", value: "Maija", providers: .fake)
        #expect(config.llm["model"] == "m2")
        #expect(config.stt["url"] == "http://stt")
        #expect(config.userDisplayName == "Maija")
        try config.set(key: "stt.url", value: " ", providers: .fake)
        #expect(config.stt["url"] == nil)
        #expect(throws: ObserverError.self) { try config.set(key: "llm.apiKey", value: "secret", providers: .fake) }
        #expect(throws: ObserverError.self) { try config.set(key: "llm.url", value: "http://bad", providers: .fake) }
        // Without the registries only the other keys can be set.
        #expect(throws: ObserverError.self) { try config.set(key: "llm.model", value: "m3") }
    }

    @Test func validationFindsProblems() {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        config.llm["url"] = "http://bad"  // hand-edited past the provider's check
        config.version = 99
        let issues = config.validate(paths: root.paths, engines: .fake, providers: .fake)
        #expect(issues.count == 2)
        #expect(issues.contains("llm.url: bad url http://bad"))
    }
}

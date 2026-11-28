import Foundation
import ObserverTestSupport
import Testing

@testable import ObserverCore
@testable import ObserverGbrain

/// The registry the live app uses, with gbrain only.
let gbrainOnly = BrainEngines([GbrainBackend()])

@Suite struct GbrainEngineTests {
    let root = TempRoot()

    /// The core decodes the old keys into the settings this engine reads.
    @Test func oldConfigConnectsTheSameServer() throws {
        let json = #"{"profiles":[{"id":"work","gbrainURL":"http://127.0.0.1:7533","gbrainCredentialsFile":"/c.json"}]}"#
        let profile = try #require(try JSONDecoder().decode(ObserverConfig.self, from: Data(json.utf8)).profiles.first)
        #expect(profile.brain == GbrainBackend.connection(url: "http://127.0.0.1:7533", credentialsFile: "/c.json"))
        #expect(BrainConnection.legacyKind == GbrainBackend.engineKind)
        #expect(gbrainOnly.isConnected(profile))
        let client = try GbrainServerClient(profile: profile, transport: FakeGbrainServer())
        #expect(client.server.description == "http://127.0.0.1:7533" && client.credentialsFile == "/c.json")
    }

    /// The settable keys from before engines had names still work, and the URL is normalised.
    @Test func oldKeysAndNormalisation() throws {
        var config = ObserverConfig.defaults(paths: root.paths)
        let work = try ProfileID("work")
        try config.addProfile(id: work, name: "Work", paths: root.paths, engines: gbrainOnly) {
            try $0.set(key: "gbrainURL", value: "http://127.0.0.1:7433/mcp/", engines: gbrainOnly)
            try $0.set(key: "gbrainCredentials", value: "/keys/work.json", engines: gbrainOnly)
        }
        let profile = try #require(config.profile(work))
        #expect(profile.brain == GbrainBackend.connection(url: "http://127.0.0.1:7433", credentialsFile: "/keys/work.json"))
        var renamed = profile
        try renamed.set(key: "gbrainCredentialsFile", value: "~/keys/other.json", engines: gbrainOnly)
        try renamed.set(key: "url", value: "https://brain.example/", engines: gbrainOnly)
        #expect(renamed.brain.settings == ["url": "https://brain.example", "credentialsFile": "~/keys/other.json"])
        #expect(gbrainOnly.settableKeys(for: profile) == ["name", "engine", "url", "credentialsFile"])
    }

    @Test func refusesBadValuesAndHalfAConnection() throws {
        var config = ObserverConfig.defaults(paths: root.paths)
        func add(_ id: String, _ changes: [(String, String)]) throws {
            try config.addProfile(id: ProfileID(id), name: id, paths: root.paths, engines: gbrainOnly) { profile in
                for (key, value) in changes { try profile.set(key: key, value: value, engines: gbrainOnly) }
            }
        }
        #expect(throws: ObserverError.self) {
            try add("rel", [("url", "http://127.0.0.1:7433"), ("credentialsFile", "relative/creds.json")])
        }
        #expect(throws: ObserverError.self) { try add("ftp", [("url", "ftp://brain")]) }
        #expect(throws: ObserverError.self) { try add("half", [("url", "http://127.0.0.1:7433")]) }
        let half = config.profiles[0]
        var edited = half
        edited.brain = GbrainBackend.connection(url: "http://127.0.0.1:7433", credentialsFile: nil)
        config.profiles[0] = edited
        #expect(
            config.validate(paths: root.paths, engines: gbrainOnly, providers: .fake)
                == ["profile default: set both the gbrain server and the credentials file, or neither"])
        // A hand-edited file with a relative path or a bad URL is reported.
        edited.brain = GbrainBackend.connection(url: "brain:7433", credentialsFile: "creds.json")
        config.profiles[0] = edited
        #expect(config.validate(paths: root.paths, engines: gbrainOnly, providers: .fake).count == 2)
    }

    /// Profiles never share a credentials file (through case or a symlink) nor a
    /// server (whatever the client): each profile is its own brain.
    @Test func profilesCannotShareACredential() throws {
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
            try config.addProfile(id: ProfileID(id), name: id, paths: root.paths, engines: gbrainOnly) {
                try $0.set(key: "url", value: url, engines: gbrainOnly)
                try $0.set(key: "credentialsFile", value: file, engines: gbrainOnly)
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
        #expect(config.validate(paths: root.paths, engines: gbrainOnly, providers: .fake).isEmpty)
    }

    /// The routing backend hands a gbrain profile to this engine.
    @Test func routesThroughTheRegistry() async throws {
        let engines = BrainEngines([GbrainBackend(transport: FakeGbrainServer())])
        var profile = Profile(id: try ProfileID("work"), name: "Työ")
        #expect(await engines.check(profile, timeout: 10).outcome == .notConfigured)
        #expect(throws: GbrainBackend.notConnected(profile.id)) { try engines.ingestor(for: profile) }
        profile.brain = GbrainBackend.connection(url: "http://127.0.0.1:7533", credentialsFile: try writeCredentials(in: root))
        #expect(await engines.check(profile, timeout: 10).outcome == .connected)
        #expect(engines.name(for: profile) == "gbrain")
    }
}

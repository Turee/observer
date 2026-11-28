import Foundation
import ObserverTestSupport
import Testing

@testable import ObserverCore

@Suite struct ConfigPipelineFieldsTests {
    /// A config.json written by the version that drove the gbrain CLI: its
    /// per-profile brain fields and `gbrainPath` are ignored, and the profile is
    /// not connected.
    @Test func cliEraConfigDecodesWithTheBrainFieldsIgnored() throws {
        let json = #"""
            {"version":1,"activeProfileID":"default","gbrainPath":"/opt/gbrain",
             "profiles":[{"id":"default","name":"Default","gbrainHome":"/tmp/b","managed":false,
                          "providerBaseURL":"http://p/v1","providerAPIKeyFile":"~/k","embeddingModel":"m",
                          "embeddingDimensions":1024,"factsBackstop":true}],
             "llm":{"baseURL":"http://g/v1","model":"m","apiKeyFile":"~/k"},"stt":{"baseURL":"http://s/v1","model":"w","language":"fi"}}
            """#
        let config = try JSONDecoder().decode(ObserverConfig.self, from: Data(json.utf8))
        #expect(config.userDisplayName == "Minä")
        #expect(config.decodeWarnings.isEmpty)
        let profile = try #require(config.profiles.first)
        #expect(profile == Profile(id: ObserverConfig.defaultProfileID, name: "Default"))
        #expect(!BrainEngines.fake.isConnected(profile))
        // Saving writes only the current fields.
        let encoded = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        for dropped in ["gbrainHome", "managed", "providerBaseURL", "embeddingModel", "factsBackstop", "gbrainPath"] {
            #expect(!encoded.contains(dropped), "\(dropped)")
        }
    }

    @Test func connectionRoundTrips() throws {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        config.userDisplayName = "Ture"
        let engines = BrainEngines.fake
        try config.addProfile(id: try ProfileID("real"), name: "Real", paths: root.paths, engines: engines) {
            try $0.set(key: "url", value: "http://localhost:7433", engines: engines)
            try $0.set(key: "token", value: "~/creds/real.json", engines: engines)
        }
        let store = ConfigStore(paths: root.paths)
        try store.save(config)
        let loaded = try store.load()
        #expect(loaded == config)
        #expect(loaded.profile(try ProfileID("real"))?.brain["token"] == "~/creds/real.json")
    }

    @Test func blankConnectionFieldsMeanNotConnected() throws {
        let json = #"{"profiles":[{"id":"a","gbrainURL":"  ","gbrainCredentialsFile":""}],"userDisplayName":"  "}"#
        let config = try JSONDecoder().decode(ObserverConfig.self, from: Data(json.utf8))
        let profile = try #require(config.profiles.first)
        #expect(profile.brain == BrainConnection(kind: "gbrain"))
        #expect(config.userDisplayName == "Minä")
    }

    @Test func settingKeys() throws {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        try config.set(key: "userDisplayName", value: "Ture")
        #expect(config.userDisplayName == "Ture")
        #expect(throws: ObserverError.self) { try config.set(key: "userDisplayName", value: " ") }
        #expect(throws: ObserverError.self) { try config.set(key: "gbrainPath", value: "/x") }
        let engines = BrainEngines.fake
        var profile = try #require(config.profiles.first)
        try profile.set(key: "url", value: "https://brain.example/", engines: engines)
        try profile.set(key: "token", value: "/c.json", engines: engines)
        #expect(profile.brain["url"] == "https://brain.example" && engines.isConnected(profile))
        try profile.set(key: "url", value: "", engines: engines)
        #expect(profile.brain["url"] == nil && !engines.isConnected(profile))
        #expect(throws: ObserverError.self) { try profile.set(key: "url", value: "bad", engines: engines) }
        #expect(throws: ObserverError.self) { try profile.set(key: "managed", value: "false", engines: engines) }
        config.profiles[0] = profile
        #expect(config.validate(paths: root.paths, engines: engines, providers: .fake).contains { $0.contains("both") })
    }
}

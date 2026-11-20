import Foundation
import Testing

@testable import ObserverCore

@Suite struct ConfigPipelineFieldsTests {
    /// A config.json written before the pipeline fields existed.
    @Test func oldConfigDecodesWithDefaults() throws {
        let json = #"""
            {"version":1,"activeProfileID":"default","profiles":[{"id":"default","name":"Default","gbrainHome":"/tmp/b"}],
             "llm":{"baseURL":"http://g/v1","model":"m","apiKeyFile":"~/k"},"stt":{"baseURL":"http://s/v1","model":"w","language":"fi"}}
            """#
        let config = try JSONDecoder().decode(ObserverConfig.self, from: Data(json.utf8))
        #expect(config.userDisplayName == "Minä")
        #expect(config.gbrainPath == nil)
        let profile = try #require(config.profiles.first)
        #expect(profile.managed)
        #expect(profile.providerBaseURL == nil)
        #expect(profile.resolvedProviderBaseURL(llm: config.llm) == "http://g/v1")
        #expect(profile.resolvedProviderAPIKeyFile(llm: config.llm) == "~/k")
        #expect(profile.embeddingModel == "qwen3-embedding-4b")
        #expect(profile.embeddingDimensions == 2560)
        #expect(profile.factsBackstop == false)
    }

    @Test func newFieldsRoundTrip() throws {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        config.userDisplayName = "Ture"
        try config.addProfile(id: try ProfileID("real"), name: "Real", gbrainHome: "/Users/x", paths: root.paths) {
            $0.managed = false
            $0.providerBaseURL = "http://127.0.0.1:8001/v1"
            $0.embeddingDimensions = 1024
        }
        let store = ConfigStore(paths: root.paths)
        try store.save(config)
        let loaded = try store.load()
        #expect(loaded == config)
        #expect(loaded.profile(try ProfileID("real"))?.managed == false)
        #expect(loaded.profile(try ProfileID("real"))?.embeddingDimensions == 1024)
    }

    @Test func badNewFieldsFallBack() throws {
        let json = #"{"profiles":[{"id":"a","managed":"yes","embeddingDimensions":-5,"embeddingModel":"","providerBaseURL":""}],"userDisplayName":"  "}"#
        let config = try JSONDecoder().decode(ObserverConfig.self, from: Data(json.utf8))
        let profile = try #require(config.profiles.first)
        #expect(profile.managed)
        #expect(profile.embeddingDimensions == 2560)
        #expect(profile.embeddingModel == "qwen3-embedding-4b")
        #expect(profile.providerBaseURL == nil)
        #expect(config.userDisplayName == "Minä")
    }

    @Test func settingKeys() throws {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        try config.set(key: "userDisplayName", value: "Ture")
        #expect(config.userDisplayName == "Ture")
        #expect(throws: ObserverError.self) { try config.set(key: "userDisplayName", value: " ") }
        var profile = try #require(config.profiles.first)
        try profile.set(key: "managed", value: "false")
        try profile.set(key: "providerBaseURL", value: "http://x/v1")
        try profile.set(key: "factsBackstop", value: "true")
        #expect(!profile.managed && profile.factsBackstop && profile.providerBaseURL == "http://x/v1")
        try profile.set(key: "providerBaseURL", value: "")
        #expect(profile.providerBaseURL == nil)
        #expect(throws: ObserverError.self) { try profile.set(key: "embeddingDimensions", value: "0") }
        #expect(throws: ObserverError.self) { try profile.set(key: "bogus", value: "1") }
        config.profiles[0].providerBaseURL = "ftp://x"
        #expect(config.validate(paths: root.paths).contains { $0.contains("providerBaseURL") })
    }
}

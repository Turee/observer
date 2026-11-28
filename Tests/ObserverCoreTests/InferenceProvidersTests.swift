import Foundation
import ObserverTestSupport
import Testing

@testable import ObserverCore

@Suite struct InferenceProvidersTests {
    func decode(_ json: String) throws -> ObserverConfig {
        try JSONDecoder().decode(ObserverConfig.self, from: Data(json.utf8))
    }

    func encode(_ config: ObserverConfig) throws -> [String: Any] {
        let data = try JSONEncoder().encode(config)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// Two speech providers, `alpha` (the default) and `beta`, which needs a token.
    let speech = SpeechProviders([
        FakeInferenceProvider(kind: "alpha"), FakeInferenceProvider(kind: "beta", needsToken: true),
        FakeInferenceProvider(kind: "alpha", name: "a second alpha"),
    ])

    @Test func oldFormatDecodesAsTheOpenAICompatibleProvider() throws {
        let config = try decode(
            #"""
            {"llm": {"baseURL": "http://gateway.example/v1", "model": "chat-model", "apiKeyFile": "~/keys/llm"},
             "stt": {"baseURL": "http://speech.example/v1", "model": "speech-model", "language": "sv"}}
            """#)
        #expect(
            config.llm
                == ProviderConnection(
                    kind: "openai-compatible",
                    settings: ["baseURL": "http://gateway.example/v1", "model": "chat-model", "apiKeyFile": "~/keys/llm"]))
        #expect(
            config.stt
                == ProviderConnection(
                    kind: "openai-compatible",
                    settings: ["baseURL": "http://speech.example/v1", "model": "speech-model", "language": "sv"]))
    }

    /// An old `llm` object without a key file used the default one, and still does; a new one has none.
    @Test func oldFormatLLMWithoutAKeyFileKeepsTheDefaultKeyFile() throws {
        let old = try decode(#"{"llm": {"model": "chat-model"}, "stt": {"apiKeyFile": ""}}"#)
        #expect(old.llm["apiKeyFile"] == "~/.config/observer/llm.api-key")
        #expect(old.stt == ProviderConnection())
        let blank = try decode(#"{"llm": {"model": "chat-model", "apiKeyFile": " "}}"#)
        #expect(blank.llm["apiKeyFile"] == nil)
        let new = try decode(#"{"llm": {"kind": "openai-compatible", "settings": {"model": "chat-model"}}}"#)
        #expect(new.llm["apiKeyFile"] == nil)
        // `null` (or any value that is not a string) was no key file then, and a
        // file without `llm`, or with one that is not an object, had the default.
        let null = try decode(#"{"llm": {"baseURL": "https://gw.example/v1", "apiKeyFile": null}}"#)
        #expect(null.llm["apiKeyFile"] == "~/.config/observer/llm.api-key")
        #expect(null.llm["baseURL"] == "https://gw.example/v1")
        let keyed = ProviderConnection(settings: ["apiKeyFile": "~/.config/observer/llm.api-key"])
        #expect(try decode("{}").llm == keyed)
        #expect(try decode(#"{"llm": null}"#).llm == keyed)
        #expect(try decode(#"{"llm": "chat"}"#).llm == keyed)
        #expect(try decode("{}").stt == ProviderConnection())
    }

    /// A first run is on the providers the caller names (the build's defaults),
    /// and uses the old default key file only when it is there.
    @Test func firstRunUsesTheGivenProvidersAndAnExistingDefaultKeyFile() throws {
        let root = TempRoot()
        let elsewhere = ConfigStore(paths: root.paths, chatKind: "alpha", speechKind: "beta", keyFileExists: { _ in true })
        let fresh = try elsewhere.loadWithWarnings()
        #expect(fresh.isDefault)
        #expect(fresh.config.llm == ProviderConnection(kind: "alpha"))
        #expect(fresh.config.stt == ProviderConnection(kind: "beta"))

        let withKey = ConfigStore(paths: root.paths, keyFileExists: { $0 == "~/.config/observer/llm.api-key" })
        #expect(try withKey.load().llm == ProviderConnection(settings: ["apiKeyFile": "~/.config/observer/llm.api-key"]))
        let withoutKey = ConfigStore(paths: root.paths, keyFileExists: { _ in false })
        #expect(try withoutKey.load().llm == ProviderConnection())
        #expect(try withoutKey.load() == ObserverConfig.defaults(paths: root.paths))
    }

    @Test func newShapeRoundTripsAndOldFilesAreSavedInIt() throws {
        let root = TempRoot()
        let store = ConfigStore(paths: root.paths)
        try Data(
            #"{"llm": {"baseURL": "http://gateway.example/v1", "apiKeyFile": "~/keys/llm"}, "stt": {"language": "sv"}}"#
                .utf8
        ).write(to: root.paths.configFile)
        let loaded = try store.load()
        try store.save(loaded)
        #expect(try store.load() == loaded)
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: root.paths.configFile)) as? [String: Any])
        let llm = try #require(saved["llm"] as? [String: Any])
        #expect(Set(llm.keys) == ["kind", "settings"])
        #expect(llm["kind"] as? String == "openai-compatible")
        #expect(llm["settings"] as? [String: String] == ["baseURL": "http://gateway.example/v1", "apiKeyFile": "~/keys/llm"])
        #expect((saved["stt"] as? [String: Any])?["settings"] as? [String: String] == ["language": "sv"])

        var config = ObserverConfig.defaults(paths: root.paths)
        config.llm = ProviderConnection(kind: "alpha", settings: ["url": "http://alpha.example", "model": "a-1"])
        config.stt = ProviderConnection(kind: "beta", settings: ["token": "/keys/beta"])
        try store.save(config)
        #expect(try store.load() == config)
    }

    /// A kind this build does not include keeps its settings, including values
    /// that are not strings and other keys, and reads as not usable.
    @Test func unknownKindIsKeptAndReportedNotUsable() async throws {
        let config = try decode(
            #"""
            {"llm": {"kind": "future-chat", "settings": {"region": "north", "retries": 3}, "note": {"a": true}},
             "stt": {"kind": "future-speech"}}
            """#)
        #expect(config.llm.kind == "future-chat")
        #expect(config.llm["region"] == "north")
        let encoded = try encode(config)
        let llm = try #require(encoded["llm"] as? [String: Any])
        #expect(llm["note"] as? [String: Bool] == ["a": true])
        #expect((llm["settings"] as? [String: Any])?["retries"] as? Int == 3)
        #expect((llm["settings"] as? [String: Any])?["region"] as? String == "north")

        let root = TempRoot()
        let providers = InferenceProviders(chat: ProviderRegistry(role: .chat, speech.all), speech: speech.registry)
        // Not a validation problem, so the rest of the configuration can still be saved.
        var full = ObserverConfig.defaults(paths: root.paths)
        full.llm = config.llm
        full.stt = config.stt
        #expect(full.validate(paths: root.paths, engines: .fake, providers: providers).isEmpty)
        let check = await providers.chat.check(config.llm, timeout: 1)
        #expect(!check.ok)
        #expect(check.summary.contains("\"future-chat\"") && check.summary.contains("alpha, beta"))
        #expect(check.summary.contains("observer config set llm.provider KIND"))
        var changed = config
        #expect(throws: ObserverError.self) { try changed.set(key: "llm.model", value: "x", providers: providers) }
        #expect(changed == config)
        let transcriber = speech.transcriber(for: config.stt)
        await #expect(throws: ProviderUnavailable.self) { _ = try await transcriber.transcribe(file: root.url, durationSeconds: 1) }
        // Choosing a provider of this build replaces the unknown one.
        try changed.set(key: "llm.provider", value: "alpha", providers: providers)
        #expect(changed.llm == ProviderConnection(kind: "alpha"))
    }

    @Test func theConfiguredProviderIsSelected() async throws {
        let root = TempRoot()
        #expect(speech.all.map(\.kind) == ["alpha", "beta"])  // the duplicate kind is ignored
        #expect(speech.registry.defaultKind == "alpha")
        #expect(speech.registry.name(for: ProviderConnection(kind: "alpha")) == "alpha")
        let beta = speech.transcriber(for: ProviderConnection(kind: "beta", settings: ["token": "/t"]))
        #expect(try await beta.transcribe(file: root.url, durationSeconds: 2).map(\.text) == ["beta"])
        let alpha = speech.transcriber(for: ProviderConnection(kind: "alpha"))
        #expect(try await alpha.transcribe(file: root.url, durationSeconds: 2).map(\.text) == ["alpha"])
        // A provider that refuses its settings: the transcriber throws the provider's error.
        let refused = speech.transcriber(for: ProviderConnection(kind: "beta"))
        await #expect(throws: ObserverError.invalidValue("beta needs a token")) {
            _ = try await refused.transcribe(file: root.url, durationSeconds: 1)
        }
    }

    /// The keys, the checks and the problems come from the providers' descriptions.
    @Test func settingsComeFromTheProviders() throws {
        let registry = speech.registry
        var connection = ProviderConnection(kind: "alpha")
        #expect(registry.settableKeys(for: connection) == ["stt.provider", "stt.url", "stt.model"])
        try registry.set(key: "address", value: " http://alpha.example/ ", on: &connection)
        try registry.set(key: "model", value: "a-2", on: &connection)
        #expect(connection.settings == ["url": "http://alpha.example", "model": "a-2"])
        #expect(registry.modelName(for: connection) == "a-2")
        #expect(throws: ObserverError.invalidValue("stt.url: bad url http://bad")) {
            try registry.set(key: "url", value: "http://bad", on: &connection)
        }
        #expect(throws: ObserverError.self) { try registry.set(key: "token", value: "/t", on: &connection) }
        #expect(throws: ObserverError.self) { try registry.set(key: "provider", value: "gamma", on: &connection) }
        // Another provider starts with no settings; its required one is reported until it is set.
        try registry.set(key: "provider", value: "beta", on: &connection)
        #expect(connection == ProviderConnection(kind: "beta"))
        #expect(registry.settableKeys(for: connection) == ["stt.provider", "stt.url", "stt.model", "stt.token"])
        #expect(registry.issues(connection) == ["stt.token is not set (the token file of beta)"])
        try registry.set(key: "token", value: "/keys/beta", on: &connection)
        #expect(registry.issues(connection).isEmpty)
        try registry.set(key: "model", value: "", on: &connection)
        #expect(connection["model"] == nil)

        let providers = InferenceProviders(chat: ProviderRegistry(role: .chat, speech.all), speech: registry)
        var config = ObserverConfig.defaults(paths: TempRoot().paths)
        config.llm = ProviderConnection(kind: "alpha")
        config.stt = connection
        #expect(
            config.settableKeys(providers: providers).prefix(7)
                == ["llm.provider", "llm.url", "llm.model", "stt.provider", "stt.url", "stt.model", "stt.token"])
    }
}

import Foundation
import ObserverTestSupport
import Synchronization
import Testing

@testable import ObserverCore

@Suite struct BrainEnginesTests {
    /// A config.json from before profiles named their engine.
    @Test func oldFormatProfileDecodesAsAGbrainProfile() throws {
        let json = #"""
            {"profiles":[
              {"id":"work","name":"Työ","gbrainURL":"http://127.0.0.1:7433","gbrainCredentialsFile":"~/.config/observer/work.json"},
              {"id":"home","name":"Koti"}
            ]}
            """#
        let config = try JSONDecoder().decode(ObserverConfig.self, from: Data(json.utf8))
        #expect(config.profiles[0].brain == BrainConnection(
            kind: "gbrain", settings: ["url": "http://127.0.0.1:7433", "credentialsFile": "~/.config/observer/work.json"]))
        #expect(config.profiles[1].brain == BrainConnection(kind: "gbrain"))
        // Saving writes the new shape only.
        let encoded = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        #expect(!encoded.contains("gbrainURL") && !encoded.contains("gbrainCredentialsFile"))
        #expect(try JSONDecoder().decode(ObserverConfig.self, from: Data(encoded.utf8)) == config)
    }

    /// `brain` wins over the old keys when a file has both.
    @Test func newShapeRoundTripsAndWinsOverOldKeys() throws {
        let root = TempRoot()
        let store = ConfigStore(paths: root.paths)
        var config = ObserverConfig.defaults(paths: root.paths)
        config.profiles[0].brain = BrainConnection(kind: "fake", settings: ["url": "http://a", "token": "/t", "blank": "  "])
        #expect(config.profiles[0].brain.settings == ["url": "http://a", "token": "/t"])
        try store.save(config)
        let text = try String(contentsOf: root.paths.configFile, encoding: .utf8)
        #expect(text.contains(#""brain" : {"#) && text.contains(#""kind" : "fake""#))
        #expect(try store.load() == config)

        let json = #"{"profiles":[{"id":"a","gbrainURL":"http://old","brain":{"kind":"fake","settings":{"url":"http://new"}}}]}"#
        let decoded = try JSONDecoder().decode(ObserverConfig.self, from: Data(json.utf8))
        #expect(decoded.profiles[0].brain == BrainConnection(kind: "fake", settings: ["url": "http://new"]))
    }

    /// Settings that are not strings, and other keys under `brain`, survive a
    /// load and a save that changes something else, without being read.
    @Test func nonStringSettingsAndOtherKeysAreKeptOnSave() throws {
        let root = TempRoot()
        let store = ConfigStore(paths: root.paths)
        let json = #"""
            {"profiles":[{"id":"a","name":"A","brain":{"kind":"future","version":2,
              "settings":{"path":"/x","depth":3,"ratio":0.5,"deep":true,"tags":["a",1],"nested":{"k":"v"},"gone":null}}}]}
            """#
        try Data(json.utf8).write(to: root.paths.configFile)
        var config = try store.load()
        #expect(config.profiles[0].brain.settings == ["path": "/x"])

        let engines = BrainEngines([FakeBrainEngine()])
        try config.profiles[0].set(key: "name", value: "Renamed", engines: engines)
        try store.save(config)
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: root.paths.configFile)) as? [String: Any]
        let brain = ((saved?["profiles"] as? [[String: Any]])?.first?["brain"]) as? [String: Any]
        #expect(brain?["kind"] as? String == "future")
        #expect(brain?["version"] as? Int == 2)
        let settings = brain?["settings"] as? [String: Any]
        #expect(settings?["path"] as? String == "/x")
        #expect(settings?["depth"] as? Int == 3)
        #expect(settings?["ratio"] as? Double == 0.5)
        #expect(settings?["deep"] as? Bool == true)
        #expect((settings?["tags"] as? [Any])?.count == 2)
        #expect((settings?["nested"] as? [String: String]) == ["k": "v"])
        #expect(settings?.keys.contains("gone") == false)
        let reloaded = try store.load()
        #expect(reloaded.profiles[0].brain == config.profiles[0].brain)

        // Setting a key as a string replaces the value that was not one.
        var connection = reloaded.profiles[0].brain
        connection["depth"] = "4"
        let encoded = try JSONDecoder().decode(BrainConnection.self, from: JSONEncoder().encode(connection))
        #expect(encoded.settings == ["path": "/x", "depth": "4"])
        #expect(encoded == connection)
    }

    /// A first-run profile is on the engine the caller names (the build's default), not gbrain.
    @Test func defaultProfileUsesTheGivenEngine() throws {
        let root = TempRoot()
        let store = ConfigStore(paths: root.paths, brainKind: "fake")
        #expect(try store.load().profiles.map(\.brain) == [BrainConnection(kind: "fake")])
        try Data(#"{"profiles":[]}"#.utf8).write(to: root.paths.configFile)
        #expect(try store.load().profiles.map(\.brain) == [BrainConnection(kind: "fake")])
    }

    /// A kind this build does not include: kept on save, never usable, never a crash.
    @Test func unknownKindIsKeptAndReadsAsNotUsable() async throws {
        let root = TempRoot()
        let store = ConfigStore(paths: root.paths)
        let json = #"{"profiles":[{"id":"a","name":"A","brain":{"kind":"future","settings":{"path":"/x","depth":"3"}}}]}"#
        try Data(json.utf8).write(to: root.paths.configFile)
        var config = try store.load()
        let engines = BrainEngines([FakeBrainEngine()])
        let profile = config.profiles[0]
        #expect(!engines.isConnected(profile))
        #expect(engines.name(for: profile) == "future")
        #expect(engines.validate(config, root).isEmpty)

        let message = engines.unknownEngineMessage(profile)
        #expect(message.contains("\"future\"") && message.contains("does not include") && message.contains("fake"))
        #expect(throws: BrainNotConnected(profile: profile.id, message: message)) { try engines.ingestor(for: profile) }
        #expect(throws: BrainNotConnected.self) { try engines.searcher(for: profile) }
        let check = await engines.check(profile, timeout: 1)
        #expect(check.outcome == .failed(message) && check.summary == message)
        #expect(throws: ObserverError.self) { try config.profiles[0].set(key: "path", value: "/y", engines: engines) }

        // Another change to the file keeps the unknown engine's settings.
        try config.profiles[0].set(key: "name", value: "Renamed", engines: engines)
        try store.save(config)
        #expect(try store.load().profiles[0].brain == BrainConnection(kind: "future", settings: ["path": "/x", "depth": "3"]))
        // Switching it to a registered engine starts that engine's settings afresh.
        try config.profiles[0].set(key: "engine", value: "fake", engines: engines)
        #expect(config.profiles[0].brain == BrainConnection(kind: "fake"))
        #expect(throws: ObserverError.self) { try config.profiles[0].set(key: "engine", value: "nope", engines: engines) }
    }

    @Test func routesEachProfileToItsEngine() async throws {
        let calls = Calls()
        func backend(_ tag: String) -> FakeBrainBackend {
            var backend = FakeBrainBackend()
            backend.runCheck = { profile, _ in
                calls.list.withLock { $0.append("\(tag) \(profile.id)") }
                return BrainConnectionCheck(profile: profile.id, server: tag, outcome: .connected, summary: tag)
            }
            backend.makeSearcher = { profile in
                calls.list.withLock { $0.append("\(tag) search \(profile.id)") }
                throw BrainNotConnected(profile: profile.id, message: tag)
            }
            return backend
        }
        let engines = BrainEngines([
            FakeBrainEngine(kind: "one", name: "One", backend: backend("one")),
            FakeBrainEngine(kind: "two", name: "Two", backend: backend("two")),
            FakeBrainEngine(kind: "one", name: "Duplicate", backend: backend("duplicate")),
        ])
        #expect(engines.all.map(\.name) == ["One", "Two"])
        #expect(engines.defaultKind == "one")
        let a = Profile(id: try ProfileID("a"), name: "A", brain: BrainConnection(kind: "two"))
        let b = Profile(id: try ProfileID("b"), name: "B", brain: BrainConnection(kind: "one"))
        #expect(await engines.check(a, timeout: 1).server == "two")
        #expect(await engines.check(b, timeout: 1).server == "one")
        #expect(throws: BrainNotConnected(profile: a.id, message: "two")) { try engines.searcher(for: a) }
        #expect(engines.name(for: a) == "Two" && engines.name(for: b) == "One")
        #expect(calls.list.withLock { $0 } == ["two a", "one b", "two search a"])
        #expect(engines.engine(for: b)?.kind == "one")
    }

    /// Settings are set, normalised and checked through the engine's description.
    @Test func settingsComeFromTheEngine() throws {
        let engines = BrainEngines([FakeBrainEngine()])
        var profile = Profile(id: try ProfileID("a"), name: "A", brain: BrainConnection(kind: "fake"))
        #expect(engines.settableKeys(for: profile) == ["name", "engine", "url", "token", "note"])
        try profile.set(key: "address", value: " http://x/ ", engines: engines)  // an alias, normalised
        #expect(profile.brain.settings == ["url": "http://x"])
        #expect(!engines.isConnected(profile))
        #expect(engines.issues([profile]) == ["profile a: set both the server and the token file, or neither"])
        try profile.set(key: "token", value: "/t", engines: engines)
        #expect(engines.isConnected(profile) && engines.issues([profile]).isEmpty)
        try profile.set(key: "note", value: "optional", engines: engines)
        try profile.set(key: "note", value: "", engines: engines)
        #expect(profile.brain["note"] == nil && engines.isConnected(profile))
        #expect(throws: ObserverError.self) { try profile.set(key: "url", value: "http://bad", engines: engines) }
        #expect(throws: ObserverError.self) { try profile.set(key: "nope", value: "1", engines: engines) }
        // The engine's own issues cover every profile on it.
        var other = profile
        other.id = try ProfileID("b")
        #expect(engines.issues([profile, other]) == ["profiles a and b share http://x"])
        // A profile with no settings at all is simply not connected.
        #expect(engines.issues([Profile(id: try ProfileID("c"), name: "C", brain: BrainConnection(kind: "fake"))]).isEmpty)
        #expect(ConnectionSetting(key: "k", label: "Credentials file").labelInSentence == "credentials file")
        #expect(ConnectionSetting(key: "k", label: "URL").labelInSentence == "URL")
    }

    /// ingest.json files written before engines had names still decode.
    @Test func oldIngestReportDecodes() throws {
        let json = #"""
            {"slug":"meetings/x","profileID":"work","server":"http://127.0.0.1:7433","status":"created_or_updated",
             "noop":false,"revision":"r1","requestID":"q1","embeddingState":"queued","factsBackstop":"queued","wallSeconds":1.5}
            """#
        let report = try JSONDecoder().decode(IngestReport.self, from: Data(json.utf8))
        #expect(report.destination == "http://127.0.0.1:7433" && report.engine == nil)
        #expect(report.details == ["requestID": "q1", "embeddingState": "queued", "factsBackstop": "queued"])
        #expect(report.revision == "r1" && !report.noop && report.wallSeconds == 1.5)
        let again = try JSONDecoder().decode(IngestReport.self, from: JSONEncoder().encode(report))
        #expect(again == report)
    }
}

/// The backend calls a test saw, in order.
private final class Calls: Sendable {
    let list = Mutex<[String]>([])
}

extension BrainEngines {
    /// The configuration's issues with these engines.
    fileprivate func validate(_ config: ObserverConfig, _ root: TempRoot) -> [String] {
        config.validate(paths: root.paths, engines: self, providers: .fake)
    }
}

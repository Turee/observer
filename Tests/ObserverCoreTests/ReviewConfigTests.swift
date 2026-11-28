import Foundation
import ObserverTestSupport
import Testing

@testable import ObserverCore

@Suite struct ReviewConfigTests {
    @Test func defaultsAndTolerantDecoding() throws {
        #expect(ReviewConfig() == ReviewConfig(enabled: true, autoIngestHours: 8, maxQuestions: 5))
        let old = try JSONDecoder().decode(ObserverConfig.self, from: Data(#"{"profiles":[{"id":"default"}]}"#.utf8))
        #expect(old.review == ReviewConfig())
        let odd = try JSONDecoder().decode(
            ObserverConfig.self,
            from: Data(#"{"profiles":[{"id":"default"}],"review":{"enabled":"x","autoIngestHours":-3,"maxQuestions":2}}"#.utf8))
        #expect(odd.review == ReviewConfig(enabled: true, autoIngestHours: 8, maxQuestions: 2))
        #expect(ReviewConfig(autoIngestHours: 0).waitSeconds == nil)
        #expect(ReviewConfig(autoIngestHours: 1.5).waitSeconds == 5400)
    }

    @Test func setsKeysAndRoundTrips() throws {
        let root = TempRoot()
        var config = ObserverConfig.defaults(paths: root.paths)
        try config.set(key: "review.enabled", value: "false")
        try config.set(key: "review.autoIngestHours", value: "0")
        try config.set(key: "review.maxQuestions", value: "3")
        #expect(config.review == ReviewConfig(enabled: false, autoIngestHours: 0, maxQuestions: 3))
        for (key, value) in [("review.enabled", "maybe"), ("review.autoIngestHours", "-1"), ("review.maxQuestions", "50"), ("review.x", "1")] {
            #expect(throws: ObserverError.self, "\(key)") { try config.set(key: key, value: value) }
        }
        #expect(ObserverConfig.settableKeys.contains("review.autoIngestHours"))
        let store = ConfigStore(paths: root.paths)
        try store.save(config)
        #expect(try store.load() == config)
        #expect(config.validate(paths: root.paths, engines: .fake, providers: .fake).isEmpty)
    }
}

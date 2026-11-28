import Foundation
import FoundationModels
import ObserverCore
import ObserverOpenAI
import ObserverOpenAITestSupport
import ObserverTestSupport
import Testing

@testable import ObserverAgent

/// A chat that only says which provider made it.
private struct NamedChat: ChatCompleting, ImageReading {
    let modelName: String
    func complete(_ request: ChatRequest) async throws -> ChatResponse { ChatResponse(content: modelName, finishReason: "stop") }
    func read(_ request: ImageReadingRequest) async throws -> ImageRecord { ImageRecord(text: modelName, model: modelName) }
}

/// A chat provider whose products are named after its kind; its language
/// model is a ``GatewayLanguageModel`` whose model is the kind, on a scripted
/// transport. Settings and checks are a ``FakeInferenceProvider``'s.
private struct FakeChatProvider: ChatProvider {
    let base: FakeInferenceProvider

    init(kind: String) { base = FakeInferenceProvider(kind: kind) }

    var kind: String { base.kind }
    var name: String { base.name }
    var settings: [ConnectionSetting] { base.settings }
    func modelName(_ connection: ProviderConnection) -> String { "\(kind)/\(base.modelName(connection))" }
    func check(_ connection: ProviderConnection, timeout: TimeInterval) async -> ProviderCheck {
        await base.check(connection, timeout: timeout)
    }

    func chat(_ connection: ProviderConnection) throws -> any ChatCompleting { NamedChat(modelName: kind) }
    func imageReader(_ connection: ProviderConnection) throws -> any ImageReading { NamedChat(modelName: kind) }
    func languageModel(_ connection: ProviderConnection) throws -> any LanguageModel {
        GatewayLanguageModel(config: ChatEndpoint(model: kind), transport: ScriptedTransport([]))
    }
}

@Suite struct ChatProvidersTests {
    let providers = ChatProviders([FakeChatProvider(kind: "alpha"), FakeChatProvider(kind: "beta")])
    let beta = ProviderConnection(kind: "beta", settings: ["model": "b-1"])

    @Test func theConfiguredProviderMakesEverything() async throws {
        let root = TempRoot()
        #expect(providers.registry.defaultKind == "alpha")
        #expect(providers.registry.role == .chat)
        let request = ChatRequest(messages: [], schema: Data("{}".utf8))
        #expect(try await providers.chat(for: beta).complete(request).content == "beta")
        #expect(providers.chat(for: ProviderConnection(kind: "alpha")).modelName == "alpha")
        #expect(providers.imageReader(for: beta).modelName == "beta")

        let reviewer = providers.reviewer(for: beta)
        #expect(reviewer.modelName == "beta/b-1")
        #expect((reviewer as? TranscriptReviewer<GatewayLanguageModel>)?.model.config.model == "beta")

        var config = ObserverConfig.defaults(paths: root.paths)
        config.llm = beta
        let chat = providers.reviewChat(paths: root.paths, config: config, brain: BrainEngines.fake)
        #expect(await (chat as? ReviewChat<GatewayLanguageModel>)?.model.config.model == "beta")
    }

    /// A kind this build does not include: everything it would make throws the reason where it is used.
    @Test func anUnknownProviderFailsWhereItIsUsed() async throws {
        let root = TempRoot()
        let unknown = ProviderConnection(kind: "future-chat", settings: ["model": "f-1"])
        let message = providers.registry.unknownMessage(unknown)
        #expect(message.contains("\"future-chat\"") && message.contains("alpha, beta"))
        await #expect(throws: ProviderUnavailable(message: message)) {
            _ = try await providers.chat(for: unknown).complete(ChatRequest(messages: [], schema: Data("{}".utf8)))
        }
        let reviewer = providers.reviewer(for: unknown)
        #expect(reviewer.modelName == "future-chat")
        var config = ObserverConfig.defaults(paths: root.paths)
        config.llm = unknown
        let chat = providers.reviewChat(paths: root.paths, config: config, brain: BrainEngines.fake)
        await #expect(throws: ProviderUnavailable(message: message)) {
            _ = try await chat.thread(profile: config.activeProfileID, session: try SessionID("20261120-101500-meeting-abcdef"))
        }
        await #expect(throws: ProviderUnavailable.self) {
            for try await _ in chat.send("Hei", profile: config.activeProfileID, session: try SessionID("20261120-101500-meeting-abcdef")) {}
        }
    }
}

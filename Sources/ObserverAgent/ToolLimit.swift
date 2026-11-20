import Foundation
import FoundationModels
import Synchronization

/// A hard stop for one model turn.
///
/// `LanguageModelSession` runs the tool loop itself and has no limit of its
/// own: a model that keeps calling tools (seen on a real meeting, where the
/// settling session called `find_in_transcript` for more than eight minutes)
/// never returns. Tools wrapped with ``bound(_:)`` throw ``Exceeded`` once the
/// turn has made `maxCalls` tool calls or has run for `seconds`, which ends the
/// session's `respond` with an error. The caller checks ``exceeded`` to tell
/// this stop from a real failure and keeps what the tools recorded so far.
///
/// Each model request between tool calls is bounded separately, by
/// `maximumResponseTokens` and the transport's idle timeout.
final class ToolLimit: Sendable {
    struct Exceeded: Error, CustomStringConvertible, LocalizedError {
        var description: String
        var errorDescription: String? { description }
    }

    let maxCalls: Int
    let seconds: TimeInterval
    private let started: Date
    private let now: @Sendable () -> Date
    private let state = Mutex((calls: 0, exceeded: false))

    init(maxCalls: Int, seconds: TimeInterval, now: @escaping @Sendable () -> Date = { Date() }) {
        self.maxCalls = maxCalls
        self.seconds = seconds
        self.now = now
        started = now()
    }

    /// Whether a tool call was refused because the turn ran out of calls or time.
    var exceeded: Bool { state.withLock { $0.exceeded } }

    /// Counts one tool call; throws when the turn has used up its calls or its time.
    func spend() throws {
        let elapsed = now().timeIntervalSince(started)
        try state.withLock { state in
            if state.calls >= maxCalls {
                state.exceeded = true
                throw Exceeded(description: "the model made more than \(maxCalls) tool calls in one turn")
            }
            if elapsed > seconds {
                state.exceeded = true
                throw Exceeded(description: "the model's turn took longer than \(Int(seconds)) s")
            }
            state.calls += 1
        }
    }

    /// `tools`, each counting its calls against this limit.
    func bound(_ tools: [any Tool]) -> [any Tool] {
        tools.map { wrap($0) }
    }

    private func wrap(_ tool: some Tool) -> any Tool {
        BoundedTool(base: tool, limit: self)
    }
}

/// A tool that spends from a ``ToolLimit`` before it runs.
struct BoundedTool<Base: Tool>: Tool {
    let base: Base
    let limit: ToolLimit

    var name: String { base.name }
    var description: String { base.description }
    var parameters: GenerationSchema { base.parameters }
    var includesSchemaInInstructions: Bool { base.includesSchemaInInstructions }

    func call(arguments: Base.Arguments) async throws -> Base.Output {
        try limit.spend()
        return try await base.call(arguments: arguments)
    }
}

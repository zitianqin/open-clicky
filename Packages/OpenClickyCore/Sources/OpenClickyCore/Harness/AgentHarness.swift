import Foundation

// A model an agent offers, as its CLI lists it, in the same shape for every agent.
public struct AgentModelOption: Sendable, Equatable, Hashable, Identifiable {
    // What the agent is started with, for example "sonnet" (Claude Code's `--model`)
    // or "gpt-6-luna" (Codex's `thread/start` model).
    public let value: String
    public let displayName: String
    // Older, pinned or hidden models, which the agent's own picker tucks away and
    // OpenClicky lists under "More models".
    public let isOverflow: Bool
    // The model the agent runs when none is chosen, so choosing it is the same as
    // choosing nothing. Set only once the agent has said which model that really is
    // (a guess could run a different model than the one picked), so possibly on no
    // option; never on more than one.
    public let isDefault: Bool

    public var id: String { value }
}

// What the panel needs to show about a harness.
public struct AgentHarnessStatus: Sendable, Equatable {
    public let state: AgentHarnessState
    // The models the installed CLI offers. Empty until the first launch lists them;
    // kept while a replacement process starts.
    public let availableModels: [AgentModelOption]
}

// One long-running agent CLI session that answers voice turns. `ClaudeCodeHarness`
// and `CodexHarness` implement it; the app only talks to this.
//
// - `start()` launches the agent ahead of the first turn, and retries after a failed
//   launch.
// - `respond` runs one turn and returns the full answer, streaming text through
//   `onTextDelta`. It throws `AgentTurnError`, or `CancellationError` when the calling
//   task is cancelled (the agent is then interrupted, not killed). A newer turn
//   replaces one that is still waiting to start.
// - `changeModel(to:)` takes a `value` from `availableModels`, or nil for the agent's
//   own default. The session is replaced when idle, or after the running turn; the
//   conversation carries over.
// - `startNewConversation()` forgets the conversation (New chat). The session is
//   replaced the same way as for a model change, and the new one is told no earlier
//   exchanges; a turn still running finishes in the old session and isn't remembered.
// - `shutDown()` fails every turn and waits for the agent process to exit.
// - `statusUpdates` delivers the latest status to a single consumer.
public protocol AgentHarness: Actor {
    nonisolated var statusUpdates: AsyncStream<AgentHarnessStatus> { get }

    func start()

    func respond(
        to turnInput: AgentTurnInput,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String

    func changeModel(to modelValue: String?)

    func startNewConversation()

    func shutDown() async
}

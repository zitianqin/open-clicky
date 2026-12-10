import Foundation

// One screenshot attached to a turn. `label` tells the model which screen it is
// (for example "Screen 1 of 2, where the cursor is"), which `[POINT:…:screenN]` relies on.
public struct AgentTurnImage: Sendable, Equatable {
    public let label: String
    public let base64EncodedJPEG: String

    public init(label: String, base64EncodedJPEG: String) {
        self.label = label
        self.base64EncodedJPEG = base64EncodedJPEG
    }
}

// What the user said, plus the screenshots taken when they said it, plus any context
// OpenClicky adds for this turn only.
public struct AgentTurnInput: Sendable, Equatable {
    public let userText: String
    public let images: [AgentTurnImage]
    // Sent with this turn, before the user's words, and never remembered: a replacement
    // session is told only `userText` (see `AgentConversationMemory`). For the fenced
    // "your jobs" block (`JobRecallBlock.promptText`), which is current only for the
    // turn it was made for; a stale copy in a later session's history would list jobs
    // as they no longer are. Nil or empty sends nothing.
    public let turnContext: String?

    public init(userText: String, images: [AgentTurnImage], turnContext: String? = nil) {
        self.userText = userText
        self.images = images
        self.turnContext = turnContext
    }

    // The context block to send, if there is one worth sending.
    var nonEmptyTurnContext: String? {
        guard let turnContext, !turnContext.isEmpty else { return nil }
        return turnContext
    }
}

// The limits every harness runs its agent session under.
enum AgentHarnessLimits {
    // Every turn's screenshots stay in the session's context, so cost and latency grow
    // with each turn. Ten turns keeps a typical back-and-forth in one session while
    // bounding that growth.
    static let maximumTurnsPerSession = 10
    // How many recent exchanges a replacement session is told about.
    static let maximumRememberedExchanges = 10
    // Measured first-token latency is under 3s for Claude Code and about 5s for Codex
    // (0.167.0) on a cold turn with a screenshot, and both emit events throughout a
    // turn. 45s of silence means the request is stuck, not slow.
    static let turnInactivityStallTimeout: Duration = .seconds(45)
    // Measured: an interrupt produces the turn's terminal event within milliseconds
    // for both CLIs. Five seconds without one means the process isn't listening any more.
    static let interruptGracePeriod: Duration = .seconds(5)
}

// A finished question and answer, kept as text so a fresh session can be told what
// was said earlier without resending screenshots.
struct AgentConversationExchange: Sendable, Equatable {
    let userText: String
    let assistantText: String

    init(userText: String, assistantText: String) {
        self.userText = userText
        self.assistantText = assistantText
    }
}

// The last few finished exchanges, oldest first, which a replacement session is told
// about (see `AgentSessionSystemPrompt`). Only answered turns are remembered: a
// cancelled, failed or stopped turn leaves nothing behind. A turn is remembered by its
// `userText` alone, never its `turnContext`.
//
// New chat (`startNewConversation`) forgets everything. A turn belongs to the
// conversation that was current when it was sent to the agent: a harness notes
// `conversationNumber` then and passes it back when the turn finishes, so the answer to
// a turn that was running when the user started a new chat isn't remembered in the new one.
struct AgentConversationMemory: Sendable {
    private(set) var recentExchanges: [AgentConversationExchange] = []
    // Counts new chats; only exchanges from the current one are remembered.
    private(set) var conversationNumber = 0

    mutating func startNewConversation() {
        recentExchanges = []
        conversationNumber += 1
    }

    mutating func rememberExchange(_ exchange: AgentConversationExchange, sentInConversationNumber: Int) {
        guard sentInConversationNumber == conversationNumber else { return }
        recentExchanges.append(exchange)
        let excessExchangeCount = recentExchanges.count - AgentHarnessLimits.maximumRememberedExchanges
        if excessExchangeCount > 0 {
            recentExchanges.removeFirst(excessExchangeCount)
        }
    }
}

// Why a harness can't currently run turns. `description` (summary plus detail) is
// what the user sees in the panel.
public struct AgentHarnessFailure: Error, Sendable, Equatable, CustomStringConvertible {
    // What went wrong, with nothing about the user in it, so it's safe to log publicly.
    let summary: String
    // The specifics: the launch error or the end of the CLI's stderr. Either can hold
    // the user's paths (with their account name) or their own words, so it is only
    // ever logged privately.
    let privateDetail: String

    init(summary: String, privateDetail: String) {
        self.summary = summary
        self.privateDetail = privateDetail
    }

    public var description: String {
        let trimmedPrivateDetail = privateDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedPrivateDetail.isEmpty ? summary : "\(summary): \(trimmedPrivateDetail)"
    }
}

// The lifecycle every harness reports.
// - idle: no agent process (not started yet, or shut down)
// - launching: the process is starting and hasn't answered its handshake yet
// - ready: the process is up and no turn is running
// - busy: a turn is running (including one being interrupted)
// - failed: the process couldn't start, or exited (Codex: or acted) before it was
//   sent a turn; the next turn or `start()` tries again
public enum AgentHarnessState: Sendable, Equatable {
    case idle
    case launching
    case ready
    case busy
    case failed(AgentHarnessFailure)
}

// Why a turn didn't produce an answer. Cancelling the calling task throws
// `CancellationError` instead.
public enum AgentTurnError: Error, Sendable, Equatable, CustomStringConvertible {
    // A newer turn was submitted while this one was still waiting to start.
    case replacedByNewerTurn
    // The agent produced no output for the stall timeout, so the turn was interrupted.
    case stalled
    // The agent ended the turn with an error (for example an unknown model or a usage limit).
    case agentReportedError(message: String)
    // The agent's account ran into its plan's usage or rate limit, so the app can say so
    // instead of showing a generic failure.
    case usageLimitReached(message: String)
    // The agent tried to act on the machine (run a command, call a tool, ask for an
    // approval, start a sub-agent). OpenClicky only allows answers, so the turn was
    // stopped and its session replaced.
    case forbiddenAgentActivity(description: String)
    // The agent process exited (or its stdin broke) while the turn was running.
    case processExited(AgentProcessExitReport)
    // The agent process couldn't be started.
    case harnessUnavailable(AgentHarnessFailure)
    // `shutDown()` was called.
    case harnessShutDown

    public var description: String {
        switch self {
        case .replacedByNewerTurn:
            return "A newer request replaced this one before it started"
        case .stalled:
            return "The agent stopped responding"
        case .agentReportedError(let message):
            return message
        case .usageLimitReached(let message):
            return "Usage limit reached: \(message)"
        case .forbiddenAgentActivity(let description):
            return description
        case .processExited(let exitReport):
            return exitReport.description
        case .harnessUnavailable(let failure):
            return failure.description
        case .harnessShutDown:
            return "The agent was shut down"
        }
    }
}

struct AgentTurnID: Sendable, Hashable, CustomStringConvertible {
    let rawValue: UInt64

    var description: String {
        "turn-\(rawValue)"
    }
}

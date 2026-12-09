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

// What the user said, plus the screenshots taken when they said it.
public struct AgentTurnInput: Sendable, Equatable {
    public let userText: String
    public let images: [AgentTurnImage]

    public init(userText: String, images: [AgentTurnImage]) {
        self.userText = userText
        self.images = images
    }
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

// Why a harness can't currently run turns. `description` (summary plus detail) is
// what the user sees in the panel.
public struct AgentHarnessFailure: Error, Sendable, Equatable, CustomStringConvertible {
    // What kind of failure this is, so the app can tell the user what to do about it.
    public enum Reason: Sendable, Equatable {
        // The agent couldn't be started or didn't finish starting (missing executable,
        // handshake rejected or timed out, unreadable answers). `summary` says which.
        case startupFailed
        // Codex exited during start-up while running with OpenClicky's lockdown flags,
        // which is how it reacts to a config value it no longer accepts. OpenClicky
        // never runs Codex without those flags, so the user has to update Codex.
        case lockdownFlagsRejected
    }

    public let reason: Reason
    // What went wrong, with nothing about the user in it, so it's safe to log publicly.
    let summary: String
    // The specifics: the launch error or the end of the CLI's stderr. Either can hold
    // the user's paths (with their account name) or their own words, so it is only
    // ever logged privately.
    let privateDetail: String

    init(reason: Reason, summary: String, privateDetail: String) {
        self.reason = reason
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
// - failed: the process couldn't start; the next turn or `start()` tries again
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
    // approval). OpenClicky only allows answers, so the turn was stopped.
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

import Foundation

// Where a job is in its life. Pure state: the app feeds `JobLifecycleEvent`s through
// `applying(_:)` and carries out the matching work itself (spawning, answering
// approvals, interrupting).
//
//   queued → starting → running ⇄ needsYou → finished(completed | failed | cancelled | interrupted)
//   starting, running, needsYou → cancelling → finished(cancelled)
//   finished(completed | interrupted) → queued   (a follow-up or Resume: next turn, same session)
//
// Cancelling is user-driven throughout: Cancel interrupts the turn, and while the job
// winds down the card offers Force stop, which ends the process group. No timer moves a
// job between states.
public enum JobLifecycleState: Codable, Hashable, Sendable {
    // Waiting for a free running-job slot.
    case queued
    // The CLI process is being launched (or resumed) and the turn sent.
    case starting
    case running
    // Paused on the user's answer. Parallel tool calls can ask several things at once,
    // so the requests wait in arrival order; never empty.
    case needsYou(pendingApprovalRequests: [JobApprovalRequest])
    // The user cancelled; the turn is being interrupted. `forceStopRequested` is true
    // once the user chose Force stop.
    case cancelling(forceStopRequested: Bool)
    case finished(outcome: JobOutcome)

    // Whether a CLI process may be working on this job right now.
    public var isActive: Bool {
        switch self {
        case .starting, .running, .needsYou, .cancelling:
            return true
        case .queued, .finished:
            return false
        }
    }
}

public enum JobOutcome: Codable, Hashable, Sendable {
    // The turn ended with the agent's final message (stored on the record).
    case completed
    case failed(reason: JobFailureReason)
    case cancelled
    // OpenClicky quit or crashed while the job was working. It can be resumed.
    case interrupted
}

// Why a job failed, in words the card can show.
public enum JobFailureReason: Codable, Hashable, Sendable, CustomStringConvertible {
    // The CLI couldn't be launched or rejected its arguments.
    case couldNotStart(detail: String)
    // The CLI ended the turn with an error (an unknown model, a usage limit…).
    case agentReportedError(message: String)
    // The CLI process exited while the turn was still running.
    case processExitedUnexpectedly(detail: String)
    // The job's record couldn't be written, so its state on disk can't be trusted.
    case recordSaveFailed(detail: String)
    // The job folder was moved or deleted, so the session can't carry on there.
    case workspaceFolderMissing(path: String)

    public var description: String {
        switch self {
        case .couldNotStart(let detail):
            return "The agent couldn't start: \(detail)"
        case .agentReportedError(let message):
            return message
        case .processExitedUnexpectedly(let detail):
            return "The agent stopped unexpectedly: \(detail)"
        case .recordSaveFailed(let detail):
            return "OpenClicky couldn't save this job: \(detail)"
        case .workspaceFolderMissing(let path):
            return "The job folder is no longer at \(path)"
        }
    }
}

// Everything that can move a job between states.
public enum JobLifecycleEvent: Hashable, Sendable {
    // A running-job slot is free for a queued job.
    case slotGranted
    // The CLI accepted the turn: the job is working.
    case sessionStarted
    case approvalRequested(JobApprovalRequest)
    case approvalAnswered(requestID: String)
    // The turn's terminal event, or the process ending without one.
    case turnFinished(JobOutcome)
    case cancelRequested
    case forceStopRequested
    // A follow-up from the user, or Resume on an interrupted job.
    case resumeRequested
}

public enum JobLifecycleTransitionError: Error, Hashable, Sendable, CustomStringConvertible {
    case illegalTransition(from: JobLifecycleState, event: JobLifecycleEvent)
    // An answer for a request this job isn't waiting on (already answered, or never asked).
    case unknownApprovalRequest(requestID: String)

    public var description: String {
        switch self {
        case .illegalTransition(let fromState, let event):
            return "A job in state \(fromState) can't handle \(event)"
        case .unknownApprovalRequest(let requestID):
            return "The job isn't waiting on approval request \(requestID)"
        }
    }
}

extension JobLifecycleState {
    // The state after `event`, or a typed error if the event makes no sense now. An
    // approval request that arrives while cancelling is also rejected: the caller
    // denies anything it can't route, which is what a job being cancelled needs.
    public func applying(_ event: JobLifecycleEvent) throws(JobLifecycleTransitionError) -> JobLifecycleState {
        switch (self, event) {
        case (.queued, .slotGranted):
            return .starting
        case (.starting, .sessionStarted):
            return .running

        case (.running, .approvalRequested(let approvalRequest)):
            return .needsYou(pendingApprovalRequests: [approvalRequest])
        case (.needsYou(let pendingApprovalRequests), .approvalRequested(let approvalRequest)):
            return .needsYou(pendingApprovalRequests: pendingApprovalRequests + [approvalRequest])
        case (.needsYou(let pendingApprovalRequests), .approvalAnswered(let answeredRequestID)):
            guard pendingApprovalRequests.contains(where: { $0.requestID == answeredRequestID }) else {
                throw .unknownApprovalRequest(requestID: answeredRequestID)
            }
            let stillPendingApprovalRequests = pendingApprovalRequests.filter { $0.requestID != answeredRequestID }
            return stillPendingApprovalRequests.isEmpty ? .running : .needsYou(pendingApprovalRequests: stillPendingApprovalRequests)

        // A turn can only complete once it has started; starting can still fail.
        case (.starting, .turnFinished(.failed(let failureReason))):
            return .finished(outcome: .failed(reason: failureReason))
        case (.running, .turnFinished(let outcome)), (.needsYou, .turnFinished(let outcome)):
            return .finished(outcome: outcome)
        // Whatever ended the turn (the interrupt, a late completion, the process
        // exiting), the user asked for it to stop, so it reads as cancelled.
        case (.cancelling, .turnFinished):
            return .finished(outcome: .cancelled)

        // Nothing is running yet, so there is nothing to interrupt.
        case (.queued, .cancelRequested):
            return .finished(outcome: .cancelled)
        case (.starting, .cancelRequested), (.running, .cancelRequested), (.needsYou, .cancelRequested):
            return .cancelling(forceStopRequested: false)
        case (.cancelling(forceStopRequested: false), .forceStopRequested):
            return .cancelling(forceStopRequested: true)

        case (.finished(.completed), .resumeRequested), (.finished(.interrupted), .resumeRequested):
            return .queued

        default:
            throw .illegalTransition(from: self, event: event)
        }
    }

    // The state to show after OpenClicky launches: no session object survives a quit,
    // so a job that was working can't still be. A job being cancelled counts as
    // cancelled (that is what the user asked for); any other working job becomes
    // interrupted and can be resumed. Queued and finished jobs are unchanged.
    public var recoveredAfterAppLaunch: JobLifecycleState {
        switch self {
        case .cancelling:
            return .finished(outcome: .cancelled)
        case .starting, .running, .needsYou:
            return .finished(outcome: .interrupted)
        case .queued, .finished:
            return self
        }
    }
}

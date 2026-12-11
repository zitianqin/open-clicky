import Foundation

// Where a job is in its life. Pure state: the app feeds `JobLifecycleEvent`s through
// `applying(_:)` and carries out the matching work itself (spawning, answering
// approvals, interrupting).
//
//   queued → starting → running ⇄ awaitingApproval → finished(completed | failed | cancelled | interrupted)
//   starting, running, awaitingApproval → cancelling → finished(cancelled | non-resumable failure)
//   finished(completed | cancelled | interrupted | most failures) → queued
//       (a follow-up or Resume: next turn, same session; see `JobOutcome.isResumable`)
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
    case awaitingApproval(pendingApprovalRequests: [JobApprovalRequest])
    // The user cancelled; the turn is being interrupted. `pendingApprovalRequestIDs` are
    // the requests that were still waiting when Cancel was pressed: the runner denies
    // each one before interrupting, since an unanswered request leaves the CLI waiting.
    // `forceStopRequested` is true once the user chose Force stop.
    case cancelling(pendingApprovalRequestIDs: [String], forceStopRequested: Bool)
    case finished(outcome: JobOutcome)
}

public enum JobOutcome: Codable, Hashable, Sendable {
    // The turn ended with the agent's final message (stored on the record).
    case completed
    case failed(reason: JobFailureReason)
    case cancelled
    // OpenClicky quit or crashed while the job was working.
    case interrupted(reason: JobInterruptionReason)

    // Whether a follow-up or Resume may start another turn in the same session. A
    // usage-limit failure or a cancel can be continued; a job whose folder is gone or
    // whose record couldn't be saved can't.
    public var isResumable: Bool {
        switch self {
        case .completed, .cancelled, .interrupted:
            return true
        case .failed(let failureReason):
            return failureReason.allowsResume
        }
    }
}

// Why a job was interrupted, which decides how carefully it can be resumed.
public enum JobInterruptionReason: Codable, Hashable, Sendable {
    // The agent's process was recorded, so launch recovery ended any leftover and
    // resuming can't put a second process on the session.
    case appStoppedWhileAgentWasWorking
    // OpenClicky stopped after deciding to start the agent but before recording its
    // process, so an agent nobody tracks may still be working on the session. Resume
    // only after the user confirms (two processes on one session lose turns).
    case appStoppedWhileStartingAgent

    public var requiresUserConfirmationBeforeResume: Bool {
        switch self {
        case .appStoppedWhileAgentWasWorking:
            return false
        case .appStoppedWhileStartingAgent:
            return true
        }
    }
}

// Why a job failed, in words the card can show.
public enum JobFailureReason: Codable, Hashable, Sendable, CustomStringConvertible {
    // The CLI couldn't be launched or rejected its arguments.
    case couldNotStart(detail: String)
    // The CLI ended the turn with an error (an unknown model, a usage limit…).
    case agentReportedError(message: String)
    // The CLI process exited while the turn was still running.
    case processExitedUnexpectedly(detail: String)
    // The agent no longer has the job's conversation (Claude Code removes old sessions).
    // The runner forgets it, so a follow-up starts a new conversation from the brief.
    case agentConversationNotFound
    // The turn reached its routine run's per-turn spend limit (`JobSpendLimit`) and Claude
    // Code stopped it. Resumable from the card: each Resume is a new process with a fresh
    // limit (FINDINGS §29), so it spends up to the limit again. Chat follow-ups are
    // refused (`JobDirectiveRouting`): only the user, from the card, may spend more.
    // Counts toward a routine's failure streak like any failure, so a routine whose
    // limit is too low for its work pauses instead of failing every run.
    case reachedSpendLimit
    // The agent did something its job's lockdown doesn't allow (a Codex job started a
    // sub-agent, an MCP server or a tool it doesn't have, or its sandbox settings
    // changed), so the turn was stopped and its thread thrown away. Resumable: the next
    // turn starts a new thread from the record (`CodexJobLaunch.turnText`).
    case forbiddenAgentActivity(description: String)
    // The job's record couldn't be written, so its state on disk can't be trusted.
    case recordSaveFailed(detail: String)
    // The job folder was moved or deleted, so the session can't carry on there.
    case workspaceFolderMissing(path: String)

    // A missing folder can't host the session, and a record that couldn't be saved
    // can't be trusted to hold the session's real state.
    var allowsResume: Bool {
        switch self {
        case .couldNotStart, .agentReportedError, .processExitedUnexpectedly, .agentConversationNotFound, .reachedSpendLimit, .forbiddenAgentActivity:
            return true
        case .recordSaveFailed, .workspaceFolderMissing:
            return false
        }
    }

    public var description: String {
        switch self {
        case .couldNotStart(let detail):
            return "The agent couldn't start: \(detail)"
        case .agentReportedError(let message):
            return message
        case .processExitedUnexpectedly(let detail):
            return "The agent stopped unexpectedly: \(detail)"
        case .agentConversationNotFound:
            return "The agent no longer has this job's conversation. A follow-up starts a new one from the brief."
        case .reachedSpendLimit:
            // Claude Code checks the limit after each request (FINDINGS §29).
            return "It reached its spending limit for one turn. The limit is checked after each request, so it can go slightly over. Each Resume gets a fresh limit."
        case .forbiddenAgentActivity(let description):
            return description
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
    // A follow-up from the user, or Resume on a finished job.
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
    // Decodes a record's state, also accepting the legacy key for `awaitingApproval`.
    // Encoding is synthesized, so a record is always written with the current name.
    static func decodeAcceptingLegacyKey<RecordKey: CodingKey>(from container: KeyedDecodingContainer<RecordKey>, forKey key: RecordKey) throws -> JobLifecycleState {
        let stateContainer = try container.nestedContainer(keyedBy: LegacyStateKey.self, forKey: key)
        guard stateContainer.contains(.legacyAwaitingApproval) else {
            return try container.decode(JobLifecycleState.self, forKey: key)
        }
        let payloadContainer = try stateContainer.nestedContainer(keyedBy: AwaitingApprovalPayloadKey.self, forKey: .legacyAwaitingApproval)
        return .awaitingApproval(pendingApprovalRequests: try payloadContainer.decode([JobApprovalRequest].self, forKey: .pendingApprovalRequests))
    }

    private enum LegacyStateKey: String, CodingKey {
        // Reads records written by v0.5.0 and earlier, which named `awaitingApproval` this.
        case legacyAwaitingApproval = "needsYou"
    }

    private enum AwaitingApprovalPayloadKey: String, CodingKey {
        case pendingApprovalRequests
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
            return .awaitingApproval(pendingApprovalRequests: [approvalRequest])
        case (.awaitingApproval(let pendingApprovalRequests), .approvalRequested(let approvalRequest)):
            return .awaitingApproval(pendingApprovalRequests: pendingApprovalRequests + [approvalRequest])
        case (.awaitingApproval(let pendingApprovalRequests), .approvalAnswered(let answeredRequestID)):
            guard pendingApprovalRequests.contains(where: { $0.requestID == answeredRequestID }) else {
                throw .unknownApprovalRequest(requestID: answeredRequestID)
            }
            let stillPendingApprovalRequests = pendingApprovalRequests.filter { $0.requestID != answeredRequestID }
            return stillPendingApprovalRequests.isEmpty ? .running : .awaitingApproval(pendingApprovalRequests: stillPendingApprovalRequests)

        // A turn can only complete once it has started; starting can still fail, or be
        // stopped by OpenClicky quitting before anything was spawned.
        case (.starting, .turnFinished(.failed(let failureReason))):
            return .finished(outcome: .failed(reason: failureReason))
        case (.starting, .turnFinished(.interrupted(let interruptionReason))):
            return .finished(outcome: .interrupted(reason: interruptionReason))
        case (.running, .turnFinished(let outcome)), (.awaitingApproval, .turnFinished(let outcome)):
            return .finished(outcome: outcome)
        // A failure that rules out resuming (the folder is gone, the record couldn't be
        // saved) stays a failure: shown as cancelled, the job would offer a Resume that
        // can't work.
        case (.cancelling, .turnFinished(.failed(let failureReason))) where !failureReason.allowsResume:
            return .finished(outcome: .failed(reason: failureReason))
        // Whatever else ended the turn (the interrupt, a late completion, the process
        // exiting), the user asked for it to stop, so it reads as cancelled.
        case (.cancelling, .turnFinished):
            return .finished(outcome: .cancelled)

        // Nothing is running yet, so there is nothing to interrupt.
        case (.queued, .cancelRequested):
            return .finished(outcome: .cancelled)
        case (.starting, .cancelRequested), (.running, .cancelRequested):
            return .cancelling(pendingApprovalRequestIDs: [], forceStopRequested: false)
        case (.awaitingApproval(let pendingApprovalRequests), .cancelRequested):
            return .cancelling(pendingApprovalRequestIDs: pendingApprovalRequests.map(\.requestID), forceStopRequested: false)
        case (.cancelling(let pendingApprovalRequestIDs, forceStopRequested: false), .forceStopRequested):
            return .cancelling(pendingApprovalRequestIDs: pendingApprovalRequestIDs, forceStopRequested: true)

        case (.finished(let outcome), .resumeRequested) where outcome.isResumable:
            return .queued

        default:
            throw .illegalTransition(from: self, event: event)
        }
    }

    // The state to show after OpenClicky launches: no session object survives a quit,
    // so a job that was working can't still be. A job being cancelled counts as
    // cancelled (that is what the user asked for); any other working job becomes
    // interrupted. Queued and finished jobs are unchanged.
    //
    // `agentProcessMayBeUntracked` is true when the record says a spawn was in progress
    // but no process was recorded. The job is then interrupted with a reason that needs
    // the user's confirmation to resume, since an agent nobody tracks may be on the
    // session: a cancelled job would resume without asking, and a queued or finished one
    // with the marker (which `JobStore.claimSession` only sets while starting) can't be
    // trusted either. The one exception is a failure that rules out resuming (the folder
    // is gone, the record couldn't be saved): it stays as it is, since such a job can
    // never start another process.
    func recoveredAfterAppLaunch(agentProcessMayBeUntracked: Bool) -> JobLifecycleState {
        if agentProcessMayBeUntracked {
            if case .finished(.failed(let failureReason)) = self, !failureReason.allowsResume {
                return self
            }
            return .finished(outcome: .interrupted(reason: .appStoppedWhileStartingAgent))
        }
        switch self {
        case .queued, .finished:
            return self
        case .cancelling:
            return .finished(outcome: .cancelled)
        case .starting, .running, .awaitingApproval:
            return .finished(outcome: .interrupted(reason: .appStoppedWhileAgentWasWorking))
        }
    }
}

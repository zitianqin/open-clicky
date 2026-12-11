import Foundation

// What a running job tells the app, in order. The stream ends when the turn's process
// has exited and the record holds the turn's outcome.
public enum JobSessionUpdate: Sendable, Equatable {
    // The record after a change: lifecycle state, plan, usage or final message.
    case recordChanged(JobRecord)
    // One line about what the agent is doing now.
    case activityChanged(String)
    // Stream-only, like the activity line: not kept in the record, so the app shows it
    // for this turn and it is gone after a relaunch.
    // Tools the job asked for that this CLI doesn't have (it drops unknown names
    // silently); the job runs without them.
    case requestedToolsUnavailable(toolNames: [String])
}

// Misuse of a session, as opposed to a job failing (which the record reports).
public enum JobSessionError: Error, Hashable, Sendable, CustomStringConvertible {
    case alreadyRun
    // The record's job runs on another agent than this session's.
    case wrongAgentKind(JobID, expectedAgentKind: AgentKind)
    // The queued job has no `pendingTurn` to run.
    case noPendingTurn(JobID)
    // No pending request has this id (already answered, or never asked).
    case unknownApprovalRequest(requestID: String)
    case store(JobStoreError)

    public var description: String {
        switch self {
        case .alreadyRun:
            return "This job session has already run its turn"
        case .wrongAgentKind(let jobID, let expectedAgentKind):
            return "Job \(jobID.shortID) isn't a \(expectedAgentKind.displayName) job"
        case .noPendingTurn(let jobID):
            return "Job \(jobID.shortID) has no turn waiting to run"
        case .unknownApprovalRequest(let requestID):
            return "The job isn't waiting on approval request \(requestID)"
        case .store(let storeError):
            return storeError.description
        }
    }
}

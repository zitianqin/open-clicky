import Foundation

public enum JobAgentKind: String, Codable, Hashable, Sendable {
    case claudeCode
    case codex
}

// One step of the plan the job's agent keeps (Claude's TaskCreate/TaskUpdate tools,
// Codex's `turn/plan/updated`).
public struct JobPlanStep: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Hashable, Sendable {
        case pending
        case inProgress
        case completed
    }

    public let text: String
    public let status: Status

    public init(text: String, status: Status) {
        self.text = text
        self.status = status
    }
}

// What the job has used so far, summed over its turns. Claude reports a list-price
// cost estimate; Codex reports tokens only, so the cost stays nil for Codex jobs.
public struct JobUsage: Codable, Hashable, Sendable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cachedInputTokens: Int
    public var estimatedCostUSD: Decimal?

    public init(inputTokens: Int, outputTokens: Int, cachedInputTokens: Int, estimatedCostUSD: Decimal?) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.estimatedCostUSD = estimatedCostUSD
    }
}

// The structured final message of a turn (the `--json-schema` / `outputSchema`
// object), kept in full. `JobRecallBlock` bounds what it quotes back into chat turns.
public struct JobFinalMessage: Codable, Hashable, Sendable {
    public let spokenSummary: String
    public let details: String
    // Paths the agent reports writing, as it wrote them.
    public let outputFiles: [String]

    public init(spokenSummary: String, details: String, outputFiles: [String]) {
        self.spokenSummary = spokenSummary
        self.details = details
        self.outputFiles = outputFiles
    }
}

// A running CLI process, identified well enough to survive an OpenClicky crash: a
// process id alone can be reused by an unrelated process, so the kernel's start time
// is stored with it. Microseconds since 1970, as the kernel reports it, so the value
// round-trips through JSON exactly. The process group is the one the kernel reported,
// for ending a leftover together with its children (see `JobProcessLiveness.swift`).
public struct JobProcessIdentity: Codable, Hashable, Sendable {
    public let processIdentifier: Int32
    public let startTimeMicrosecondsSince1970: Int64
    public let processGroupID: Int32

    public init(processIdentifier: Int32, startTimeMicrosecondsSince1970: Int64, processGroupID: Int32) {
        self.processIdentifier = processIdentifier
        self.startTimeMicrosecondsSince1970 = startTimeMicrosecondsSince1970
        self.processGroupID = processGroupID
    }
}

// The CLI process working on a job, kept in the record so a crash can't hide it.
// Managed by `JobStore`'s session claim.
public enum JobSessionProcess: Codable, Hashable, Sendable {
    // Saved by `claimSession` before spawning: a process may exist that isn't recorded
    // yet, so launch recovery can't rule out an agent it doesn't know about.
    case spawnInProgress
    case running(JobProcessIdentity)
}

// Everything OpenClicky keeps about one job, saved as job.json in the Jobs store folder
// (Application Support). Nothing stops a process running as the user from writing
// there, so the record is only out of the job's reach while this holds: later stages
// must keep the store folder outside every root a job's CLI may write (Claude's sandbox
// `denyWrite` and the `--restricted` working folders, Codex's workspace-write roots).
// The store also never trusts the record with a path: the workspace is rebuilt from
// the agent folder and the folder name, which must be the job's own (`JobStore`).
//
// Format changes: a field added later must be optional (or decode with a default), so
// records written by older versions still load; see `JobStore.decodeRecord`.
public struct JobRecord: Codable, Hashable, Sendable {
    // Bump when a stored field changes meaning, and teach `JobStore.decodeRecord` to
    // migrate records from older versions. Adding an optional field needs no bump.
    static let currentSchemaVersion = 1
    static let firstSchemaVersion = 1

    // The format the record was written in; set to the current one once it has been
    // read, since it is saved in the current format from then on.
    var schemaVersion: Int
    public let id: JobID
    public let title: String
    // The full instructions the chat agent wrote; the card shows all of it.
    public let brief: String
    public let agentKind: JobAgentKind
    // The model value passed to the CLI.
    public let modelIdentifier: String
    // The job's folder name inside the agent folder, always
    // `JobWorkspaceLayout.folderName(forJobID:title:)`. Use `JobStore.workspace(for:)`,
    // which checks it, rather than building a path from it.
    public let workspaceFolderName: String
    public private(set) var lifecycleState: JobLifecycleState
    public let createdAt: Date
    public private(set) var updatedAt: Date
    // What Codex's `thread/resume` needs; nil until `thread/start` returns it. Claude jobs
    // never set it: their session id is derived (`claudeSessionID`).
    public var codexThreadID: String?
    public private(set) var approvalGrants: [JobApprovalGrant]
    public internal(set) var sessionProcess: JobSessionProcess?
    public var planSteps: [JobPlanStep]
    public var latestFinalMessage: JobFinalMessage?
    public var usage: JobUsage?
    // Added after the first format, so optional on disk; read through `isDismissed`.
    private var dismissed: Bool?

    public init(
        id: JobID,
        title: String,
        brief: String,
        agentKind: JobAgentKind,
        modelIdentifier: String,
        createdAt: Date
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.title = title
        self.brief = brief
        self.agentKind = agentKind
        self.modelIdentifier = modelIdentifier
        workspaceFolderName = JobWorkspaceLayout.folderName(forJobID: id, title: title)
        lifecycleState = .queued
        self.createdAt = createdAt
        updatedAt = createdAt
        codexThreadID = nil
        approvalGrants = []
        sessionProcess = nil
        planSteps = []
        latestFinalMessage = nil
        usage = nil
        dismissed = false
    }

    // A Claude job runs with `--session-id <this>` on its first turn and `--resume <this>`
    // after, so its session id is the job's own UUID and never stored separately.
    // Lowercase, as Claude reports it back in `session_id`.
    public var claudeSessionID: String {
        id.uuid.uuidString.lowercased()
    }

    // Set by Dismiss: the card stack hides the job.
    public var isDismissed: Bool {
        get { dismissed ?? false }
        set { dismissed = newValue }
    }

    // The failure reason, when the job ended in failure.
    public var failureReason: JobFailureReason? {
        guard case .finished(.failed(let failureReason)) = lifecycleState else {
            return nil
        }
        return failureReason
    }

    public mutating func applyLifecycleEvent(_ event: JobLifecycleEvent, at eventDate: Date) throws(JobLifecycleTransitionError) {
        lifecycleState = try lifecycleState.applying(event)
        updatedAt = eventDate
    }

    // Used by launch recovery; see `JobLifecycleState.recoveredAfterAppLaunch`.
    mutating func recoverLifecycleStateAfterAppLaunch(agentProcessMayBeUntracked: Bool, at recoveryDate: Date) {
        let recoveredLifecycleState = lifecycleState.recoveredAfterAppLaunch(agentProcessMayBeUntracked: agentProcessMayBeUntracked)
        guard recoveredLifecycleState != lifecycleState else { return }
        lifecycleState = recoveredLifecycleState
        updatedAt = recoveryDate
    }

    // The stored grant that answers this request without asking, if any. `workspace` is
    // this job's (`JobStore.workspace(for:)`).
    public func approvalGrant(
        covering approvalRequest: JobApprovalRequest,
        in workspace: JobWorkspace,
        pathResolver: any JobFileSystemPathResolving
    ) -> JobApprovalGrant? {
        approvalGrants.first { approvalGrant in
            approvalGrant.covers(approvalRequest, in: workspace, pathResolver: pathResolver)
        }
    }

    // "Allow for this job": stores the grant for exactly what `approvalRequest` asks.
    // Throws when the request isn't eligible (the card shouldn't have offered it).
    public mutating func addApprovalGrant(
        coveringExactly approvalRequest: JobApprovalRequest,
        in workspace: JobWorkspace,
        pathResolver: any JobFileSystemPathResolving
    ) throws(JobApprovalGrantError) {
        guard let approvalGrant = JobApprovalGrant(coveringExactly: approvalRequest, in: workspace, pathResolver: pathResolver) else {
            throw .notEligibleForJobWideGrant(requestID: approvalRequest.requestID)
        }
        guard !approvalGrants.contains(approvalGrant) else { return }
        approvalGrants.append(approvalGrant)
    }
}

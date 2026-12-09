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
// the agent folder and the job's id and title, never from a stored path (`JobStore`).
public struct JobRecord: Codable, Hashable, Sendable {
    // The only format so far; `JobStore.decodeRecord` reads no other. Once a version has
    // shipped, a field added later must decode with a default when it is missing (a
    // custom `init(from:)` using `decodeIfPresent`), so existing records still load
    // without a bump. Bump only when a stored field changes meaning, and then teach
    // `decodeRecord` to convert the older format.
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    public let id: JobID
    public let title: String
    // The full instructions the chat agent wrote; the card shows all of it.
    public let brief: String
    public let agentKind: JobAgentKind
    // The model value passed to the CLI.
    public let modelIdentifier: String
    public private(set) var lifecycleState: JobLifecycleState
    public let createdAt: Date
    public private(set) var updatedAt: Date
    // What Codex's `thread/resume` needs; nil until `thread/start` returns it. Claude jobs
    // never set it: their session id is derived (`claudeSessionID`).
    public var codexThreadID: String?
    public internal(set) var sessionProcess: JobSessionProcess?
    public var planSteps: [JobPlanStep]
    public var latestFinalMessage: JobFinalMessage?
    public var usage: JobUsage?
    // Set by Dismiss: the card stack hides the job.
    public var isDismissed: Bool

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
        lifecycleState = .queued
        self.createdAt = createdAt
        updatedAt = createdAt
        codexThreadID = nil
        sessionProcess = nil
        planSteps = []
        latestFinalMessage = nil
        usage = nil
        isDismissed = false
    }

    // A Claude job runs with `--session-id <this>` on its first turn and `--resume <this>`
    // after, so its session id is the job's own UUID and never stored separately.
    // Lowercase, as Claude reports it back in `session_id`.
    public var claudeSessionID: String {
        id.uuid.uuidString.lowercased()
    }

    // The job's folder name inside the agent folder. Derived, never stored, so an edited
    // record can't name another folder. Use `JobStore.workspace(for:)`, which checks the
    // folder, rather than building a path from it.
    var workspaceFolderName: String {
        JobWorkspaceLayout.folderName(forJobID: id, title: title)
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
}

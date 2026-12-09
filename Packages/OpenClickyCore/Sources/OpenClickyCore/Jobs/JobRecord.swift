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
    // The id Claude's TaskCreate gave the task, which a later TaskUpdate names, in this
    // turn or a later one. Nil for Codex, whose plan arrives whole each time.
    public let claudeTaskID: String?

    public init(text: String, status: Status, claudeTaskID: String?) {
        self.text = text
        self.status = status
        self.claudeTaskID = claudeTaskID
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
    // never set it: they use `claudeSessionID`.
    public var codexThreadID: String?
    // The Claude Code session the job's turns run in: `--session-id <this>` until the
    // CLI has saved the conversation, `--resume <this>` after. Starts as the job's own
    // UUID, lowercase as Claude reports it back in `session_id`. A turn that ends before
    // the model's first answer leaves an id that can neither be resumed ("No
    // conversation found") nor created again ("already in use"), measured in FINDINGS
    // §11, so a follow-up to such a turn starts under a new id (`ClaudeJobSession`).
    public internal(set) var claudeSessionID: String
    // Whether the CLI has saved the conversation under `claudeSessionID`, so the next
    // turn can resume it: set once a turn's model has answered (its first `assistant`
    // event or its `result`). `system/init` comes too early: the session file then holds
    // no conversation yet (FINDINGS §11).
    public internal(set) var claudeSessionEstablished: Bool
    public internal(set) var sessionProcess: JobSessionProcess?
    // The turn waiting for a running-job slot, kept on disk so a queued job survives a
    // relaunch. Only set while the job is queued: a new job waits with its brief, and a
    // follow-up or Resume sets its message after `resumeRequested`. Any event that moves
    // the job out of queued (the slot grant that starts the turn, a cancel) clears it.
    public var pendingTurn: JobTurn?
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
        claudeSessionID = id.uuid.uuidString.lowercased()
        claudeSessionEstablished = false
        sessionProcess = nil
        pendingTurn = .initialBrief
        planSteps = []
        latestFinalMessage = nil
        usage = nil
        isDismissed = false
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
        setLifecycleState(try lifecycleState.applying(event), at: eventDate)
    }

    // Used by launch recovery; see `JobLifecycleState.recoveredAfterAppLaunch`.
    mutating func recoverLifecycleStateAfterAppLaunch(agentProcessMayBeUntracked: Bool, at recoveryDate: Date) {
        let recoveredLifecycleState = lifecycleState.recoveredAfterAppLaunch(agentProcessMayBeUntracked: agentProcessMayBeUntracked)
        guard recoveredLifecycleState != lifecycleState else { return }
        setLifecycleState(recoveredLifecycleState, at: recoveryDate)
    }

    // The one place the state changes, so a pending turn never outlives the queue.
    private mutating func setLifecycleState(_ newLifecycleState: JobLifecycleState, at changeDate: Date) {
        lifecycleState = newLifecycleState
        if newLifecycleState != .queued {
            pendingTurn = nil
        }
        updatedAt = changeDate
    }
}

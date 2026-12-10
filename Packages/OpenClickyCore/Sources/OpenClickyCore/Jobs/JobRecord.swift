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
    // The id the agent gave the step's task, which a later update names: Claude's
    // TaskCreate id, named by TaskUpdate in this turn or a later one of the same session
    // (the ids carry on across `--resume`, FINDINGS §12). Nil for Codex, whose plan
    // arrives whole each time, and once the session it belonged to is gone.
    public let agentTaskID: String?

    public init(text: String, status: Status, agentTaskID: String?) {
        self.text = text
        self.status = status
        self.agentTaskID = agentTaskID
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
    // never set it: they use `establishedClaudeSessionID`.
    public var codexThreadID: String?
    // The Claude Code session holding the job's conversation, which the next turn
    // resumes (`--resume <this>`). Nil until a turn's model first answers: each turn
    // without one starts a new session under a fresh id (`--session-id`), saved here on
    // that turn's first `assistant` event after a verified `system/init`. At init the CLI
    // hasn't saved the conversation yet (FINDINGS §11). Cleared again when a resume finds
    // the conversation gone (FINDINGS §12), so the next turn starts afresh with the brief.
    public internal(set) var establishedClaudeSessionID: String?
    public internal(set) var sessionProcess: JobSessionProcess?
    // The turn waiting for a running-job slot, kept on disk so a queued job survives a
    // relaunch. Only set while the job is queued: a new job waits with its brief,
    // `resumeRequested` restores the unanswered turn or else sets
    // `continueWhereItStopped`, and a follow-up sets its message. Any event that moves
    // the job out of queued (the slot grant that starts the turn, a cancel) moves it to
    // `unansweredTurn`. The app adds a follow-up only through `queueFollowUp(message:)`,
    // which keeps a turn restored from there.
    public internal(set) var pendingTurn: JobTurn?
    // The turn that left the queue but hasn't been answered yet: the job's agent hasn't
    // replied to it (for Claude, the turn's first `assistant` event after a verified
    // init). Until then the agent may never have received it (a resume that found no
    // conversation, a quit before the spawn, a cancel while queued), so the next
    // `resumeRequested` puts it back as `pendingTurn` and the next turn sends it again.
    // Resending one the agent did keep only repeats the user's words; dropping it would
    // lose them. The runner clears it on the answer.
    public internal(set) var unansweredTurn: JobTurn?
    // The turn the job is working on: set when it leaves the queue, kept until the turn
    // finishes. Unlike `unansweredTurn` it outlives the model's first answer, so the card
    // can show a follow-up for the whole turn (a follow-up the chat agent chose, which
    // the user should see before and while it runs). Nil when it's missing from an older
    // record.
    public private(set) var turnInProgress: JobTurn?
    public var planSteps: [JobPlanStep]
    public var latestFinalMessage: JobFinalMessage?
    public var usage: JobUsage?
    // Set by Dismiss (allowed in any state): the card stack hides the job. Cleared when
    // the job needs the user again: it asks for an approval, finishes, or is queued again
    // (a Resume or follow-up). See `setLifecycleState`.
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
        establishedClaudeSessionID = nil
        sessionProcess = nil
        pendingTurn = .initialBrief
        unansweredTurn = nil
        turnInProgress = nil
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

    // The one "most recent first" order, for the store's list, the card stack within a
    // group and the app's Jobs list: the later change first, then the later creation.
    public func wasChangedMoreRecently(than otherJobRecord: JobRecord) -> Bool {
        if updatedAt != otherJobRecord.updatedAt {
            return updatedAt > otherJobRecord.updatedAt
        }
        return createdAt > otherJobRecord.createdAt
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

    // Sets the follow-up the next turn sends. A turn restored from `unansweredTurn` is
    // kept ahead of it, so neither message is lost. A restored brief needs no merging:
    // it was never answered, so the job has no session yet, and a follow-up in a new
    // session carries the brief anyway (`ClaudeJobLaunchArguments.turnText`). A Resume's
    // carry-on turn is replaced: the user's message says what to do next. Only a queued
    // job takes a follow-up (after `resumeRequested`, which restores the turn). Brings a
    // dismissed card back: a follow-up can come from the chat agent alone, so its card
    // must show what was sent even when the job was already waiting.
    public mutating func queueFollowUp(message: String) throws(JobStoreError) {
        guard lifecycleState == .queued else {
            throw .followUpQueuedWhileNotQueued(jobID: id, lifecycleState: lifecycleState)
        }
        isDismissed = false
        switch pendingTurn {
        case .followUp(let restoredMessage)?:
            pendingTurn = .followUp(message: restoredMessage + "\n\n" + message)
        case .initialBrief?, .continueWhereItStopped?, nil:
            pendingTurn = .followUp(message: message)
        }
    }

    // The one place the state changes, so a pending turn never outlives the queue: it
    // leaves as the unanswered turn, and a resume brings that back. A resumed job whose
    // last turn was answered gets `continueWhereItStopped`, so every queued job has a
    // turn to run (without one it would sit queued for good). Also brings a dismissed
    // card back when the job needs the user again.
    private mutating func setLifecycleState(_ newLifecycleState: JobLifecycleState, at changeDate: Date) {
        let previousLifecycleState = lifecycleState
        lifecycleState = newLifecycleState
        switch newLifecycleState {
        case .needsYou, .finished, .queued:
            isDismissed = false
        case .starting, .running, .cancelling:
            break
        }
        if previousLifecycleState == .queued, newLifecycleState != .queued, let leavingTurn = pendingTurn {
            unansweredTurn = leavingTurn
            turnInProgress = leavingTurn
        }
        if case .finished = newLifecycleState {
            turnInProgress = nil
        }
        if newLifecycleState == .queued, previousLifecycleState != .queued, pendingTurn == nil {
            pendingTurn = unansweredTurn ?? .continueWhereItStopped
            unansweredTurn = nil
        }
        if newLifecycleState != .queued {
            pendingTurn = nil
        }
        updatedAt = changeDate
    }
}

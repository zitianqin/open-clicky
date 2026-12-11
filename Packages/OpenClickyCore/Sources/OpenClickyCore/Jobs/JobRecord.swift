import Foundation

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

    // This usage plus a later turn's. The cost is summed when both have one; otherwise
    // whichever has one is kept, so one turn without an estimate doesn't erase the rest.
    func adding(_ turnUsage: JobUsage) -> JobUsage {
        let summedEstimatedCostUSD: Decimal?
        if let earlierCostUSD = estimatedCostUSD, let turnCostUSD = turnUsage.estimatedCostUSD {
            summedEstimatedCostUSD = earlierCostUSD + turnCostUSD
        } else {
            summedEstimatedCostUSD = estimatedCostUSD ?? turnUsage.estimatedCostUSD
        }
        return JobUsage(
            inputTokens: inputTokens + turnUsage.inputTokens,
            outputTokens: outputTokens + turnUsage.outputTokens,
            cachedInputTokens: cachedInputTokens + turnUsage.cachedInputTokens,
            estimatedCostUSD: summedEstimatedCostUSD
        )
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

// How a job treats what its agent must ask the user for: WebFetch, WebSearch and
// anything else its permission mode doesn't allow by itself. Snapshotted onto the record
// when the job is created (`JobRecord.autonomyLevel`), so changing the setting never
// changes a job that already exists, its follow-ups or its resumes. Every level runs with
// the same permission mode and `--restricted` lockdown; they differ in the tools named
// and how requests are answered (`ClaudeJobToolName.requestedTools(for:)`,
// `ClaudeJobLaunchArguments`), and none maps to Claude's bypassPermissions or Codex's
// danger-full-access. Claude jobs only for now: Codex jobs don't exist yet. A record
// holding a level this version doesn't know (written by a newer one) doesn't decode, so
// it is listed as unreadable rather than run with a guessed level.
public enum JobAutonomyLevel: String, Codable, Hashable, Sendable, CaseIterable {
    // Every request puts the job in `awaitingApproval` until the user clicks Allow once or Deny.
    case askEachTime
    // Every request is refused at once, nobody is asked, and the job carries on without
    // it. The card lists what was refused (`JobRecord.latestTurnRefusals`).
    case denyAndCarryOn
    // Routine runs only (`isRoutineOnly`): WebSearch runs without asking, WebFetch isn't
    // there at all, and any other request is refused as under `denyAndCarryOn`. Search
    // queries are then the job's only way out, so a page it reads can't make it send its
    // folder to an address. It exists because a routine runs unattended: asking would leave
    // it waiting in `awaitingApproval`, and no web at all makes a briefing useless (FINDINGS §28).
    case searchWithoutAsking

    // What a new job gets until the user picks a level, and what a record saved before
    // levels existed reads as: the behaviour those jobs ran with.
    public static let defaultLevel: JobAutonomyLevel = .askEachTime

    // Whether only a routine's runs may be created at this level. `searchWithoutAsking` is
    // the one job-wide grant (WebSearch is pre-allowed), so it is given only where the user
    // set it on a routine they reviewed; a chat job is refused at creation
    // (`JobCenter.startNewJob`), whatever the chat turn passed.
    public var isRoutineOnly: Bool {
        switch self {
        case .askEachTime, .denyAndCarryOn:
            return false
        case .searchWithoutAsking:
            return true
        }
    }

    // The levels Settings › Jobs › Autonomy offers for the user's own jobs, in menu order.
    public static let levelsForChatJobs: [JobAutonomyLevel] = allCases.filter { !$0.isRoutineOnly }

    // The levels the routine editor offers, in menu order: every level, from no web to
    // searching without asking, then asking, which suits only a routine the user runs
    // while at the Mac (an unattended run would wait in `awaitingApproval`).
    public static let levelsForRoutines: [JobAutonomyLevel] = [.denyAndCarryOn, .searchWithoutAsking, .askEachTime]

    // A new routine's level until the user picks one: it runs unattended, so it neither
    // waits on the user nor uses the web unless they chose that.
    public static let defaultLevelForRoutines: JobAutonomyLevel = .denyAndCarryOn
}

// A tool call the job's CLI refused during a turn: outside the job folder
// (`--restricted`), denied by the user, or denied at once under `denyAndCarryOn`. Kept as
// the tool and what it would have acted on, read the way approval requests are
// (`JobApprovalTarget.ofClaudeToolCall`), never the whole input: a refused Write carries
// the file's contents.
public struct JobRefusedAction: Codable, Hashable, Sendable {
    public let toolName: String
    public let target: JobApprovalTarget

    public init(toolName: String, target: JobApprovalTarget) {
        self.toolName = toolName
        self.target = target
    }
}

// What the job's latest turn was refused, in the order it happened (Claude's
// `result.permission_denials`, FINDINGS §3). Bounded: an agent that keeps retrying a
// refused call can't grow the record or the card without limit; the count stays true.
public struct JobTurnRefusals: Codable, Hashable, Sendable {
    // Enough to show everything a turn was kept from doing in any ordinary job (a few
    // fetches or searches); past it the card says how many more there were.
    public static let maximumKeptRefusedActionCount = 20

    // The first `maximumKeptRefusedActionCount` refused actions.
    public private(set) var keptRefusedActions: [JobRefusedAction]
    // Every refused action of the turn, kept or not.
    public private(set) var refusedActionCount: Int

    public static let none = JobTurnRefusals(refusedActions: [])

    public init(refusedActions: [JobRefusedAction]) {
        keptRefusedActions = Array(refusedActions.prefix(Self.maximumKeptRefusedActionCount))
        refusedActionCount = refusedActions.count
    }

    // Refused actions past the kept ones. Never negative, even for an edited record.
    public var hiddenRefusedActionCount: Int {
        max(0, refusedActionCount - keptRefusedActions.count)
    }

    mutating func append(_ refusedAction: JobRefusedAction) {
        if keptRefusedActions.count < Self.maximumKeptRefusedActionCount {
            keptRefusedActions.append(refusedAction)
        }
        refusedActionCount += 1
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
    public let agentKind: AgentKind
    // The model value passed to the CLI.
    public let modelIdentifier: String
    // The autonomy setting when the job was created. Every turn of the job uses it, so a
    // follow-up or a resume can do neither more nor less than the job was started with
    // and the card has shown. Read as `askEachTime` from a record saved before levels
    // existed.
    public let autonomyLevel: JobAutonomyLevel
    // The routine that started this job and for which occurrence; nil for the user's own
    // jobs and for every record saved before routines existed. Only its brief turn's
    // outcome ever changes (`setLifecycleState`).
    public private(set) var routineRun: JobRoutineRun?
    // The skills copied into the job's folder when it was created, which every turn's
    // instructions list (`JobSkillSnapshot`). Fixed for the job's life, like the copies.
    // Empty when it's missing from an older record.
    public let attachedSkills: [JobAttachedSkill]
    // The connectors enabled when the job was created (only for `askEachTime` jobs,
    // `JobConnector.attachable`), by id and name only. Each turn looks them up again
    // (`JobConnectorLookup`) and reads their secrets from the Keychain as it starts
    // (`ClaudeJobMCPConfiguration`): one removed or switched off since is left out of that
    // turn (`latestTurnConnectorNotices` says so), one fixed since starts fixed. A connector
    // added later never reaches the job. Empty when it's missing from an older record.
    public let attachedConnectors: [JobAttachedConnector]
    // The Mac apps groups the chat's start directive asked for (`apps=…`, plan Revision 1
    // item 8) that were switched on when the job was created, in `MacToolGroup.allCases`
    // order. Kept so every turn of the job, resumes and follow-ups included, offers no
    // more than these: each turn narrows the built-in connector to them and to the
    // switches on in Settings then (`MacAppsConnector.narrowed`), so one switched off
    // since is left out and one switched on since never arrives. Empty for every job that didn't ask, so the built-in
    // connector is never attached to it; empty when it's missing from an older record.
    public let requestedMacAppGroups: [MacToolGroup]
    public private(set) var lifecycleState: JobLifecycleState
    public let createdAt: Date
    public private(set) var updatedAt: Date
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
    // The job's latest turns that ended with their final message, oldest first, at most
    // `maximumKeptAnsweredTurnCount`. Codex jobs run each turn in a new thread, which
    // knows the job only from what its input says (`CodexJobLaunch.turnText`); Claude
    // jobs resume their session and don't keep these. Empty when it's missing from an
    // older record.
    public private(set) var answeredTurns: [JobAnsweredTurn]
    public var usage: JobUsage?
    // What the latest turn was refused. Cleared when a new turn starts (the slot grant),
    // set from the turn's result; under `denyAndCarryOn` a stray approval request adds to
    // it as it is denied. Empty when it's missing from an older record.
    public internal(set) var latestTurnRefusals: JobTurnRefusals
    // What became of the job's connectors in the latest turn that the card should say:
    // left out (removed or switched off in Settings) or didn't start. Cleared when a new
    // turn starts, like the refusals. Empty when it's missing from an older record.
    public internal(set) var latestTurnConnectorNotices: [JobConnectorTurnNotice]
    // Set by Dismiss (allowed in any state): the card stack hides the job. Cleared when
    // the job needs the user again: it asks for an approval, finishes, or is queued again
    // (a Resume or follow-up). See `setLifecycleState`.
    public var isDismissed: Bool

    public init(
        id: JobID,
        title: String,
        brief: String,
        agentKind: AgentKind,
        modelIdentifier: String,
        autonomyLevel: JobAutonomyLevel,
        createdAt: Date,
        routineRun: JobRoutineRun? = nil,
        attachedSkills: [JobAttachedSkill] = [],
        attachedConnectors: [JobAttachedConnector] = [],
        requestedMacAppGroups: [MacToolGroup] = []
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.title = title
        self.brief = brief
        self.agentKind = agentKind
        self.modelIdentifier = modelIdentifier
        self.autonomyLevel = autonomyLevel
        self.routineRun = routineRun
        self.attachedSkills = attachedSkills
        self.attachedConnectors = attachedConnectors
        self.requestedMacAppGroups = requestedMacAppGroups
        lifecycleState = .queued
        self.createdAt = createdAt
        updatedAt = createdAt
        establishedClaudeSessionID = nil
        sessionProcess = nil
        pendingTurn = .initialBrief
        unansweredTurn = nil
        turnInProgress = nil
        planSteps = []
        latestFinalMessage = nil
        answeredTurns = []
        usage = nil
        latestTurnRefusals = .none
        latestTurnConnectorNotices = []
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

    // Enough for a new conversation to pick up a job of a few follow-ups; memory.md, which
    // the job keeps itself, carries the rest.
    static let maximumKeptAnsweredTurnCount = 10

    // Keeps `turn` and the final message it ended with as the job's latest answered turn,
    // dropping the oldest past `maximumKeptAnsweredTurnCount`.
    // Adds one turn's usage to the job's total (the first turn's usage starts it).
    mutating func addTurnUsage(_ turnUsage: JobUsage) {
        usage = usage?.adding(turnUsage) ?? turnUsage
    }

    mutating func recordAnsweredTurn(_ turn: JobTurn, finalMessage: JobFinalMessage) {
        answeredTurns.append(JobAnsweredTurn(turn: turn, finalMessage: finalMessage))
        answeredTurns.removeFirst(max(0, answeredTurns.count - Self.maximumKeptAnsweredTurnCount))
    }

    // See `JobRoutineRun.briefTurnSpannedSleep`; nothing for the user's own jobs.
    mutating func markBriefTurnAsSpanningSleep() {
        routineRun?.briefTurnSpannedSleep = true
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
    // session carries the brief anyway (`JobTurn.text`). A Resume's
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
        case .awaitingApproval, .finished, .queued:
            isDismissed = false
        case .starting, .running, .cancelling:
            break
        }
        // A new turn starts: the last turn's refusals are over, as the activity line is.
        if previousLifecycleState == .queued, newLifecycleState == .starting {
            latestTurnRefusals = .none
            latestTurnConnectorNotices = []
        }
        if previousLifecycleState == .queued, newLifecycleState != .queued, let leavingTurn = pendingTurn {
            unansweredTurn = leavingTurn
            turnInProgress = leavingTurn
            // The brief is sent again: only a sleep under this try counts for it.
            if leavingTurn == .initialBrief {
                routineRun?.briefTurnSpannedSleep = false
            }
        }
        if case .finished(let outcome) = newLifecycleState {
            // Every turn that sends the routine's brief records how it ended, the latest
            // winning: a brief interrupted before its answer and then resumed is sent again,
            // and that second try is the one that counts.
            if routineRun != nil, turnInProgress == .initialBrief {
                routineRun?.briefTurnOutcome = outcome
            }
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

// Decoding by hand only so that fields added after schema version 1 shipped decode with
// a default when an older record lacks them (see `currentSchemaVersion`): no version
// bump, and existing records keep loading. Encoding stays synthesized.
extension JobRecord {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        id = try container.decode(JobID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        brief = try container.decode(String.self, forKey: .brief)
        agentKind = try container.decode(AgentKind.self, forKey: .agentKind)
        modelIdentifier = try container.decode(String.self, forKey: .modelIdentifier)
        // Added with the autonomy setting. Records from before it ran every job asking.
        autonomyLevel = try container.decodeIfPresent(JobAutonomyLevel.self, forKey: .autonomyLevel) ?? .askEachTime
        // Added with routines. Every job before them was the user's own.
        routineRun = try container.decodeIfPresent(JobRoutineRun.self, forKey: .routineRun)
        // Added with skills. Records from before them had none.
        attachedSkills = try container.decodeIfPresent([JobAttachedSkill].self, forKey: .attachedSkills) ?? []
        // Added with connectors. Records from before them had none. Only the id and name
        // are read, so a record written while connectors were kept whole decodes too.
        attachedConnectors = try container.decodeIfPresent([JobAttachedConnector].self, forKey: .attachedConnectors) ?? []
        // Only a routine's run may hold a routine-only level (`JobCenter.startNewJob`
        // refuses any other). A record that does anyway was edited or written wrongly, so
        // it is unreadable rather than run with a grant nobody set up.
        if autonomyLevel.isRoutineOnly, routineRun == nil {
            throw DecodingError.dataCorruptedError(forKey: .autonomyLevel, in: container, debugDescription: "Autonomy level \(autonomyLevel.rawValue) is only for routine runs, and this job isn't one")
        }
        // Connectors go only to jobs that ask before every call (`JobConnector.attachable`);
        // at any other level every MCP call would run or be refused without the user.
        if !attachedConnectors.isEmpty, !autonomyLevel.canHaveConnectors {
            throw DecodingError.dataCorruptedError(forKey: .attachedConnectors, in: container, debugDescription: "Autonomy level \(autonomyLevel.rawValue) can't have connectors")
        }
        // Added with the Mac apps connector's `apps=` field. Records from before it asked
        // for none, so the built-in connector never reaches them.
        requestedMacAppGroups = try container.decodeIfPresent([MacToolGroup].self, forKey: .requestedMacAppGroups) ?? []
        // Routine runs never get the built-in connector (`JobCenter.startNewJob`): a record
        // that has it anyway is unreadable rather than run with the user's Mac data.
        if routineRun != nil, attachedConnectors.contains(where: { MacAppsConnector.isReserved($0.id) }) {
            throw DecodingError.dataCorruptedError(forKey: .attachedConnectors, in: container, debugDescription: "Routine runs can't have the Mac apps connector")
        }
        lifecycleState = try JobLifecycleState.decodeAcceptingLegacyKey(from: container, forKey: .lifecycleState)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        establishedClaudeSessionID = try container.decodeIfPresent(String.self, forKey: .establishedClaudeSessionID)
        sessionProcess = try container.decodeIfPresent(JobSessionProcess.self, forKey: .sessionProcess)
        pendingTurn = try container.decodeIfPresent(JobTurn.self, forKey: .pendingTurn)
        unansweredTurn = try container.decodeIfPresent(JobTurn.self, forKey: .unansweredTurn)
        turnInProgress = try container.decodeIfPresent(JobTurn.self, forKey: .turnInProgress)
        planSteps = try container.decode([JobPlanStep].self, forKey: .planSteps)
        latestFinalMessage = try container.decodeIfPresent(JobFinalMessage.self, forKey: .latestFinalMessage)
        // Added with Codex jobs.
        answeredTurns = try container.decodeIfPresent([JobAnsweredTurn].self, forKey: .answeredTurns) ?? []
        usage = try container.decodeIfPresent(JobUsage.self, forKey: .usage)
        // Added with the autonomy setting; before it, refusals weren't kept.
        latestTurnRefusals = try container.decodeIfPresent(JobTurnRefusals.self, forKey: .latestTurnRefusals) ?? .none
        // Added with connectors.
        latestTurnConnectorNotices = try container.decodeIfPresent([JobConnectorTurnNotice].self, forKey: .latestTurnConnectorNotices) ?? []
        isDismissed = try container.decode(Bool.self, forKey: .isDismissed)
    }
}

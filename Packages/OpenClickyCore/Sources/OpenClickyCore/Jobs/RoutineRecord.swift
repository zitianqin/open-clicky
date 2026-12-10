import Foundation

// Why a routine stopped running on its schedule.
public enum RoutinePauseReason: Codable, Hashable, Sendable {
    // The user switched it off.
    case byUser
    // Its runs kept failing (`RoutineRunHistory.consecutiveFailedRunCount`), so it was
    // switched off for the user's attention.
    case afterConsecutiveFailedRuns(count: Int)
}

// Whether a routine runs on its schedule.
public enum RoutineActivation: Codable, Hashable, Sendable {
    // Saved but never turned on: a routine the chat agent created waits here until the
    // user clicks Turn on, since a page the agent read could have asked for it and a
    // routine reruns unattended.
    case awaitingConfirmation
    case enabled
    case paused(reason: RoutinePauseReason)
}

// One routine: a schedule and a brief that start a new, ordinary job on each run.
// Saved in routines.json (`RoutineStore`). It holds only what nothing else records:
// what to run and when, whether it's on, and two bookkeeping dates. Everything about
// its runs (the latest, whether one is still working, the failure streak) is derived
// from the job records that carry its id (`JobRecord.routineRun`, `RoutineRunHistory`),
// so the two can't disagree.
public struct RoutineRecord: Codable, Hashable, Sendable {
    public let id: RoutineID
    public var title: String
    // The instructions each run's job is started with.
    public var brief: String
    public var schedule: RoutineSchedule
    // Snapshotted onto each run's job, like a job's own level.
    public var autonomyLevel: JobAutonomyLevel
    public var activation: RoutineActivation
    public let createdAt: Date
    public var updatedAt: Date
    // Every occurrence up to and including this date is spent and never runs: set to
    // the moment the routine is created, edited or turned on (so none of those starts a
    // surprise catch-up), and moved forward past occurrences the planner skips or marks
    // missed. An occurrence that ran is spent through its job's `routineRun.occurrence`
    // instead, which isn't copied here (one source of truth).
    public var consumedThrough: Date
    // Runs created before this date don't count toward the failure streak: set when the
    // user turns the routine back on, so earlier failures can't pause it again at once.
    public var failureStreakResetAt: Date

    // A new routine. Its consumed and streak-reset dates start at its creation.
    public init(
        id: RoutineID,
        title: String,
        brief: String,
        schedule: RoutineSchedule,
        autonomyLevel: JobAutonomyLevel,
        activation: RoutineActivation,
        createdAt: Date
    ) {
        self.id = id
        self.title = title
        self.brief = brief
        self.schedule = schedule
        self.autonomyLevel = autonomyLevel
        self.activation = activation
        self.createdAt = createdAt
        updatedAt = createdAt
        consumedThrough = createdAt
        failureStreakResetAt = createdAt
    }
}

// Which routine started a job, and for which scheduled time. Set when the run's job is
// created and kept on the job's record for good, so the routine's history is the job
// records themselves.
public struct JobRoutineRun: Codable, Hashable, Sendable {
    public let routineID: RoutineID
    // The scheduled time this run is for; nil for a run the user started by hand (Run
    // now), which spends no occurrence.
    public let occurrence: Date?
    // How the latest turn that sent the routine's brief ended (`JobTurn.initialBrief`),
    // set by the record whenever such a turn finishes. Only it counts toward the failure
    // streak: a follow-up the user sends later is their own work, not the routine's. A
    // brief interrupted before its answer and resumed is sent again, and that later try
    // replaces the interruption. Nil until a brief turn has finished.
    public internal(set) var briefTurnOutcome: JobOutcome?
    // Whether the Mac slept while the brief turn was being worked on (starting, running
    // or waiting on the user), set by `JobStore.markRoutineBriefTurnsAsSpanningSleep`
    // when the app sees it wake. A failure then counts as an interruption, not toward
    // pausing: the Mac sleeping under a run isn't the routine's fault. Saved on the record,
    // so the streak reads the same after a relaunch. Cleared when the brief is sent again.
    public internal(set) var briefTurnSpannedSleep: Bool

    public init(routineID: RoutineID, occurrence: Date?) {
        self.routineID = routineID
        self.occurrence = occurrence
        briefTurnOutcome = nil
        briefTurnSpannedSleep = false
    }

    private enum CodingKeys: String, CodingKey {
        case routineID
        case occurrence
        case briefTurnOutcome
        case briefTurnSpannedSleep
    }

    // By hand only so a record saved before `briefTurnSpannedSleep` existed reads it as
    // false (see `JobRecord.currentSchemaVersion`).
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        routineID = try container.decode(RoutineID.self, forKey: .routineID)
        occurrence = try container.decodeIfPresent(Date.self, forKey: .occurrence)
        briefTurnOutcome = try container.decodeIfPresent(JobOutcome.self, forKey: .briefTurnOutcome)
        briefTurnSpannedSleep = try container.decodeIfPresent(Bool.self, forKey: .briefTurnSpannedSleep) ?? false
    }
}

// A change the user makes to the routines (Settings; S6 adds voice), carried out by
// `RoutineStore.apply(_:at:)` on `JobCenter.routineStore`.
public enum RoutineChange: Hashable, Sendable {
    case create(title: String, brief: String, schedule: RoutineSchedule, autonomyLevel: JobAutonomyLevel, activation: RoutineActivation)
    case edit(RoutineID, title: String, brief: String, schedule: RoutineSchedule, autonomyLevel: JobAutonomyLevel)
    // Turn on: a routine awaiting confirmation, or a paused one.
    case turnOn(RoutineID)
    case pauseByUser(RoutineID)
    // Its runs are ordinary jobs and are left alone: one still working finishes as it would.
    case delete(RoutineID)
}

extension RoutineRecord {
    // Editing and turning on spend every occurrence up to `changeDate`
    // (`consumedThrough`), as creating does (`init`), so none of them starts a surprise
    // catch-up run for a time the user wasn't expecting one. Turning on also restarts the
    // failure streak, so the failures that paused the routine can't pause it again at once.
    mutating func edit(title newTitle: String, brief newBrief: String, schedule newSchedule: RoutineSchedule, autonomyLevel newAutonomyLevel: JobAutonomyLevel, at changeDate: Date) {
        title = newTitle
        brief = newBrief
        schedule = newSchedule
        autonomyLevel = newAutonomyLevel
        consumedThrough = changeDate
    }

    // Whether a run started from `claimedRoutineRecord` is still the run this routine
    // wants: not paused or turned off since, and the same brief, schedule and level.
    func runsTheSameWork(as claimedRoutineRecord: RoutineRecord) -> Bool {
        activation == claimedRoutineRecord.activation
            && brief == claimedRoutineRecord.brief
            && schedule == claimedRoutineRecord.schedule
            && autonomyLevel == claimedRoutineRecord.autonomyLevel
    }

    mutating func turnOn(at changeDate: Date) {
        activation = .enabled
        consumedThrough = changeDate
        failureStreakResetAt = changeDate
    }

    // Carries out a planner decision that spends occurrences, on the record as it is when
    // saved (the plan was made a moment earlier, and the user may have edited or turned
    // the routine on since, spending more): it only moves `consumedThrough` forward,
    // except to correct a clock that was put back, which only moves it back.
    mutating func spendOccurrences(through consumedOccurrence: Date, because consumption: RoutineOccurrenceConsumption) {
        switch consumption {
        case .missed, .skippedWhileRunUnfinished:
            consumedThrough = max(consumedThrough, consumedOccurrence)
        case .clockMovedBack:
            consumedThrough = min(consumedThrough, consumedOccurrence)
        }
    }

    // Carries out a planner pause, unless the user paused it meanwhile or turned it back
    // on since the plan read the streak (`failureStreakResetAt` moved): the failures the
    // plan counted no longer count.
    mutating func pauseAfterConsecutiveFailedRuns(count consecutiveFailedRunCount: Int, failureStreakResetAtWhenPlanned: Date) {
        guard activation == .enabled, failureStreakResetAt == failureStreakResetAtWhenPlanned else { return }
        activation = .paused(reason: .afterConsecutiveFailedRuns(count: consecutiveFailedRunCount))
    }
}

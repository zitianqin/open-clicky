import Foundation

// Why a routine stopped running on its schedule.
public enum RoutinePauseReason: Codable, Hashable, Sendable {
    // The user switched it off.
    case byUser
    // Its runs kept failing (`RoutineRunHistory.consecutiveFailedRunCount`), so it was
    // switched off for the user's attention.
    case afterConsecutiveFailedRuns(count: Int)
}

// The most a routine's run may spend per turn, in US dollars, passed to Claude Code as
// `--max-budget-usd` (`ClaudeJobLaunchArguments.spendLimitArguments`). The CLI checks it
// after each request to the model, so a turn can go over by one request (FINDINGS §29):
// the limit is "about", never exact. Always more than zero: a value that isn't is refused
// when made and when read, so routines.json with one is unreadable rather than run
// without a limit or with one that stops every run at once.
public struct JobSpendLimit: Codable, Hashable, Sendable {
    public let maximumUSD: Decimal

    public init?(maximumUSD: Decimal) {
        guard maximumUSD.isFinite, maximumUSD > 0 else { return nil }
        self.maximumUSD = maximumUSD
    }

    // The flag's value: `Decimal`'s description, which always uses "." whatever the
    // user's locale, and never an exponent.
    var commandLineValue: String {
        maximumUSD.description
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let decodedMaximumUSD = try container.decode(Decimal.self)
        guard let spendLimit = JobSpendLimit(maximumUSD: decodedMaximumUSD) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "A spend limit must be more than zero, got \(decodedMaximumUSD)")
        }
        self = spendLimit
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(maximumUSD)
    }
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
    // The most each turn of a run may spend, snapshotted onto each run's job
    // (`JobRoutineRun.spendLimit`); nil runs without one. Per turn, not per run: each
    // turn is its own process, and Claude Code gives every process a fresh budget, a
    // `--resume` included (FINDINGS §29). A run is normally one turn (its brief); only
    // the user's Resume from the card adds another, with a fresh limit. Added after
    // routines.json's first version: a file without it decodes as nil.
    public var spendLimitPerTurnUSD: JobSpendLimit?
    public var activation: RoutineActivation
    // The ready-made routine this one was added from, if any, so Settings stops offering
    // to add it again while it exists, however the user has edited it since (the brief is
    // meant to be filled in, so matching title and brief would offer it again after an
    // edit). Nil for routines the user wrote and, by the synthesised decoding of an
    // optional, for routines.json written before it existed.
    public let createdFromTemplate: RoutineTemplateID?
    // What the user said or typed in the chat turn that asked for this routine, shown in
    // Settings beside the brief while it awaits Turn on, so the user can check the brief
    // the chat agent wrote against what they asked for. Set only by
    // `RoutineChange.createFromChat`; nil for routines made in Settings and, by the
    // synthesised decoding of an optional, for routines.json written before it existed.
    public let userWords: String?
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
        spendLimitPerTurnUSD: JobSpendLimit? = nil,
        activation: RoutineActivation,
        createdFromTemplate: RoutineTemplateID? = nil,
        userWords: String? = nil,
        createdAt: Date
    ) {
        self.id = id
        self.title = title
        self.brief = brief
        self.schedule = schedule
        self.autonomyLevel = autonomyLevel
        self.spendLimitPerTurnUSD = spendLimitPerTurnUSD
        self.activation = activation
        self.createdFromTemplate = createdFromTemplate
        self.userWords = userWords
        self.createdAt = createdAt
        updatedAt = createdAt
        consumedThrough = createdAt
        failureStreakResetAt = createdAt
    }
}

extension RoutineRecord {
    // The one order routines are listed in: the first created first, the id breaking a
    // tie, so a list of them doesn't reorder as they run or change. The store and the
    // app's published copy both use it.
    public static func sortedOldestFirst(_ routineRecords: some Sequence<RoutineRecord>) -> [RoutineRecord] {
        routineRecords.sorted { firstRoutine, secondRoutine in
            if firstRoutine.createdAt != secondRoutine.createdAt {
                return firstRoutine.createdAt < secondRoutine.createdAt
            }
            return firstRoutine.id.uuid.uuidString < secondRoutine.id.uuid.uuidString
        }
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
    // The routine's `spendLimitPerTurnUSD` when the run was created, passed to every turn
    // of the run's job, each of which gets the whole limit again; nil runs without one. A snapshot, like the autonomy level, so
    // editing the routine never changes a run that exists.
    public let spendLimit: JobSpendLimit?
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

    public init(routineID: RoutineID, occurrence: Date?, spendLimit: JobSpendLimit? = nil) {
        self.routineID = routineID
        self.occurrence = occurrence
        self.spendLimit = spendLimit
        briefTurnOutcome = nil
        briefTurnSpannedSleep = false
    }

    private enum CodingKeys: String, CodingKey {
        case routineID
        case occurrence
        case spendLimit
        case briefTurnOutcome
        case briefTurnSpannedSleep
    }

    // By hand only so a record saved before `briefTurnSpannedSleep` existed reads it as
    // false, and one saved before `spendLimit` existed as no limit (see
    // `JobRecord.currentSchemaVersion`).
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        routineID = try container.decode(RoutineID.self, forKey: .routineID)
        occurrence = try container.decodeIfPresent(Date.self, forKey: .occurrence)
        spendLimit = try container.decodeIfPresent(JobSpendLimit.self, forKey: .spendLimit)
        briefTurnOutcome = try container.decodeIfPresent(JobOutcome.self, forKey: .briefTurnOutcome)
        briefTurnSpannedSleep = try container.decodeIfPresent(Bool.self, forKey: .briefTurnSpannedSleep) ?? false
    }
}

// A change the user makes to the routines, from Settings or the chat, carried out by
// `RoutineStore.apply(_:at:)` on `JobCenter.routineStore`.
public enum RoutineChange: Hashable, Sendable {
    // A routine the chat agent asked for (`JobDirective.createRoutine`). It takes no
    // activation or level: `RoutineRecord.fromChat` fixes both, so no caller can make a
    // chat routine that runs before the user has read it, or one that reaches the web.
    case createFromChat(title: String, brief: String, schedule: RoutineSchedule, userWords: String)
    case create(title: String, brief: String, schedule: RoutineSchedule, autonomyLevel: JobAutonomyLevel, spendLimitPerTurnUSD: JobSpendLimit?, activation: RoutineActivation, createdFromTemplate: RoutineTemplateID? = nil)
    case edit(RoutineID, title: String, brief: String, schedule: RoutineSchedule, autonomyLevel: JobAutonomyLevel, spendLimitPerTurnUSD: JobSpendLimit?)
    // Turn on: a routine awaiting confirmation, or a paused one.
    case turnOn(RoutineID)
    case pauseByUser(RoutineID)
    // Its runs are ordinary jobs and are left alone: one still working finishes as it would.
    case delete(RoutineID)
}

extension RoutineRecord {
    // A routine created from a chat reply waits for the user's Turn on: it reruns
    // unattended, and a page the chat agent read could have asked for it, but a page can't
    // click the button. Until then it never runs, Run now included.
    public static let activationOfRoutinesFromChat = RoutineActivation.awaitingConfirmation
    // No web (deny and carry on), whatever the chat's own autonomy setting: the brief was
    // written by a model that may have read an injected page, so it starts with the
    // fewest powers. The user can change it in Settings before turning it on.
    public static let autonomyLevelOfRoutinesFromChat = JobAutonomyLevel.denyAndCarryOn

    // The routine `RoutineChange.createFromChat` saves: awaiting Turn on, no web, no spend
    // limit (it can't search, so it spends only on its own model turns), with the user's
    // words kept for review.
    static func fromChat(id: RoutineID, title: String, brief: String, schedule: RoutineSchedule, userWords: String, createdAt: Date) -> RoutineRecord {
        RoutineRecord(
            id: id,
            title: title,
            brief: brief,
            schedule: schedule,
            autonomyLevel: autonomyLevelOfRoutinesFromChat,
            spendLimitPerTurnUSD: nil,
            activation: activationOfRoutinesFromChat,
            userWords: userWords,
            createdAt: createdAt
        )
    }

    // The one rule for pausing a routine from a chat reply, used by routing (on the
    // routine as the turn read it) and by `JobCenter` (on the routine as it is when
    // saved): only a routine that is on can be paused. One waiting for Turn on is refused
    // so it keeps waiting for the user's review rather than become an ordinary paused
    // routine a switch could start; one already paused, by the user or after failures,
    // is left as it is.
    func pausedFromChat() -> Result<RoutineRecord, JobDirectiveRefusal> {
        switch activation {
        case .enabled:
            var pausedRoutineRecord = self
            pausedRoutineRecord.activation = .paused(reason: .byUser)
            return .success(pausedRoutineRecord)
        case .awaitingConfirmation:
            return .failure(.routineNotTurnedOnYet(id.shortID))
        case .paused:
            return .failure(.routineAlreadyPaused(id.shortID))
        }
    }

    // Editing and turning on spend every occurrence up to `changeDate`
    // (`consumedThrough`), as creating does (`init`), so none of them starts a surprise
    // catch-up run for a time the user wasn't expecting one. Turning on also restarts the
    // failure streak, so the failures that paused the routine can't pause it again at once.
    mutating func edit(title newTitle: String, brief newBrief: String, schedule newSchedule: RoutineSchedule, autonomyLevel newAutonomyLevel: JobAutonomyLevel, spendLimitPerTurnUSD newSpendLimitPerRunUSD: JobSpendLimit?, at changeDate: Date) {
        title = newTitle
        brief = newBrief
        schedule = newSchedule
        autonomyLevel = newAutonomyLevel
        spendLimitPerTurnUSD = newSpendLimitPerRunUSD
        consumedThrough = changeDate
    }

    // Whether a run started from `claimedRoutineRecord` is still the run this routine
    // wants: not paused or turned off since, and the same brief, schedule, level and spend
    // limit.
    func runsTheSameWork(as claimedRoutineRecord: RoutineRecord) -> Bool {
        activation == claimedRoutineRecord.activation
            && brief == claimedRoutineRecord.brief
            && schedule == claimedRoutineRecord.schedule
            && autonomyLevel == claimedRoutineRecord.autonomyLevel
            && spendLimitPerTurnUSD == claimedRoutineRecord.spendLimitPerTurnUSD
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

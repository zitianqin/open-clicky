import Foundation

// What the app knows about the Mac that decides whether a due run may start now. The
// app's scheduler (S4) keeps these from workspace notifications and its path monitor.
// System sleeps reach the runs themselves instead (`JobCenter.noteSystemSlept`), so the
// failure streak reads the same after a relaunch.
public struct RoutineRunConditions: Hashable, Sendable {
    // False between `willSleep` and `didWake`: no run starts then, so a dark wake (Power
    // Nap) can't start one with nobody there and the lid shut.
    public var isSystemAwake: Bool
    // A run that starts offline fails at once; a due run waits for the network instead.
    public var isNetworkAvailable: Bool

    public init(isSystemAwake: Bool, isNetworkAvailable: Bool) {
        self.isSystemAwake = isSystemAwake
        self.isNetworkAvailable = isNetworkAvailable
    }
}

// Why occurrences were spent without a run.
public enum RoutineOccurrenceConsumption: Hashable, Sendable {
    // Too long ago to catch up (past `RoutineSchedule.catchUpWindow`).
    case missed
    // Another run of the routine hadn't finished: occurrences are skipped, never stacked.
    case skippedWhileRunUnfinished
    // `consumedThrough` was after now: the clock had been set ahead and was put back.
    // Spent up to now, so the routine runs from the corrected clock on, with no catch-up.
    case clockMovedBack
}

// What one routine needs now.
public enum RoutineRunAction: Hashable, Sendable {
    // Not enabled, or nothing due.
    case none
    case start(occurrence: Date)
    // Due and in its catch-up window, but held back; it starts once the condition
    // clears, or is missed once the window closes.
    case waitForSystemWake(occurrence: Date)
    case waitForNetwork(occurrence: Date)
    // Save `consumedThrough = through` (never moved back by this, except for
    // `clockMovedBack`, which moves it back to now).
    case consume(through: Date, because: RoutineOccurrenceConsumption)
    // Its brief turns kept failing: switch it off for the user's attention. Carries the
    // `failureStreakResetAt` the streak was counted from, so a pause planned before the
    // user turned the routine back on isn't saved after it.
    case pause(consecutiveFailedRunCount: Int, failureStreakResetAt: Date)
}

public struct RoutineRunDecision: Hashable, Sendable {
    public let routineID: RoutineID
    public let action: RoutineRunAction
    // When this routine next needs planning, once `action` is carried out; always after
    // `now`, so a deadline can never fire in a loop. Nil when only a change (an edit,
    // turning on, waking, the network, a run finishing) can make it need anything.
    public let deadline: Date?
}

public struct RoutineRunPlan: Hashable, Sendable {
    // One per routine, in the order given.
    public let decisions: [RoutineRunDecision]
    // The earliest deadline: the one wall-clock timer the app arms. Nil: arm nothing.
    public let nextDeadline: Date?
}

// Decides every routine's run from the routines, their runs (the job records), the
// clock and the Mac's state. Pure, so the whole schedule is a table test; `JobCenter`
// carries the decisions out (`runDueRoutines`) and re-checks a start with the same
// function inside its actor (`startRoutineRunIfDue`), so the two can't disagree. It
// never loops or waits: it returns a deadline, and the app plans again then or when
// something changes (S4).
public enum RoutineRunPlanner {
    // A routine pauses once this many runs in a row failed their brief. One bad night
    // plus a retry is noise; three is a broken routine worth the user's attention. Must
    // stay below `RoutineRunHistory.maximumKeptRunsPerRoutine`, which bounds the runs
    // the streak is counted from.
    public static let maximumConsecutiveFailedRunsBeforePausing = 3

    // How far back from now the latest due occurrence is looked for in time-of-day
    // schedules: the longest gap between two occurrences (a week of weekend, searched by
    // `RoutineSchedule.maximumDaysSearchedForNextOccurrence`) plus a day for a
    // daylight-saving shift. Bounds the work after a long quit or a clock set years ahead
    // to a few days' occurrences, rather than walking every day in between.
    static let daysSearchedBackForLatestDueOccurrence = RoutineSchedule.maximumDaysSearchedForNextOccurrence + 1

    // Plans every routine. With jobs unavailable nothing can run, so nothing is planned
    // and no deadline is armed: jobs becoming available plans again.
    public static func plan(
        routines: [RoutineRecord],
        jobRecords: [JobRecord],
        now: Date,
        calendar: Calendar,
        conditions: RoutineRunConditions,
        areJobsAvailable: Bool
    ) -> RoutineRunPlan {
        guard areJobsAvailable else {
            return RoutineRunPlan(decisions: [], nextDeadline: nil)
        }
        let decisions = routines.map { routineRecord in
            decision(for: routineRecord, jobRecords: jobRecords, now: now, calendar: calendar, conditions: conditions)
        }
        return RoutineRunPlan(decisions: decisions, nextDeadline: decisions.compactMap(\.deadline).min())
    }

    // One routine's decision, in this order: only an enabled routine runs; a broken
    // routine pauses before anything else; a clock put back is corrected first; then the
    // latest due occurrence is missed (outside the catch-up window), skipped (a run is
    // unfinished), held (asleep, offline) or started. Older due occurrences are spent
    // with it: the run's own occurrence, or `consumedThrough`, covers everything before.
    public static func decision(
        for routineRecord: RoutineRecord,
        jobRecords: [JobRecord],
        now: Date,
        calendar: Calendar,
        conditions: RoutineRunConditions
    ) -> RoutineRunDecision {
        let routineID = routineRecord.id
        let schedule = routineRecord.schedule
        func decided(_ action: RoutineRunAction, deadline: Date?) -> RoutineRunDecision {
            RoutineRunDecision(routineID: routineID, action: action, deadline: deadline)
        }

        guard routineRecord.activation == .enabled else {
            return decided(.none, deadline: nil)
        }
        let consecutiveFailedRunCount = RoutineRunHistory.consecutiveFailedRunCount(of: routineRecord, in: jobRecords)
        if consecutiveFailedRunCount >= maximumConsecutiveFailedRunsBeforePausing {
            let pause = RoutineRunAction.pause(consecutiveFailedRunCount: consecutiveFailedRunCount, failureStreakResetAt: routineRecord.failureStreakResetAt)
            return decided(pause, deadline: nil)
        }
        if routineRecord.consumedThrough > now {
            let nextOccurrence = schedule.nextOccurrence(after: now, intervalAnchor: now, calendar: calendar)
            return decided(.consume(through: now, because: .clockMovedBack), deadline: nextOccurrence)
        }

        let spentThrough = spentThrough(of: routineRecord, jobRecords: jobRecords, now: now)
        guard let firstUnspentOccurrence = schedule.nextOccurrence(after: spentThrough, intervalAnchor: spentThrough, calendar: calendar) else {
            return decided(.none, deadline: nil)
        }
        guard firstUnspentOccurrence <= now else {
            return decided(.none, deadline: firstUnspentOccurrence)
        }
        let latestDueOccurrence = latestOccurrence(of: schedule, after: spentThrough, notAfter: now, calendar: calendar) ?? firstUnspentOccurrence
        // Always after now: `latestDueOccurrence` is the last one that isn't.
        let occurrenceAfterLatestDue = schedule.nextOccurrence(after: latestDueOccurrence, intervalAnchor: latestDueOccurrence, calendar: calendar)
        // Strictly before the window's end, so the deadline that ends a wait is always
        // after now.
        let catchUpWindowEnd = latestDueOccurrence.addingTimeInterval(schedule.catchUpWindow)

        guard now < catchUpWindowEnd else {
            return decided(.consume(through: latestDueOccurrence, because: .missed), deadline: occurrenceAfterLatestDue)
        }
        if RoutineRunHistory.hasUnfinishedRun(ofRoutine: routineID, in: jobRecords) {
            return decided(.consume(through: latestDueOccurrence, because: .skippedWhileRunUnfinished), deadline: occurrenceAfterLatestDue)
        }
        guard conditions.isSystemAwake else {
            return decided(.waitForSystemWake(occurrence: latestDueOccurrence), deadline: catchUpWindowEnd)
        }
        guard conditions.isNetworkAvailable else {
            return decided(.waitForNetwork(occurrence: latestDueOccurrence), deadline: catchUpWindowEnd)
        }
        return decided(.start(occurrence: latestDueOccurrence), deadline: occurrenceAfterLatestDue)
    }

    // Every occurrence up to this is spent: `consumedThrough` or the latest occurrence a
    // run was started for, whichever is later. A run's occurrence after now (recorded
    // while the clock was set ahead) is left out, so once the clock is put back it can't
    // hold the routine off until that date; the `clockMovedBack` correction covers the
    // time up to now instead.
    static func spentThrough(of routineRecord: RoutineRecord, jobRecords: [JobRecord], now: Date) -> Date {
        let latestPastRunOccurrence = RoutineRunHistory.runsNewestFirst(ofRoutine: routineRecord.id, in: jobRecords)
            .compactMap(\.routineRun?.occurrence)
            .filter { $0 <= now }
            .max()
        guard let latestPastRunOccurrence else {
            return routineRecord.consumedThrough
        }
        return max(routineRecord.consumedThrough, latestPastRunOccurrence)
    }

    // The last occurrence after `spentThrough` and no later than `now`, or nil if there
    // is none. Starts the search a bounded time before now (`searchStartBound`) rather
    // than at `spentThrough`, which may be weeks back.
    private static func latestOccurrence(
        of schedule: RoutineSchedule,
        after spentThrough: Date,
        notAfter now: Date,
        calendar: Calendar
    ) -> Date? {
        let searchStart = max(spentThrough, searchStartBound(of: schedule, before: now, calendar: calendar))
        var latestOccurrence: Date?
        var candidateOccurrence = schedule.nextOccurrence(after: searchStart, intervalAnchor: spentThrough, calendar: calendar)
        while let occurrence = candidateOccurrence, occurrence <= now {
            latestOccurrence = occurrence
            candidateOccurrence = schedule.nextOccurrence(after: occurrence, intervalAnchor: spentThrough, calendar: calendar)
        }
        return latestOccurrence
    }

    // A time at least one gap between occurrences before `now`, so an occurrence due by
    // now is found after it. Every N hours: one interval (its grid comes from the anchor,
    // so the search start needn't be on it).
    private static func searchStartBound(of schedule: RoutineSchedule, before now: Date, calendar: Calendar) -> Date {
        switch schedule {
        case .everyHours(let hourInterval):
            return now.addingTimeInterval(-hourInterval.timeInterval)
        case .daily, .weekdays:
            return calendar.date(byAdding: .day, value: -daysSearchedBackForLatestDueOccurrence, to: now) ?? .distantPast
        }
    }
}

extension RoutineRunPlan {
    // Nothing to carry out and no timer to arm: routines are off.
    static let nothingArmed = RoutineRunPlan(decisions: [], nextDeadline: nil)
}

// MARK: Starting runs

public enum RoutineRunStartOutcome: Hashable, Sendable {
    case started(JobID)
    case refused(RoutineRunRefusal)
}

// Why `JobCenter` didn't start a routine's run.
public enum RoutineRunRefusal: Error, Hashable, Sendable, CustomStringConvertible {
    case jobsUnavailable(JobsUnavailableReason)
    // routines.json couldn't be read or saved, so routines are off until the next launch.
    case routinesOff(RoutineStoreError)
    case unknownRoutine(RoutineID)
    // Run now on a routine the user hasn't turned on yet: a routine the chat agent
    // created may have been asked for by a page it read, so it never runs until then.
    case awaitingTurnOn
    // Run now while one of the routine's runs is still queued, working or waiting on the
    // user, the same rule that skips a scheduled occurrence.
    case runStillUnfinished
    // Another call is starting a run of this routine right now.
    case runAlreadyBeingStarted
    // The planner, re-run inside the center, no longer starts this occurrence: it ran
    // already, was spent, or the routine changed.
    case occurrenceNotDue(Date)
    // The routine was paused, deleted, or its brief, schedule or level changed while the
    // run was being started, so the run it was started for isn't the one now wanted.
    case routineChangedWhileStarting
    case couldNotCreateJob(detail: String)

    public var description: String {
        switch self {
        case .jobsUnavailable(let reason):
            return reason.description
        case .routinesOff(let storeError):
            return "Routines are off: \(storeError.description)"
        case .unknownRoutine(let routineID):
            return "There is no routine \(routineID.shortID)"
        case .awaitingTurnOn:
            return "The routine hasn't been turned on"
        case .runStillUnfinished:
            return "The routine's last run hasn't finished"
        case .runAlreadyBeingStarted:
            return "A run of the routine is already starting"
        case .occurrenceNotDue(let occurrence):
            return "The run for \(occurrence) isn't due"
        case .routineChangedWhileStarting:
            return "The routine changed while its run was starting"
        case .couldNotCreateJob(let detail):
            return "The routine's run couldn't be created: \(detail)"
        }
    }
}

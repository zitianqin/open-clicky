import Foundation
import Testing
@testable import OpenClickyCore

// The planner as a table: (routine, its runs, now, calendar, the Mac's state) → what to do
// and when to plan again. Every case uses a fixed calendar and time zone.
struct RoutineRunPlannerTests {
    private let routineID = RoutineID(uuid: UUID())
    private let awakeAndOnline = RoutineRunConditions(isSystemAwake: true, isNetworkAvailable: true)

    private func calendar(timeZoneIdentifier: String) throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: timeZoneIdentifier))
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    private func date(_ iso8601Text: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: iso8601Text))
    }

    private func dailyAtEight() throws -> RoutineSchedule {
        .daily(at: try #require(RoutineTimeOfDay(hour: 8, minute: 0)))
    }

    private func routine(
        _ schedule: RoutineSchedule,
        consumedThrough: Date,
        activation: RoutineActivation = .enabled,
        failureStreakResetAt: Date? = nil,
        id otherRoutineID: RoutineID? = nil
    ) -> RoutineRecord {
        var routineRecord = RoutineRecord(
            id: otherRoutineID ?? routineID,
            title: "Briefing",
            brief: "brief",
            schedule: schedule,
            autonomyLevel: .denyAndCarryOn,
            activation: activation,
            createdAt: consumedThrough
        )
        routineRecord.failureStreakResetAt = failureStreakResetAt ?? .distantPast
        return routineRecord
    }

    private enum RunEnding {
        case stillRunning
        case completed
        case failed
        case cancelled
        case interrupted
    }

    // A run of the routine for `occurrence`, created at `createdAt` and whose brief turn
    // ended at `finishedAt` (`createdAt` when not given).
    private func run(occurrence: Date?, createdAt: Date, finishedAt: Date? = nil, spannedSleep: Bool = false, ending: RunEnding) throws -> JobRecord {
        var jobRecord = JobRecord(
            id: JobID(uuid: UUID()),
            title: "Briefing",
            brief: "brief",
            agentKind: .claudeCode,
            modelIdentifier: "",
            autonomyLevel: .denyAndCarryOn,
            createdAt: createdAt,
            routineRun: JobRoutineRun(routineID: routineID, occurrence: occurrence)
        )
        try jobRecord.applyLifecycleEvent(.slotGranted, at: createdAt)
        try jobRecord.applyLifecycleEvent(.sessionStarted, at: createdAt)
        if spannedSleep {
            jobRecord.markBriefTurnAsSpanningSleep()
        }
        let endDate = finishedAt ?? createdAt
        switch ending {
        case .stillRunning:
            break
        case .completed:
            try jobRecord.applyLifecycleEvent(.turnFinished(.completed), at: endDate)
        case .failed:
            try jobRecord.applyLifecycleEvent(.turnFinished(.failed(reason: .processExitedUnexpectedly(detail: "exit 1"))), at: endDate)
        case .cancelled:
            try jobRecord.applyLifecycleEvent(.cancelRequested, at: endDate)
            try jobRecord.applyLifecycleEvent(.turnFinished(.cancelled), at: endDate)
        case .interrupted:
            try jobRecord.applyLifecycleEvent(.turnFinished(.interrupted(reason: .appStoppedWhileAgentWasWorking)), at: endDate)
        }
        return jobRecord
    }

    private func decide(
        _ routineRecord: RoutineRecord,
        runs: [JobRecord] = [],
        now: Date,
        calendar: Calendar,
        conditions: RoutineRunConditions? = nil
    ) -> RoutineRunDecision {
        RoutineRunPlanner.decision(for: routineRecord, jobRecords: runs, now: now, calendar: calendar, conditions: conditions ?? awakeAndOnline)
    }

    // MARK: Due, caught up or missed

    @Test func aDueOccurrenceRunsOnceAndALateOneOnlyWithinHalfTheInterval() throws {
        let sydney = try calendar(timeZoneIdentifier: "Australia/Sydney")
        let schedule = try dailyAtEight()
        let yesterdaysRun = try run(occurrence: try date("2026-12-09T08:00:00+11:00"), createdAt: try date("2026-12-09T08:00:00+11:00"), ending: .completed)
        let briefing = routine(schedule, consumedThrough: try date("2026-12-01T07:00:00+11:00"))
        let todayAtEight = try date("2026-12-10T08:00:00+11:00")
        let tomorrowAtEight = try date("2026-12-11T08:00:00+11:00")

        struct Case {
            let name: String
            let now: String
            let expectedAction: RoutineRunAction
            let expectedDeadline: String?
        }
        let cases = [
            Case(name: "before it's due", now: "2026-12-10T07:59:00+11:00", expectedAction: .none, expectedDeadline: "2026-12-10T08:00:00+11:00"),
            Case(name: "on time", now: "2026-12-10T08:00:00+11:00", expectedAction: .start(occurrence: todayAtEight), expectedDeadline: "2026-12-11T08:00:00+11:00"),
            Case(name: "caught up at 9:30", now: "2026-12-10T09:30:00+11:00", expectedAction: .start(occurrence: todayAtEight), expectedDeadline: "2026-12-11T08:00:00+11:00"),
            Case(name: "a second before the window closes", now: "2026-12-10T19:59:59+11:00", expectedAction: .start(occurrence: todayAtEight), expectedDeadline: "2026-12-11T08:00:00+11:00"),
            Case(name: "missed as the window closes", now: "2026-12-10T20:00:00+11:00", expectedAction: .consume(through: todayAtEight, because: .missed), expectedDeadline: "2026-12-11T08:00:00+11:00"),
            Case(name: "missed at 23:00", now: "2026-12-10T23:00:00+11:00", expectedAction: .consume(through: todayAtEight, because: .missed), expectedDeadline: "2026-12-11T08:00:00+11:00"),
        ]
        for testCase in cases {
            let decision = decide(briefing, runs: [yesterdaysRun], now: try date(testCase.now), calendar: sydney)
            #expect(decision.action == testCase.expectedAction, "\(testCase.name)")
            #expect(decision.deadline == (try testCase.expectedDeadline.map(date)), "\(testCase.name)")
        }
        // Once today's run exists, today is spent.
        let todaysRun = try run(occurrence: todayAtEight, createdAt: todayAtEight, ending: .completed)
        let afterTodaysRun = decide(briefing, runs: [yesterdaysRun, todaysRun], now: try date("2026-12-10T09:30:00+11:00"), calendar: sydney)
        #expect(afterTodaysRun.action == .none)
        #expect(afterTodaysRun.deadline == tomorrowAtEight)
    }

    // A Mac asleep or OpenClicky quit across several occurrences gets at most one run, for
    // the latest, and only within its window.
    @Test func aBacklogOfOccurrencesGivesAtMostOneRun() throws {
        let sydney = try calendar(timeZoneIdentifier: "Australia/Sydney")
        let quitAWeekAgo = routine(try dailyAtEight(), consumedThrough: try date("2026-12-03T09:00:00+11:00"))
        let todayAtEight = try date("2026-12-10T08:00:00+11:00")
        #expect(decide(quitAWeekAgo, now: try date("2026-12-10T09:00:00+11:00"), calendar: sydney).action == .start(occurrence: todayAtEight))
        #expect(decide(quitAWeekAgo, now: try date("2026-12-10T21:00:00+11:00"), calendar: sydney).action == .consume(through: todayAtEight, because: .missed))

        // Asleep from 1:00 across three 3-hourly occurrences (3:00, 6:00, 9:00), woken at 9:20.
        let everyThreeHours = RoutineSchedule.everyHours(try #require(RoutineHourInterval(hours: 3)))
        let asleepSinceMidnight = routine(everyThreeHours, consumedThrough: try date("2026-12-10T00:00:00+11:00"))
        let wokenUp = decide(asleepSinceMidnight, now: try date("2026-12-10T09:20:00+11:00"), calendar: sydney)
        #expect(wokenUp.action == .start(occurrence: try date("2026-12-10T09:00:00+11:00")))
        #expect(wokenUp.deadline == (try date("2026-12-10T12:00:00+11:00")))
        // Half of three hours later, 9:00 is missed and noon is next.
        let wokenUpLate = decide(asleepSinceMidnight, now: try date("2026-12-10T10:30:00+11:00"), calendar: sydney)
        #expect(wokenUpLate.action == .consume(through: try date("2026-12-10T09:00:00+11:00"), because: .missed))
        #expect(wokenUpLate.deadline == (try date("2026-12-10T12:00:00+11:00")))
    }

    // Weekdays share the 12-hour window, and the weekend has no occurrences.
    @Test func weekdaysCatchUpWithinTwelveHours() throws {
        let sydney = try calendar(timeZoneIdentifier: "Australia/Sydney")
        let weekdays = RoutineSchedule.weekdays(at: try #require(RoutineTimeOfDay(hour: 8, minute: 0)))
        // Friday 11 December 2026 at 8:00 ran.
        let fridaysRun = try run(occurrence: try date("2026-12-11T08:00:00+11:00"), createdAt: try date("2026-12-11T08:00:00+11:00"), ending: .completed)
        let briefing = routine(weekdays, consumedThrough: try date("2026-12-01T00:00:00+11:00"))
        let saturday = decide(briefing, runs: [fridaysRun], now: try date("2026-12-12T09:00:00+11:00"), calendar: sydney)
        #expect(saturday.action == .none)
        #expect(saturday.deadline == (try date("2026-12-14T08:00:00+11:00")))
        let mondayEvening = decide(briefing, runs: [fridaysRun], now: try date("2026-12-14T20:30:00+11:00"), calendar: sydney)
        #expect(mondayEvening.action == .consume(through: try date("2026-12-14T08:00:00+11:00"), because: .missed))
    }

    // MARK: Overlap, sleep and network

    @Test func anOccurrenceWhileARunIsUnfinishedIsSkippedNotStacked() throws {
        let sydney = try calendar(timeZoneIdentifier: "Australia/Sydney")
        let stillWorking = try run(occurrence: try date("2026-12-09T08:00:00+11:00"), createdAt: try date("2026-12-09T08:00:00+11:00"), ending: .stillRunning)
        let briefing = routine(try dailyAtEight(), consumedThrough: try date("2026-12-01T00:00:00+11:00"))
        let decision = decide(briefing, runs: [stillWorking], now: try date("2026-12-10T08:00:00+11:00"), calendar: sydney)
        #expect(decision.action == .consume(through: try date("2026-12-10T08:00:00+11:00"), because: .skippedWhileRunUnfinished))
        #expect(decision.deadline == (try date("2026-12-11T08:00:00+11:00")))
        // A Run now run counts as well: it has no occurrence, but it's unfinished.
        let runNowWorking = try run(occurrence: nil, createdAt: try date("2026-12-10T07:30:00+11:00"), ending: .stillRunning)
        #expect(decide(briefing, runs: [runNowWorking], now: try date("2026-12-10T08:00:00+11:00"), calendar: sydney).action
            == .consume(through: try date("2026-12-10T08:00:00+11:00"), because: .skippedWhileRunUnfinished))
    }

    // Asleep or offline, a due run waits until its window closes, then is missed.
    @Test func aDueRunWaitsForWakeAndNetworkWithinItsWindow() throws {
        let sydney = try calendar(timeZoneIdentifier: "Australia/Sydney")
        let briefing = routine(try dailyAtEight(), consumedThrough: try date("2026-12-09T09:00:00+11:00"))
        let todayAtEight = try date("2026-12-10T08:00:00+11:00")
        let windowEnd = try date("2026-12-10T20:00:00+11:00")
        let asleep = RoutineRunConditions(isSystemAwake: false, isNetworkAvailable: true)
        let offline = RoutineRunConditions(isSystemAwake: true, isNetworkAvailable: false)

        let whileAsleep = decide(briefing, now: try date("2026-12-10T08:00:00+11:00"), calendar: sydney, conditions: asleep)
        #expect(whileAsleep.action == .waitForSystemWake(occurrence: todayAtEight))
        #expect(whileAsleep.deadline == windowEnd)
        let whileOffline = decide(briefing, now: try date("2026-12-10T08:05:00+11:00"), calendar: sydney, conditions: offline)
        #expect(whileOffline.action == .waitForNetwork(occurrence: todayAtEight))
        #expect(whileOffline.deadline == windowEnd)
        #expect(decide(briefing, now: try date("2026-12-10T10:00:00+11:00"), calendar: sydney).action == .start(occurrence: todayAtEight))
        #expect(decide(briefing, now: windowEnd, calendar: sydney, conditions: offline).action == .consume(through: todayAtEight, because: .missed))
    }

    // MARK: Failure streak

    @Test func threeFailedBriefsInARowPauseTheRoutine() throws {
        let sydney = try calendar(timeZoneIdentifier: "Australia/Sydney")
        let now = try date("2026-12-10T08:00:00+11:00")
        func runOnDay(_ day: Int, _ ending: RunEnding, spannedSleep: Bool = false) throws -> JobRecord {
            let runDate = try date(String(format: "2026-12-%02dT08:00:00+11:00", day))
            return try run(occurrence: runDate, createdAt: runDate, spannedSleep: spannedSleep, ending: ending)
        }
        let briefing = routine(try dailyAtEight(), consumedThrough: try date("2026-12-01T00:00:00+11:00"))

        struct Case {
            let name: String
            let runs: [JobRecord]
            let routine: RoutineRecord
            let expectedAction: RoutineRunAction
        }
        let cases = [
            Case(name: "three failures pause", runs: [try runOnDay(7, .failed), try runOnDay(8, .failed), try runOnDay(9, .failed)], routine: briefing, expectedAction: .pause(consecutiveFailedRunCount: 3, failureStreakResetAt: .distantPast)),
            Case(name: "two failures don't", runs: [try runOnDay(8, .failed), try runOnDay(9, .failed)], routine: briefing, expectedAction: .start(occurrence: now)),
            Case(name: "a success resets", runs: [try runOnDay(6, .failed), try runOnDay(7, .failed), try runOnDay(8, .completed), try runOnDay(9, .failed)], routine: briefing, expectedAction: .start(occurrence: now)),
            Case(name: "cancelled and interrupted don't count", runs: [try runOnDay(6, .failed), try runOnDay(7, .cancelled), try runOnDay(8, .interrupted), try runOnDay(9, .failed)], routine: briefing, expectedAction: .start(occurrence: now)),
            Case(
                name: "turning on resets the streak",
                runs: [try runOnDay(7, .failed), try runOnDay(8, .failed), try runOnDay(9, .failed)],
                routine: routine(try dailyAtEight(), consumedThrough: try date("2026-12-01T00:00:00+11:00"), failureStreakResetAt: try date("2026-12-08T00:00:00+11:00")),
                expectedAction: .start(occurrence: now)
            ),
            Case(
                name: "a failure whose turn spanned a sleep counts as interrupted",
                runs: [try runOnDay(7, .failed, spannedSleep: true), try runOnDay(8, .failed), try runOnDay(9, .failed)],
                routine: briefing,
                expectedAction: .start(occurrence: now)
            ),
        ]
        for testCase in cases {
            let decision = decide(testCase.routine, runs: testCase.runs, now: now, calendar: sydney)
            #expect(decision.action == testCase.expectedAction, "\(testCase.name)")
        }
        let paused = routine(try dailyAtEight(), consumedThrough: try date("2026-12-01T00:00:00+11:00"), activation: .paused(reason: .afterConsecutiveFailedRuns(count: 3)))
        #expect(decide(paused, now: now, calendar: sydney) == RoutineRunDecision(routineID: routineID, action: .none, deadline: nil))
    }

    // MARK: Clocks and time zones

    // Spring forward: 2:30 doesn't exist, so it runs once at 3:00. Fall back: 1:30 happens
    // twice and runs only at the first.
    @Test func daylightSavingRunsEachDayOnce() throws {
        let newYork = try calendar(timeZoneIdentifier: "America/New_York")
        let halfPastTwo = RoutineSchedule.daily(at: try #require(RoutineTimeOfDay(hour: 2, minute: 30)))
        let springForward = routine(halfPastTwo, consumedThrough: try date("2026-03-07T12:00:00-05:00"))
        let gapEnd = try date("2026-03-08T03:00:00-04:00")
        #expect(decide(springForward, now: gapEnd, calendar: newYork).action == .start(occurrence: gapEnd))

        let halfPastOne = RoutineSchedule.daily(at: try #require(RoutineTimeOfDay(hour: 1, minute: 30)))
        let fallBack = routine(halfPastOne, consumedThrough: try date("2026-10-31T12:00:00-04:00"))
        let firstHalfPastOne = try date("2026-11-01T01:30:00-04:00")
        #expect(decide(fallBack, now: firstHalfPastOne, calendar: newYork).action == .start(occurrence: firstHalfPastOne))
        let firstRun = try run(occurrence: firstHalfPastOne, createdAt: firstHalfPastOne, ending: .completed)
        let secondHalfPastOne = try date("2026-11-01T01:30:00-05:00")
        let atTheSecond = decide(fallBack, runs: [firstRun], now: secondHalfPastOne, calendar: newYork)
        #expect(atTheSecond.action == .none)
        #expect(atTheSecond.deadline == (try date("2026-11-02T01:30:00-05:00")))
    }

    // Flying from Tokyo to New York: 8:00 comes again in the new zone, and runs again
    // (accepted: the plan doesn't guess which zone a day belongs to). Flying back east,
    // the next 8:00 is simply the next one.
    @Test func aTimeZoneChangeCanRunTheSameDateTwice() throws {
        let tokyo = try calendar(timeZoneIdentifier: "Asia/Tokyo")
        let newYork = try calendar(timeZoneIdentifier: "America/New_York")
        let briefing = routine(try dailyAtEight(), consumedThrough: try date("2026-12-01T00:00:00+09:00"))
        let tokyoEight = try date("2026-12-10T08:00:00+09:00")
        #expect(decide(briefing, now: tokyoEight, calendar: tokyo).action == .start(occurrence: tokyoEight))
        let tokyoRun = try run(occurrence: tokyoEight, createdAt: tokyoEight, ending: .completed)

        let newYorkEightSameDate = try date("2026-12-10T08:00:00-05:00")
        #expect(decide(briefing, runs: [tokyoRun], now: newYorkEightSameDate, calendar: newYork).action == .start(occurrence: newYorkEightSameDate))
        // Before landing, the plan in the new zone points at the New York 8:00.
        let inFlight = decide(briefing, runs: [tokyoRun], now: try date("2026-12-10T06:00:00-05:00"), calendar: newYork)
        #expect(inFlight.action == .none)
        #expect(inFlight.deadline == newYorkEightSameDate)
    }

    // The clock was set years ahead (a run and a skip were recorded then) and put back:
    // the routine is corrected to now, with no catch-up, and runs from the next 8:00, as
    // if the future run weren't there.
    @Test func aClockPutBackAfterAFutureJumpRunsAgainFromNow() throws {
        let sydney = try calendar(timeZoneIdentifier: "Australia/Sydney")
        let futureOccurrence = try date("2030-01-01T08:00:00+11:00")
        let futureRun = try run(occurrence: futureOccurrence, createdAt: futureOccurrence, ending: .completed)
        var briefing = routine(try dailyAtEight(), consumedThrough: futureOccurrence.addingTimeInterval(-86_400))
        let now = try date("2026-12-10T09:00:00+11:00")

        let correction = decide(briefing, runs: [futureRun], now: now, calendar: sydney)
        #expect(correction.action == .consume(through: now, because: .clockMovedBack))
        #expect(correction.deadline == (try date("2026-12-11T08:00:00+11:00")))

        briefing.spendOccurrences(through: now, because: .clockMovedBack)
        #expect(briefing.consumedThrough == now)
        #expect(decide(briefing, runs: [futureRun], now: now, calendar: sydney).action == .none)
        let tomorrowAtEight = try date("2026-12-11T08:00:00+11:00")
        #expect(decide(briefing, runs: [futureRun], now: tomorrowAtEight.addingTimeInterval(1), calendar: sydney).action == .start(occurrence: tomorrowAtEight))
    }

    // MARK: The whole plan and its record changes

    @Test func thePlanArmsTheEarliestDeadlineAndNothingWithoutJobs() throws {
        let sydney = try calendar(timeZoneIdentifier: "Australia/Sydney")
        let now = try date("2026-12-10T07:00:00+11:00")
        let atEight = routine(try dailyAtEight(), consumedThrough: try date("2026-12-09T09:00:00+11:00"))
        let hourly = routine(.everyHours(try #require(RoutineHourInterval(hours: 1))), consumedThrough: try date("2026-12-10T06:40:00+11:00"), id: RoutineID(uuid: UUID()))
        let awaiting = routine(try dailyAtEight(), consumedThrough: now, activation: .awaitingConfirmation, id: RoutineID(uuid: UUID()))

        let plan = RoutineRunPlanner.plan(routines: [atEight, hourly, awaiting], jobRecords: [], now: now, calendar: sydney, conditions: awakeAndOnline, areJobsAvailable: true)
        #expect(plan.decisions.map(\.routineID) == [atEight.id, hourly.id, awaiting.id])
        #expect(plan.nextDeadline == (try date("2026-12-10T07:40:00+11:00")))
        #expect(plan.decisions.last?.deadline == nil)

        let withoutJobs = RoutineRunPlanner.plan(routines: [atEight, hourly], jobRecords: [], now: now, calendar: sydney, conditions: awakeAndOnline, areJobsAvailable: false)
        #expect(withoutJobs == RoutineRunPlan(decisions: [], nextDeadline: nil))
    }

    // Decisions are saved onto the record as it is when saved, so a stale plan can't undo
    // what the user just did.
    @Test func savingADecisionNeverUndoesAUsersChange() throws {
        let editDate = try date("2026-12-10T09:00:00+11:00")
        var briefing = routine(try dailyAtEight(), consumedThrough: try date("2026-12-01T00:00:00+11:00"))
        briefing.edit(title: "Briefing", brief: "new brief", schedule: try dailyAtEight(), autonomyLevel: .askEachTime, spendLimitPerTurnUSD: nil, at: editDate)
        #expect(briefing.consumedThrough == editDate)
        briefing.spendOccurrences(through: try date("2026-12-10T08:00:00+11:00"), because: .missed)
        #expect(briefing.consumedThrough == editDate)

        let streakResetWhenPlanned = briefing.failureStreakResetAt
        briefing.activation = .paused(reason: .byUser)
        briefing.pauseAfterConsecutiveFailedRuns(count: 3, failureStreakResetAtWhenPlanned: streakResetWhenPlanned)
        #expect(briefing.activation == .paused(reason: .byUser))

        // Turned back on after the plan counted the streak: the stale pause is dropped.
        let turnOnDate = try date("2026-12-10T10:00:00+11:00")
        briefing.turnOn(at: turnOnDate)
        #expect(briefing.activation == .enabled)
        #expect(briefing.consumedThrough == turnOnDate)
        #expect(briefing.failureStreakResetAt == turnOnDate)
        briefing.pauseAfterConsecutiveFailedRuns(count: 3, failureStreakResetAtWhenPlanned: streakResetWhenPlanned)
        #expect(briefing.activation == .enabled)
        briefing.pauseAfterConsecutiveFailedRuns(count: 3, failureStreakResetAtWhenPlanned: turnOnDate)
        #expect(briefing.activation == .paused(reason: .afterConsecutiveFailedRuns(count: 3)))
    }
}

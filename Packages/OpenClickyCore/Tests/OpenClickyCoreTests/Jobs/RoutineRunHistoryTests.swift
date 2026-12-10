import Foundation
import Testing
@testable import OpenClickyCore

struct RoutineRunHistoryTests {
    private let firstCreationDate = Date(timeIntervalSince1970: 1_800_000_000)
    private let routineID = RoutineID(uuid: UUID())

    private enum RunEnding {
        case stillRunning
        case waitingOnTheUser
        case interrupted
        case completed
        case failedResumably
        case failedForGood
        case cancelled
    }

    // A job started by `routineID` (or the user's own job, when `isUsersOwnJob`), created
    // `minutesAfterFirst` minutes after the first, ending as given.
    private func makeRun(
        minutesAfterFirst: Int,
        ending: RunEnding,
        occurrence: Date? = nil,
        routineID runRoutineID: RoutineID? = nil,
        isUsersOwnJob: Bool = false
    ) throws -> JobRecord {
        let createdAt = firstCreationDate.addingTimeInterval(TimeInterval(minutesAfterFirst) * 60)
        var jobRecord = JobRecord(
            id: JobID(uuid: UUID()),
            title: "Run \(minutesAfterFirst)",
            brief: "brief",
            agentKind: .claudeCode,
            modelIdentifier: "",
            autonomyLevel: .denyAndCarryOn,
            createdAt: createdAt,
            routineRun: isUsersOwnJob ? nil : JobRoutineRun(routineID: runRoutineID ?? routineID, occurrence: occurrence)
        )
        let events: [JobLifecycleEvent]
        switch ending {
        case .stillRunning:
            events = [.slotGranted, .sessionStarted]
        case .waitingOnTheUser:
            let approvalRequest = JobApprovalRequest(
                requestID: "search",
                toolName: "WebSearch",
                displayName: "Web search",
                inputSummary: "weather",
                toolInput: .object(["query": .string("weather")]),
                target: .unspecified
            )
            events = [.slotGranted, .sessionStarted, .approvalRequested(approvalRequest)]
        case .interrupted:
            events = [.slotGranted, .sessionStarted, .turnFinished(.interrupted(reason: .appStoppedWhileAgentWasWorking))]
        case .completed:
            events = [.slotGranted, .sessionStarted, .turnFinished(.completed)]
        case .failedResumably:
            events = [.slotGranted, .turnFinished(.failed(reason: .couldNotStart(detail: "missing")))]
        case .failedForGood:
            events = [.slotGranted, .sessionStarted, .turnFinished(.failed(reason: .workspaceFolderMissing(path: "gone")))]
        case .cancelled:
            events = [.cancelRequested]
        }
        for event in events {
            try jobRecord.applyLifecycleEvent(event, at: createdAt)
        }
        return jobRecord
    }

    private func makeRoutine(failureStreakResetAt: Date? = nil) throws -> RoutineRecord {
        var routineRecord = RoutineRecord(
            id: routineID,
            title: "Briefing",
            brief: "brief",
            schedule: .daily(at: try #require(RoutineTimeOfDay(hour: 8, minute: 0))),
            autonomyLevel: .denyAndCarryOn,
            activation: .enabled,
            createdAt: firstCreationDate.addingTimeInterval(-60)
        )
        if let failureStreakResetAt {
            routineRecord.failureStreakResetAt = failureStreakResetAt
        }
        return routineRecord
    }

    // MARK: The record

    // Records from before routines decode as the user's own jobs, unchanged otherwise.
    @Test func recordsFromBeforeRoutinesStillLoad() throws {
        let runRecord = try makeRun(minutesAfterFirst: 0, ending: .completed, occurrence: firstCreationDate)
        let encodedRecordData = try JSONEncoder().encode(runRecord)
        #expect(try JobStore.decodeRecord(from: encodedRecordData) == runRecord)

        var olderRecordObject = try #require(try JSONSerialization.jsonObject(with: encodedRecordData) as? [String: Any])
        #expect(olderRecordObject.removeValue(forKey: "routineRun") != nil)
        let olderRecord = try JobStore.decodeRecord(from: try JSONSerialization.data(withJSONObject: olderRecordObject))
        #expect(olderRecord.routineRun == nil)
        #expect(olderRecord.id == runRecord.id)
        #expect(olderRecord.lifecycleState == runRecord.lifecycleState)
        #expect(olderRecord.schemaVersion == JobRecord.currentSchemaVersion)
    }

    // A turn that doesn't send the brief (a follow-up, or carrying on after an answered
    // brief) never changes the brief's outcome.
    @Test func laterTurnsDontChangeTheBriefsOutcome() throws {
        var runRecord = try makeRun(minutesAfterFirst: 0, ending: .stillRunning)
        // The model answered the brief, so a Resume carries on rather than resending it.
        runRecord.unansweredTurn = nil
        try runRecord.applyLifecycleEvent(.turnFinished(.failed(reason: .agentReportedError(message: "boom"))), at: firstCreationDate)
        for event in [JobLifecycleEvent.resumeRequested, .slotGranted, .sessionStarted, .turnFinished(.completed)] {
            try runRecord.applyLifecycleEvent(event, at: firstCreationDate)
        }
        #expect(runRecord.lifecycleState == .finished(outcome: .completed))
        #expect(runRecord.routineRun?.briefTurnOutcome == .failed(reason: .agentReportedError(message: "boom")))
    }

    // Regression: a brief interrupted before its answer and resumed is sent again, and the
    // resent brief's failure is what counts, not the interruption.
    @Test func aResentBriefsOutcomeReplacesTheInterruption() throws {
        var runRecord = try makeRun(minutesAfterFirst: 0, ending: .interrupted)
        #expect(runRecord.routineRun?.briefTurnOutcome == .interrupted(reason: .appStoppedWhileAgentWasWorking))
        for event in [JobLifecycleEvent.resumeRequested, .slotGranted, .turnFinished(.failed(reason: .couldNotStart(detail: "missing")))] {
            try runRecord.applyLifecycleEvent(event, at: firstCreationDate)
        }
        #expect(runRecord.routineRun?.briefTurnOutcome == .failed(reason: .couldNotStart(detail: "missing")))
        #expect(RoutineRunHistory.consecutiveFailedRunCount(of: try makeRoutine(), in: [runRecord]) == 1)
    }

    // MARK: Derived values

    @Test func latestRunAndUnfinishedRunsComeFromTheRecords() throws {
        let olderRun = try makeRun(minutesAfterFirst: 0, ending: .stillRunning, occurrence: firstCreationDate)
        let newerRun = try makeRun(minutesAfterFirst: 60, ending: .completed)
        let otherRoutinesRun = try makeRun(minutesAfterFirst: 90, ending: .stillRunning, routineID: RoutineID(uuid: UUID()))
        let usersOwnJob = try makeRun(minutesAfterFirst: 120, ending: .stillRunning, isUsersOwnJob: true)
        // The older run listed first, as the store's changed-most-recently order can.
        let jobRecords = [olderRun, usersOwnJob, newerRun, otherRoutinesRun]

        #expect(RoutineRunHistory.latestRun(ofRoutine: routineID, in: jobRecords)?.id == newerRun.id)
        // Any run still working counts, not only the latest.
        #expect(RoutineRunHistory.hasUnfinishedRun(ofRoutine: routineID, in: jobRecords))
        #expect(!RoutineRunHistory.hasUnfinishedRun(ofRoutine: routineID, in: [newerRun, otherRoutinesRun, usersOwnJob]))
        // Run now's run has no occurrence, so the older scheduled one is still the latest.
        #expect(RoutineRunHistory.latestRunOccurrence(ofRoutine: routineID, in: jobRecords) == firstCreationDate)
        #expect(RoutineRunHistory.latestRun(ofRoutine: RoutineID(uuid: UUID()), in: jobRecords) == nil)
    }

    @Test func theFailureStreakCountsFirstTurnFailuresSinceTheLastSuccess() throws {
        let routineRecord = try makeRoutine()
        let jobRecords = [
            try makeRun(minutesAfterFirst: 0, ending: .failedResumably),
            try makeRun(minutesAfterFirst: 1, ending: .completed),
            try makeRun(minutesAfterFirst: 2, ending: .failedResumably),
            // Cancelled and still-running runs neither add nor end the streak.
            try makeRun(minutesAfterFirst: 3, ending: .cancelled),
            try makeRun(minutesAfterFirst: 4, ending: .failedForGood),
            try makeRun(minutesAfterFirst: 5, ending: .stillRunning),
            try makeRun(minutesAfterFirst: 6, ending: .failedResumably, routineID: RoutineID(uuid: UUID())),
        ]
        #expect(RoutineRunHistory.consecutiveFailedRunCount(of: routineRecord, in: jobRecords) == 2)

        // Turning the routine back on resets the streak: earlier failures no longer count.
        let resetRoutineRecord = try makeRoutine(failureStreakResetAt: firstCreationDate.addingTimeInterval(4 * 60))
        #expect(RoutineRunHistory.consecutiveFailedRunCount(of: resetRoutineRecord, in: jobRecords) == 1)
        #expect(RoutineRunHistory.consecutiveFailedRunCount(of: routineRecord, in: []) == 0)
    }

    // MARK: Lists

    @Test func listsKeepOnlyTheLatestRunOfEachRoutine() throws {
        let olderRun = try makeRun(minutesAfterFirst: 0, ending: .completed)
        let newerRun = try makeRun(minutesAfterFirst: 60, ending: .completed)
        let usersOwnJob = try makeRun(minutesAfterFirst: 30, ending: .completed, isUsersOwnJob: true)
        let otherRoutinesRun = try makeRun(minutesAfterFirst: 10, ending: .completed, routineID: RoutineID(uuid: UUID()))
        // The given order is kept: the older run first, as after dismissing its card.
        let keptRecords = RoutineRunHistory.keepingOnlyLatestRunPerRoutine([olderRun, usersOwnJob, otherRoutinesRun, newerRun])
        #expect(keptRecords.map(\.id) == [usersOwnJob.id, otherRoutinesRun.id, newerRun.id])
    }

    // An older run still waiting on the user stays listed next to a newer finished one,
    // and its id is offered for continue and cancel.
    @Test func olderUnfinishedRunsStayListed() throws {
        let olderWaitingRun = try makeRun(minutesAfterFirst: 0, ending: .waitingOnTheUser)
        let newerFinishedRun = try makeRun(minutesAfterFirst: 60, ending: .completed)
        let olderFinishedRun = try makeRun(minutesAfterFirst: -60, ending: .completed)
        let jobRecords = [newerFinishedRun, olderWaitingRun, olderFinishedRun]
        #expect(RoutineRunHistory.keepingOnlyLatestRunPerRoutine(jobRecords).map(\.id) == [newerFinishedRun.id, olderWaitingRun.id])
        let recallBlock = try JobRecallBlock(jobRecordsMostRecentFirst: jobRecords, newJobAutonomyLevel: .askEachTime)
        #expect(recallBlock.jobShortIDs == [newerFinishedRun.id.shortID, olderWaitingRun.id.shortID])
    }

    // A routine that runs every hour can't push the user's own jobs out of the chat's
    // recall, and its short ids aren't offered for continue or cancel.
    @Test func theRecallBlockQuotesOnlyTheLatestRunOfEachRoutine() throws {
        let routineRunsMostRecentFirst = try (0..<6).reversed().map { runIndex in
            try makeRun(minutesAfterFirst: runIndex, ending: .completed)
        }
        let usersOwnJob = try makeRun(minutesAfterFirst: -10, ending: .completed, isUsersOwnJob: true)
        let recallBlock = try JobRecallBlock(jobRecordsMostRecentFirst: routineRunsMostRecentFirst + [usersOwnJob], newJobAutonomyLevel: .askEachTime)
        #expect(recallBlock.jobShortIDs == [routineRunsMostRecentFirst[0].id.shortID, usersOwnJob.id.shortID])
    }

    // MARK: Pruning

    @Test func pruningRemovesOnlyOldFinishedRunsPastTheKeptOnes() throws {
        let keptRunCount = RoutineRunHistory.maximumKeptRunsPerRoutine
        // The newest runs, all completed: always kept.
        let newestRuns = try (0..<keptRunCount).map { runIndex in
            try makeRun(minutesAfterFirst: 1_000 + runIndex, ending: .completed)
        }
        let oldCompletedRun = try makeRun(minutesAfterFirst: 1, ending: .completed)
        let oldestCompletedRun = try makeRun(minutesAfterFirst: 0, ending: .completed)
        let oldFailedForGoodRun = try makeRun(minutesAfterFirst: 2, ending: .failedForGood)
        // Resumable runs whose cards were dismissed are pruned too; an unfinished one never is.
        let oldRunningRun = try makeRun(minutesAfterFirst: 3, ending: .stillRunning)
        var oldResumableFailedRun = try makeRun(minutesAfterFirst: 4, ending: .failedResumably)
        oldResumableFailedRun.isDismissed = true
        var oldCancelledRun = try makeRun(minutesAfterFirst: 5, ending: .cancelled)
        oldCancelledRun.isDismissed = true
        // The user's own jobs are never pruned, however many and however old.
        let usersOwnJobs = try (0..<(keptRunCount + 2)).map { jobIndex in
            try makeRun(minutesAfterFirst: -100 - jobIndex, ending: .completed, isUsersOwnJob: true)
        }
        let jobRecords = newestRuns + [oldCompletedRun, oldestCompletedRun, oldFailedForGoodRun, oldRunningRun, oldResumableFailedRun, oldCancelledRun] + usersOwnJobs

        #expect(RoutineRunHistory.runsToPrune(from: jobRecords) == [
            oldestCompletedRun.id, oldCompletedRun.id, oldFailedForGoodRun.id, oldResumableFailedRun.id, oldCancelledRun.id,
        ])
        #expect(!RoutineRunHistory.runsToPrune(from: jobRecords).contains(oldRunningRun.id))
        #expect(RoutineRunHistory.runsToPrune(from: newestRuns + usersOwnJobs).isEmpty)
    }

    @Test func fifteenDismissedInterruptedRunsLeaveTen() throws {
        let interruptedRuns = try (0..<15).map { runIndex in
            var interruptedRun = try makeRun(minutesAfterFirst: runIndex, ending: .interrupted)
            interruptedRun.isDismissed = true
            return interruptedRun
        }
        let prunedRunIDs = RoutineRunHistory.runsToPrune(from: interruptedRuns)
        #expect(prunedRunIDs == interruptedRuns.prefix(5).map(\.id))
        #expect(interruptedRuns.count - prunedRunIDs.count == RoutineRunHistory.maximumKeptRunsPerRoutine)
    }

    // A card that still offers Resume isn't taken away: an old interrupted run past the
    // kept ones stays until its card is dismissed.
    @Test func aRunWhoseCardOffersResumeIsKeptUntilDismissed() throws {
        let newestRuns = try (1...RoutineRunHistory.maximumKeptRunsPerRoutine).map { runIndex in
            try makeRun(minutesAfterFirst: runIndex, ending: .completed)
        }
        var oldInterruptedRun = try makeRun(minutesAfterFirst: 0, ending: .interrupted)
        #expect(RoutineRunHistory.runsToPrune(from: newestRuns + [oldInterruptedRun]).isEmpty)
        oldInterruptedRun.isDismissed = true
        #expect(RoutineRunHistory.runsToPrune(from: newestRuns + [oldInterruptedRun]) == [oldInterruptedRun.id])
    }

    // The run holding the latest scheduled occurrence records that it's spent, so it stays
    // even when newer Run now runs push it past the kept ones.
    @Test func pruningKeepsTheRunHoldingTheLatestScheduledOccurrence() throws {
        let scheduledRun = try makeRun(minutesAfterFirst: 0, ending: .completed, occurrence: firstCreationDate)
        let olderScheduledRun = try makeRun(minutesAfterFirst: -1, ending: .completed, occurrence: firstCreationDate.addingTimeInterval(-86_400))
        let runNowRuns = try (1...RoutineRunHistory.maximumKeptRunsPerRoutine).map { runIndex in
            try makeRun(minutesAfterFirst: runIndex, ending: .completed)
        }
        #expect(RoutineRunHistory.runsToPrune(from: runNowRuns + [scheduledRun, olderScheduledRun]) == [olderScheduledRun.id])
    }
}

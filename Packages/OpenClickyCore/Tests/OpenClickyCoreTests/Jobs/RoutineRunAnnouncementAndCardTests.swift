import Foundation
import Testing
@testable import OpenClickyCore

// How a routine's runs and pauses reach the user: which changes are announced, the
// card title, and which earlier cards a new run dismisses.
struct RoutineRunAnnouncementAndCardTests {
    private let creationDate = Date(timeIntervalSince1970: 1_800_000_000)
    private let routineID = RoutineID(uuid: UUID())

    private func makeRoutine(title: String = "Morning briefing", activation: RoutineActivation = .enabled) throws -> RoutineRecord {
        RoutineRecord(
            id: routineID,
            title: title,
            brief: "Headlines and weather.",
            schedule: .daily(at: try #require(RoutineTimeOfDay(hour: 8, minute: 0))),
            autonomyLevel: .searchWithoutAsking,
            activation: activation,
            createdAt: creationDate
        )
    }

    private func makeRun(minutesAfterCreation: Int = 0, afterEvents events: [JobLifecycleEvent] = []) throws -> JobRecord {
        let createdAt = creationDate.addingTimeInterval(TimeInterval(minutesAfterCreation) * 60)
        var jobRecord = JobRecord(
            id: JobID(uuid: UUID()),
            title: "Morning briefing",
            brief: "Headlines and weather.",
            agentKind: .claudeCode,
            modelIdentifier: "",
            autonomyLevel: .searchWithoutAsking,
            createdAt: createdAt,
            routineRun: JobRoutineRun(routineID: routineID, occurrence: createdAt)
        )
        for event in events {
            try jobRecord.applyLifecycleEvent(event, at: createdAt)
        }
        return jobRecord
    }

    // Each change of a routine run, as the app sees it after launch recovery.
    private func announcements(forRunAfter events: [JobLifecycleEvent]) throws -> [JobAnnouncement?] {
        var jobRecord = try makeRun()
        var collectedAnnouncements: [JobAnnouncement?] = []
        for event in events {
            let previousJobRecord = jobRecord
            try jobRecord.applyLifecycleEvent(event, at: creationDate)
            collectedAnnouncements.append(JobAnnouncement.forTransition(from: previousJobRecord, to: jobRecord, isLaunchRecoveryOver: true))
        }
        return collectedAnnouncements
    }

    // MARK: Announcements

    // The schedule started it, so no start sound; how it ended is the news, as for any job.
    @Test func aRoutineRunStartsSilentlyAndAnnouncesItsEnding() throws {
        let doneRun = try announcements(forRunAfter: [.slotGranted, .sessionStarted, .turnFinished(.completed)])
        #expect(doneRun[0] == nil)
        #expect(doneRun[1] == nil)
        #expect(doneRun[2]?.kind == .done)
        #expect(doneRun[2]?.spokenLine == "“Morning briefing” is done.")

        let failedRun = try announcements(forRunAfter: [.slotGranted, .sessionStarted, .turnFinished(.failed(reason: .reachedSpendLimit))])
        #expect(failedRun[1] == nil)
        #expect(failedRun[2]?.kind == .failed)
        #expect(failedRun[2]?.spokenLine == "“Morning briefing” stopped: it reached its spending limit.")

        // The user's Resume of a routine run is still the routine's run: no start sound.
        let resumedRun = try announcements(forRunAfter: [
            .slotGranted, .sessionStarted, .turnFinished(.failed(reason: .reachedSpendLimit)),
            .resumeRequested, .slotGranted, .sessionStarted,
        ])
        #expect(resumedRun[5] == nil)
    }

    @Test func aRoutinePausedAfterFailuresIsAnnouncedOnce() throws {
        let enabledRoutine = try makeRoutine()
        var pausedRoutine = enabledRoutine
        pausedRoutine.activation = .paused(reason: .afterConsecutiveFailedRuns(count: 3))

        let pauseAnnouncement = JobAnnouncement.forRoutineTransition(from: enabledRoutine, to: pausedRoutine)
        #expect(pauseAnnouncement == JobAnnouncement(
            kind: .routinePausedAfterFailures,
            subject: .routine(routineID),
            spokenLine: "“Morning briefing” is paused after 3 failed runs.",
            isHeldWhileUserIsAway: true
        ))
        // Saved again while still paused (an edit, say): not news again.
        #expect(JobAnnouncement.forRoutineTransition(from: pausedRoutine, to: pausedRoutine) == nil)
        // Loaded at launch, already paused: the user was told before.
        #expect(JobAnnouncement.forRoutineTransition(from: nil, to: pausedRoutine) == nil)
    }

    @Test func otherRoutineChangesAreNotAnnounced() throws {
        let enabledRoutine = try makeRoutine()
        var pausedByUser = enabledRoutine
        pausedByUser.activation = .paused(reason: .byUser)
        var edited = enabledRoutine
        edited.title = "Evening briefing"

        #expect(JobAnnouncement.forRoutineTransition(from: enabledRoutine, to: pausedByUser) == nil)
        #expect(JobAnnouncement.forRoutineTransition(from: enabledRoutine, to: edited) == nil)
        #expect(JobAnnouncement.forRoutineTransition(from: pausedByUser, to: enabledRoutine) == nil)
        #expect(JobAnnouncement.forRoutineTransition(from: nil, to: try makeRoutine(activation: .awaitingConfirmation)) == nil)
    }

    @Test func aRoutineWithNoTitleLeftIsCalledARoutine() throws {
        let enabledRoutine = try makeRoutine(title: "[POINT:none]")
        var pausedRoutine = enabledRoutine
        pausedRoutine.activation = .paused(reason: .afterConsecutiveFailedRuns(count: 3))
        #expect(JobAnnouncement.forRoutineTransition(from: enabledRoutine, to: pausedRoutine)?.spokenLine == "A routine is paused after 3 failed runs.")
    }

    // The user turned the routine back on, or deleted it, before the pause was said.
    @Test func turningTheRoutineBackOnOrDeletingItWithdrawsTheWaitingPause() throws {
        let enabledRoutine = try makeRoutine()
        var pausedRoutine = enabledRoutine
        pausedRoutine.activation = .paused(reason: .afterConsecutiveFailedRuns(count: 3))
        let pauseAnnouncement = try #require(JobAnnouncement.forRoutineTransition(from: enabledRoutine, to: pausedRoutine))
        let otherJobDone = JobAnnouncement(kind: .done, jobID: JobID(uuid: UUID()), spokenLine: "done")

        var announcementQueue = JobAnnouncementQueue()
        announcementQueue.apply(.routineChanged(pausedRoutine, newAnnouncement: pauseAnnouncement))
        announcementQueue.add(otherJobDone)
        // Still paused (a rename): kept.
        announcementQueue.apply(.routineChanged(pausedRoutine, newAnnouncement: nil))
        #expect(announcementQueue.waitingAnnouncements == [pauseAnnouncement, otherJobDone])

        announcementQueue.apply(.routineChanged(enabledRoutine, newAnnouncement: nil))
        #expect(announcementQueue.waitingAnnouncements == [otherJobDone])

        announcementQueue.apply(.routineChanged(pausedRoutine, newAnnouncement: pauseAnnouncement))
        #expect(announcementQueue.takeNext(at: .now) == otherJobDone)
        _ = announcementQueue.finishPlaying(at: .now)
        #expect(announcementQueue.takeNext(at: .now) == pauseAnnouncement)
        // Deleted while its sound played: no line.
        announcementQueue.apply(.routineRemoved(routineID))
        #expect(announcementQueue.finishPlaying(at: .now) == nil)
    }

    // A MacBook's display sleeps after a couple of idle minutes: a routine's news waits
    // for someone to be there, but the user's own jobs, `awaitingApproval` included, still play.
    @Test func whileNobodyIsThereOnlyRoutineAnnouncementsWait() throws {
        let routineRunDone = try #require(try announcements(forRunAfter: [.slotGranted, .sessionStarted, .turnFinished(.completed)]).last ?? nil)
        #expect(routineRunDone.isHeldWhileUserIsAway)
        let enabledRoutine = try makeRoutine()
        var pausedRoutine = enabledRoutine
        pausedRoutine.activation = .paused(reason: .afterConsecutiveFailedRuns(count: 3))
        let routinePaused = try #require(JobAnnouncement.forRoutineTransition(from: enabledRoutine, to: pausedRoutine))
        var usersJob = JobRecord(id: JobID(uuid: UUID()), title: "Trip plan", brief: "Plan it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: creationDate)
        try usersJob.applyLifecycleEvent(.slotGranted, at: creationDate)
        let previousUsersJob = usersJob
        try usersJob.applyLifecycleEvent(.sessionStarted, at: creationDate)
        let usersJobStarted = try #require(JobAnnouncement.forTransition(from: previousUsersJob, to: usersJob, isLaunchRecoveryOver: true))
        #expect(!usersJobStarted.isHeldWhileUserIsAway)
        let usersJobAwaitingApproval = JobAnnouncement(kind: .awaitingApproval, jobID: JobID(uuid: UUID()), spokenLine: "“Report” is waiting for you.")

        var announcementQueue = JobAnnouncementQueue()
        announcementQueue.add(routineRunDone)
        announcementQueue.add(usersJobStarted)
        announcementQueue.add(routinePaused)
        announcementQueue.add(usersJobAwaitingApproval)

        #expect(announcementQueue.takeNext(at: .now, isUserAway: true) == usersJobStarted)
        _ = announcementQueue.finishPlaying(at: .now)
        #expect(announcementQueue.takeNext(at: .now, isUserAway: true) == usersJobAwaitingApproval)
        _ = announcementQueue.finishPlaying(at: .now)
        #expect(announcementQueue.takeNext(at: .now, isUserAway: true) == nil)
        // Someone is back: the routines' news plays, oldest first.
        #expect(announcementQueue.waitingAnnouncements == [routineRunDone, routinePaused])
        #expect(announcementQueue.takeNext(at: .now) == routineRunDone)
    }

    // MARK: Cards

    @Test func aRoutineRunsCardSaysRoutine() throws {
        #expect(JobCardPresentation(jobRecord: try makeRun()).title == "Routine · Morning briefing")
        let usersOwnJob = JobRecord(id: JobID(uuid: UUID()), title: "Trip plan", brief: "Plan it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: creationDate)
        #expect(JobCardPresentation(jobRecord: usersOwnJob).title == "Trip plan")
    }

    @Test func aNewRunDismissesOnlyItsRoutinesEarlierFinishedCards() throws {
        let finishedRun = try makeRun(minutesAfterCreation: 0, afterEvents: [.slotGranted, .sessionStarted, .turnFinished(.completed)])
        let failedRun = try makeRun(minutesAfterCreation: 1, afterEvents: [.slotGranted, .turnFinished(.failed(reason: .couldNotStart(detail: "missing")))])
        var alreadyDismissedRun = try makeRun(minutesAfterCreation: 2, afterEvents: [.slotGranted, .sessionStarted, .turnFinished(.completed)])
        alreadyDismissedRun.isDismissed = true
        // Can't exist beside a new run by the rules, but must never be hidden if it did.
        let runWaitingOnTheUser = try makeRun(minutesAfterCreation: 3, afterEvents: [.slotGranted, .sessionStarted])
        var otherRoutinesRun = JobRecord(
            id: JobID(uuid: UUID()), title: "Other", brief: "b", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .denyAndCarryOn,
            createdAt: creationDate, routineRun: JobRoutineRun(routineID: RoutineID(uuid: UUID()), occurrence: nil)
        )
        try otherRoutinesRun.applyLifecycleEvent(.cancelRequested, at: creationDate)
        let newRun = try makeRun(minutesAfterCreation: 4)
        let allRecords = [newRun, finishedRun, failedRun, alreadyDismissedRun, runWaitingOnTheUser, otherRoutinesRun]

        let dismissedJobIDs = RoutineRunHistory.earlierRunCardsToDismiss(whenRunStarts: newRun, in: allRecords)
        #expect(Set(dismissedJobIDs) == [finishedRun.id, failedRun.id])

        let usersOwnJob = JobRecord(id: JobID(uuid: UUID()), title: "Trip plan", brief: "Plan it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: creationDate)
        #expect(RoutineRunHistory.earlierRunCardsToDismiss(whenRunStarts: usersOwnJob, in: allRecords + [usersOwnJob]).isEmpty)
    }
}

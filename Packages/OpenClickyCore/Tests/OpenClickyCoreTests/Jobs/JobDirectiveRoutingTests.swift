import Foundation
import Testing
@testable import OpenClickyCore

struct JobDirectiveRoutingTests {
    private let eventDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeRecord(afterEvents events: [JobLifecycleEvent], autonomyLevel: JobAutonomyLevel = .askEachTime, routineRun: JobRoutineRun? = nil) throws -> JobRecord {
        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Report", brief: "Write it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: autonomyLevel, createdAt: eventDate, routineRun: routineRun)
        for event in events {
            try jobRecord.applyLifecycleEvent(event, at: eventDate)
        }
        return jobRecord
    }

    private func route(_ jobDirective: JobDirective, jobRecords: [JobRecord] = [], chatAgentKind: AgentKind = .claudeCode, jobsAvailability: JobsAvailability = .available) -> JobDirectiveRoute {
        JobDirectiveRouting.route(.success(jobDirective), chatAgentKind: chatAgentKind, jobsAvailability: jobsAvailability, jobRecords: jobRecords)
    }

    private static let running: [JobLifecycleEvent] = [.slotGranted, .sessionStarted]
    private static let completed: [JobLifecycleEvent] = running + [.turnFinished(.completed)]

    @Test func startsANewJob() {
        #expect(route(.start(title: "Report", brief: "Write it.")) == .startNew(title: "Report", brief: "Write it."))
    }

    @Test func followUpGoesToAFinishedResumableJobOrAQueuedOne() throws {
        let completedRecord = try makeRecord(afterEvents: Self.completed)
        let queuedRecord = try makeRecord(afterEvents: [])
        let cancelledRecord = try makeRecord(afterEvents: Self.running + [.cancelRequested, .turnFinished(.cancelled)])

        for jobRecord in [completedRecord, queuedRecord, cancelledRecord] {
            #expect(route(.continueJob(jobRecord.id.shortID, followUpText: "Add a summary."), jobRecords: [jobRecord]) == .queueFollowUp(jobRecord.id, followUpText: "Add a summary."))
        }
    }

    @Test func followUpToAJobStillWorkingIsRefused() throws {
        for events in [[.slotGranted], Self.running, Self.running + [.cancelRequested]] as [[JobLifecycleEvent]] {
            let workingRecord = try makeRecord(afterEvents: events)
            #expect(route(.continueJob(workingRecord.id.shortID, followUpText: "More."), jobRecords: [workingRecord]) == .refuse(.jobStillWorking(workingRecord.id.shortID)))
        }
    }

    @Test func followUpToAJobThatCantResumeIsRefused() throws {
        let missingFolderRecord = try makeRecord(afterEvents: Self.running + [.turnFinished(.failed(reason: .workspaceFolderMissing(path: "/gone")))])
        #expect(route(.continueJob(missingFolderRecord.id.shortID, followUpText: "More."), jobRecords: [missingFolderRecord]) == .refuse(.jobCannotBeResumed(missingFolderRecord.id.shortID)))
    }

    // A search-only routine run takes no work from chat in any state, so neither the chat
    // agent nor a page injecting into it can get searches the user never approved.
    @Test func followUpToASearchOnlyRoutineRunIsRefusedInAnyState() throws {
        let routineRun = JobRoutineRun(routineID: RoutineID(uuid: UUID()), occurrence: nil)
        for events in [[], Self.completed] as [[JobLifecycleEvent]] {
            let searchingRecord = try makeRecord(afterEvents: events, autonomyLevel: .searchWithoutAsking, routineRun: routineRun)
            #expect(route(.continueJob(searchingRecord.id.shortID, followUpText: "Also search for this."), jobRecords: [searchingRecord]) == .refuse(.jobTakesNoWorkFromChat(searchingRecord.id.shortID)))
        }
    }

    // Spending past the limit is the user's call, from the card, never the chat's.
    @Test func followUpAfterTheSpendLimitIsRefused() throws {
        let routineRun = JobRoutineRun(routineID: RoutineID(uuid: UUID()), occurrence: nil, spendLimit: JobSpendLimit(maximumUSD: 1))
        let stoppedRecord = try makeRecord(afterEvents: Self.running + [.turnFinished(.failed(reason: .reachedSpendLimit))], autonomyLevel: .denyAndCarryOn, routineRun: routineRun)
        #expect(route(.continueJob(stoppedRecord.id.shortID, followUpText: "Keep going."), jobRecords: [stoppedRecord]) == .refuse(.jobReachedSpendLimit(stoppedRecord.id.shortID)))
    }

    // An agent nobody tracked may still be on the session: only the card, after the
    // user confirms, may resume it. Never voice.
    @Test func followUpNeedingTheUsersConfirmationIsNeverRoutedByVoice() throws {
        let untrackedRecord = try makeRecord(afterEvents: [.slotGranted, .turnFinished(.interrupted(reason: .appStoppedWhileStartingAgent))])
        #expect(route(.continueJob(untrackedRecord.id.shortID, followUpText: "Carry on."), jobRecords: [untrackedRecord]) == .refuse(.jobNeedsUserConfirmationToResume(untrackedRecord.id.shortID)))

        let interruptedRecord = try makeRecord(afterEvents: Self.running + [.turnFinished(.interrupted(reason: .appStoppedWhileAgentWasWorking))])
        #expect(route(.continueJob(interruptedRecord.id.shortID, followUpText: "Carry on."), jobRecords: [interruptedRecord]) == .queueFollowUp(interruptedRecord.id, followUpText: "Carry on."))
    }

    @Test func cancelGoesToAJobNotYetFinished() throws {
        for events in [[], [.slotGranted], Self.running] as [[JobLifecycleEvent]] {
            let jobRecord = try makeRecord(afterEvents: events)
            #expect(route(.cancel(jobRecord.id.shortID), jobRecords: [jobRecord]) == .cancel(jobRecord.id))
        }
        let cancellingRecord = try makeRecord(afterEvents: Self.running + [.cancelRequested])
        #expect(route(.cancel(cancellingRecord.id.shortID), jobRecords: [cancellingRecord]) == .refuse(.jobAlreadyStopping(cancellingRecord.id.shortID)))
        let completedRecord = try makeRecord(afterEvents: Self.completed)
        #expect(route(.cancel(completedRecord.id.shortID), jobRecords: [completedRecord]) == .refuse(.jobAlreadyFinished(completedRecord.id.shortID)))
    }

    @Test func jobDeletedSinceTheRecallBlockIsRefused() {
        let deletedJobShortID = JobID(uuid: UUID()).shortID
        #expect(route(.cancel(deletedJobShortID)) == .refuse(.unknownJob(deletedJobShortID)))
        #expect(route(.continueJob(deletedJobShortID, followUpText: "More.")) == .refuse(.unknownJob(deletedJobShortID)))
    }

    @Test func everyDirectiveIsRefusedWhenJobsAreUnavailable() throws {
        let completedRecord = try makeRecord(afterEvents: Self.completed)
        let unreadableStore = JobsUnavailableReason.couldNotReadJobsFolder(path: "/store", detail: "Permission denied")
        for jobDirective in [JobDirective.start(title: "Report", brief: "Write it."), .continueJob(completedRecord.id.shortID, followUpText: "More."), .cancel(completedRecord.id.shortID)] {
            #expect(route(jobDirective, jobRecords: [completedRecord], jobsAvailability: .unavailable(unreadableStore)) == .refuse(.jobsUnavailable(unreadableStore)))
            #expect(route(jobDirective, jobRecords: [completedRecord], chatAgentKind: .codex) == .refuse(.jobsUnavailableWithThisAgent(.codex)))
        }
        #expect(JobDirectiveRefusal.jobsUnavailable(unreadableStore).spokenLine == "Background jobs are off because OpenClicky couldn't open its jobs folder.")
    }

    @Test func rejectedDirectiveIsRefusedWithItsReason() {
        let route = JobDirectiveRouting.route(.failure(.missingBrief), chatAgentKind: .claudeCode, jobsAvailability: .available, jobRecords: [])
        #expect(route == .refuse(.directiveRejected(.missingBrief)))
        #expect(JobDirectiveRefusal.directiveRejected(.missingBrief).spokenLine == "I couldn't start that job.")
    }
}

import Foundation
import Testing
@testable import OpenClickyCore

struct JobRunQueueTests {
    private func makeJobIDs(_ count: Int) -> [JobID] {
        (0..<count).map { _ in JobID(uuid: UUID()) }
    }

    @Test func startsUpToTheLimitThenFirstComeFirstServed() {
        let jobIDs = makeJobIDs(5)
        var runQueue = JobRunQueue(maximumRunningJobCount: 3)

        let startedJobIDs = jobIDs.flatMap { runQueue.enqueue($0) }

        #expect(startedJobIDs == Array(jobIDs.prefix(3)))
        #expect(runQueue.queuedJobIDs == [jobIDs[3], jobIDs[4]])
        let startedAfterSecondFinished = runQueue.runningJobFinished(jobIDs[1])
        let startedAfterFirstFinished = runQueue.runningJobFinished(jobIDs[0])
        let startedAfterThirdFinished = runQueue.runningJobFinished(jobIDs[2])
        #expect(startedAfterSecondFinished == [jobIDs[3]])
        #expect(startedAfterFirstFinished == [jobIDs[4]])
        #expect(startedAfterThirdFinished.isEmpty)
        #expect(runQueue.runningJobIDs == [jobIDs[3], jobIDs[4]])
    }

    @Test func cancelledQueuedJobNeverStarts() {
        let jobIDs = makeJobIDs(3)
        var runQueue = JobRunQueue(maximumRunningJobCount: 1)
        _ = jobIDs.map { runQueue.enqueue($0) }

        runQueue.removeWaitingJob(jobIDs[1])
        let startedAfterFirstFinished = runQueue.runningJobFinished(jobIDs[0])
        #expect(startedAfterFirstFinished == [jobIDs[2]])
        #expect(runQueue.queuedJobIDs.isEmpty)
    }

    @Test func enqueueingAJobTwiceKeepsOneEntry() {
        let jobIDs = makeJobIDs(2)
        var runQueue = JobRunQueue(maximumRunningJobCount: 1)
        _ = runQueue.enqueue(jobIDs[0])
        _ = runQueue.enqueue(jobIDs[1])

        let startedOnQueuedAgain = runQueue.enqueue(jobIDs[1])
        #expect(startedOnQueuedAgain.isEmpty)
        #expect(runQueue.queuedJobIDs == [jobIDs[1]])
    }

    // A job resumed while its previous run still holds the slot joins the end of the
    // queue when that run finishes, behind jobs that were already waiting.
    @Test func jobQueuedAgainWhileRunningJoinsTheQueueWhenItsRunFinishes() {
        let jobIDs = makeJobIDs(2)
        var runQueue = JobRunQueue(maximumRunningJobCount: 1)
        _ = runQueue.enqueue(jobIDs[0])
        _ = runQueue.enqueue(jobIDs[1])

        let startedOnQueuedAgain = runQueue.enqueue(jobIDs[0])
        #expect(startedOnQueuedAgain.isEmpty)
        #expect(runQueue.runningJobIDs == [jobIDs[0]])
        let startedAfterFirstRunFinished = runQueue.runningJobFinished(jobIDs[0])
        let startedAfterSecondFinished = runQueue.runningJobFinished(jobIDs[1])
        #expect(startedAfterFirstRunFinished == [jobIDs[1]])
        #expect(startedAfterSecondFinished == [jobIDs[0]])
    }

    // Regression: a cancel didn't drop a pending re-queue, so the cancelled job ran again.
    @Test func cancelDropsAJobQueuedAgainWhileRunning() {
        let jobID = JobID(uuid: UUID())
        var runQueue = JobRunQueue(maximumRunningJobCount: 1)
        _ = runQueue.enqueue(jobID)
        _ = runQueue.enqueue(jobID)

        runQueue.removeWaitingJob(jobID)
        let startedAfterRunFinished = runQueue.runningJobFinished(jobID)
        #expect(startedAfterRunFinished.isEmpty)
        #expect(runQueue.runningJobIDs.isEmpty)
    }

    // At quit nothing waiting starts, including a job queued again behind its own run.
    @Test func removingAllWaitingJobsStartsNothingWhenSlotsFree() {
        let jobIDs = makeJobIDs(2)
        var runQueue = JobRunQueue(maximumRunningJobCount: 1)
        _ = runQueue.enqueue(jobIDs[0])
        _ = runQueue.enqueue(jobIDs[1])
        _ = runQueue.enqueue(jobIDs[0])

        runQueue.removeAllWaitingJobs()
        let startedAfterRunFinished = runQueue.runningJobFinished(jobIDs[0])
        #expect(startedAfterRunFinished.isEmpty)
    }

    // At launch the queue is rebuilt from the stored jobs still waiting, oldest first.
    @Test func rebuildsFromQueuedRecordsInTheOrderTheyJoined() throws {
        let launchDate = Date(timeIntervalSince1970: 1_800_000_000)
        let newerQueuedRecord = JobRecord(id: JobID(uuid: UUID()), title: "Newer", brief: "b", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: launchDate)
        let olderQueuedRecord = JobRecord(id: JobID(uuid: UUID()), title: "Older", brief: "b", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: launchDate - 60)
        var resumedRecord = JobRecord(id: JobID(uuid: UUID()), title: "Resumed", brief: "b", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: launchDate - 120)
        var finishedRecord = JobRecord(id: JobID(uuid: UUID()), title: "Finished", brief: "b", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: launchDate - 180)
        for event in [JobLifecycleEvent.slotGranted, .sessionStarted, .turnFinished(.completed)] {
            try resumedRecord.applyLifecycleEvent(event, at: launchDate - 100)
            try finishedRecord.applyLifecycleEvent(event, at: launchDate - 100)
        }
        try resumedRecord.applyLifecycleEvent(.resumeRequested, at: launchDate + 30)

        let queuedJobIDs = JobRunQueue.queuedJobIDsInStartOrder(from: [newerQueuedRecord, finishedRecord, resumedRecord, olderQueuedRecord])

        #expect(queuedJobIDs == [olderQueuedRecord.id, newerQueuedRecord.id, resumedRecord.id])
    }
}

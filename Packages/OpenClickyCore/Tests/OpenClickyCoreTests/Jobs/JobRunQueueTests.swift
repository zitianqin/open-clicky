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

        let wasSecondJobWaiting = runQueue.removeQueuedJob(jobIDs[1])
        let wasRunningJobWaiting = runQueue.removeQueuedJob(jobIDs[0])
        let startedAfterFirstFinished = runQueue.runningJobFinished(jobIDs[0])
        #expect(wasSecondJobWaiting)
        #expect(!wasRunningJobWaiting)
        #expect(startedAfterFirstFinished == [jobIDs[2]])
    }

    @Test func enqueueingAJobTwiceKeepsOneEntry() {
        let jobIDs = makeJobIDs(2)
        var runQueue = JobRunQueue(maximumRunningJobCount: 1)
        _ = runQueue.enqueue(jobIDs[0])
        _ = runQueue.enqueue(jobIDs[1])

        let startedOnQueuedAgain = runQueue.enqueue(jobIDs[1])
        let startedOnRunningAgain = runQueue.enqueue(jobIDs[0])
        #expect(startedOnQueuedAgain.isEmpty)
        #expect(startedOnRunningAgain.isEmpty)
        #expect(runQueue.queuedJobIDs == [jobIDs[1]])
    }

    // At launch the queue is rebuilt from the stored jobs still waiting, oldest first.
    @Test func rebuildsFromQueuedRecordsInTheOrderTheyJoined() throws {
        let launchDate = Date(timeIntervalSince1970: 1_800_000_000)
        let newerQueuedRecord = JobRecord(id: JobID(uuid: UUID()), title: "Newer", brief: "b", agentKind: .claudeCode, modelIdentifier: "", createdAt: launchDate)
        let olderQueuedRecord = JobRecord(id: JobID(uuid: UUID()), title: "Older", brief: "b", agentKind: .claudeCode, modelIdentifier: "", createdAt: launchDate - 60)
        var resumedRecord = JobRecord(id: JobID(uuid: UUID()), title: "Resumed", brief: "b", agentKind: .claudeCode, modelIdentifier: "", createdAt: launchDate - 120)
        var finishedRecord = JobRecord(id: JobID(uuid: UUID()), title: "Finished", brief: "b", agentKind: .claudeCode, modelIdentifier: "", createdAt: launchDate - 180)
        for event in [JobLifecycleEvent.slotGranted, .sessionStarted, .turnFinished(.completed)] {
            try resumedRecord.applyLifecycleEvent(event, at: launchDate - 100)
            try finishedRecord.applyLifecycleEvent(event, at: launchDate - 100)
        }
        try resumedRecord.applyLifecycleEvent(.resumeRequested, at: launchDate + 30)

        let queuedJobIDs = JobRunQueue.queuedJobIDsInStartOrder(from: [newerQueuedRecord, finishedRecord, resumedRecord, olderQueuedRecord])

        #expect(queuedJobIDs == [olderQueuedRecord.id, newerQueuedRecord.id, resumedRecord.id])
    }
}

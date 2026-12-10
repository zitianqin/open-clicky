import Foundation

// Which jobs hold a running-job slot and which wait for one, first come first served.
// Pure bookkeeping: each change returns the jobs that may start now, and the caller
// starts them. A job keeps its slot from the moment it is handed out until the caller
// reports it finished, so the slot covers resolving the agent, the process's whole
// life, and its wind-down.
public struct JobRunQueue: Sendable {
    // The decided limit (M1 decisions, "Limits"): each job is a whole Claude Code
    // process with its own context, so several at once compete for memory and for the
    // account's rate limits; three keeps a few jobs moving without the Mac or the
    // account grinding.
    public static let maximumConcurrentlyRunningJobCount = 3

    public let maximumRunningJobCount: Int
    public private(set) var queuedJobIDs: [JobID] = []
    public private(set) var runningJobIDs: Set<JobID> = []

    public init(maximumRunningJobCount: Int = Self.maximumConcurrentlyRunningJobCount) {
        precondition(maximumRunningJobCount > 0, "A run queue needs at least one slot")
        self.maximumRunningJobCount = maximumRunningJobCount
    }

    // The jobs waiting in the store when OpenClicky launches, in the order they joined
    // the queue: a job's `updatedAt` is when it last changed state, which for a queued
    // job is when it was created or resumed.
    public static func queuedJobIDsInStartOrder(from jobRecords: [JobRecord]) -> [JobID] {
        jobRecords
            .filter { $0.lifecycleState == .queued }
            .sorted { firstRecord, secondRecord in
                if firstRecord.updatedAt != secondRecord.updatedAt {
                    return firstRecord.updatedAt < secondRecord.updatedAt
                }
                return firstRecord.createdAt < secondRecord.createdAt
            }
            .map(\.id)
    }

    // Adds a job to the end of the queue (once: a job already queued or running is left
    // where it is). Returns the jobs that may start now.
    public mutating func enqueue(_ jobID: JobID) -> [JobID] {
        if !queuedJobIDs.contains(jobID), !runningJobIDs.contains(jobID) {
            queuedJobIDs.append(jobID)
        }
        return takeJobsThatFitFreeSlots()
    }

    // Frees the job's slot. Returns the jobs that may start now.
    public mutating func runningJobFinished(_ jobID: JobID) -> [JobID] {
        runningJobIDs.remove(jobID)
        return takeJobsThatFitFreeSlots()
    }

    // Takes a job out of the queue before it got a slot (it was cancelled). Returns
    // false if it wasn't waiting.
    @discardableResult
    public mutating func removeQueuedJob(_ jobID: JobID) -> Bool {
        guard let queuedIndex = queuedJobIDs.firstIndex(of: jobID) else { return false }
        queuedJobIDs.remove(at: queuedIndex)
        return true
    }

    private mutating func takeJobsThatFitFreeSlots() -> [JobID] {
        var jobIDsToStart: [JobID] = []
        while runningJobIDs.count < maximumRunningJobCount, !queuedJobIDs.isEmpty {
            let nextJobID = queuedJobIDs.removeFirst()
            runningJobIDs.insert(nextJobID)
            jobIDsToStart.append(nextJobID)
        }
        return jobIDsToStart
    }
}

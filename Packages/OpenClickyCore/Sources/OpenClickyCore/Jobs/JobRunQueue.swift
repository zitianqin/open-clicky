import Foundation

// Which jobs hold a running-job slot and which wait for one, first come first served.
// Pure bookkeeping: each change returns the jobs that may start now, and the caller
// starts them. A job keeps its slot from the moment it is handed out until the caller
// reports it finished, so the slot covers resolving the agent, the process's whole
// life, and its wind-down.
struct JobRunQueue: Sendable {
    // The decided limit (M1 decisions, "Limits"): each job is a whole Claude Code
    // process with its own context, so several at once compete for memory and for the
    // account's rate limits; three keeps a few jobs moving without the Mac or the
    // account grinding.
    static let maximumConcurrentlyRunningJobCount = 3

    let maximumRunningJobCount: Int
    private(set) var queuedJobIDs: [JobID] = []
    private(set) var runningJobIDs: Set<JobID> = []
    // Jobs queued again (a Resume or follow-up) while their previous run still holds its
    // slot: its turn is over and the session is winding down, or a cancel landed while
    // the agent was being looked up. Each joins the end of the queue when that run
    // finishes, since one job never holds two slots.
    private(set) var jobIDsQueuedAgainWhileRunning: Set<JobID> = []

    init(maximumRunningJobCount: Int = Self.maximumConcurrentlyRunningJobCount) {
        precondition(maximumRunningJobCount > 0, "A run queue needs at least one slot")
        self.maximumRunningJobCount = maximumRunningJobCount
    }

    // The jobs waiting in the store when OpenClicky launches, in the order they joined
    // the queue: a job's `updatedAt` is when it last changed state, which for a queued
    // job is when it was created or resumed.
    static func queuedJobIDsInStartOrder(from jobRecords: [JobRecord]) -> [JobID] {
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

    // Adds a job to the end of the queue, once. A job already waiting stays where it is;
    // a job holding a slot is queued again for when that run finishes. Returns the jobs
    // that may start now.
    mutating func enqueue(_ jobID: JobID) -> [JobID] {
        if runningJobIDs.contains(jobID) {
            jobIDsQueuedAgainWhileRunning.insert(jobID)
        } else if !queuedJobIDs.contains(jobID) {
            queuedJobIDs.append(jobID)
        }
        return takeJobsThatFitFreeSlots()
    }

    // Frees the job's slot; a job queued again meanwhile joins the end of the queue.
    // Returns the jobs that may start now.
    mutating func runningJobFinished(_ jobID: JobID) -> [JobID] {
        runningJobIDs.remove(jobID)
        if jobIDsQueuedAgainWhileRunning.remove(jobID) != nil {
            queuedJobIDs.append(jobID)
        }
        return takeJobsThatFitFreeSlots()
    }

    // Takes a cancelled job out of the queue, and drops it being queued again behind its
    // own run. Its slot, if it holds one, stays until `runningJobFinished`.
    mutating func removeWaitingJob(_ jobID: JobID) {
        queuedJobIDs.removeAll { $0 == jobID }
        jobIDsQueuedAgainWhileRunning.remove(jobID)
    }

    // OpenClicky is quitting: nothing waiting may start (the store keeps those jobs
    // queued for the next launch).
    mutating func removeAllWaitingJobs() {
        queuedJobIDs.removeAll()
        jobIDsQueuedAgainWhileRunning.removeAll()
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

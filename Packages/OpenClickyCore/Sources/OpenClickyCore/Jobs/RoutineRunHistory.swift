import Foundation

// Everything about a routine's runs, derived from the job records that carry its id
// (`JobRecord.routineRun`). Nothing here is stored on the routine, so its history can
// never disagree with its jobs. Pure: callers pass the records they have
// (`JobStore.recordsMostRecentFirst`).
public enum RoutineRunHistory {
    // Finished runs kept per routine, with their folders; older ones are pruned. Ten is
    // more than a week of a daily routine to look back on, and keeps a routine that runs
    // every hour from filling the jobs folder and the store. It must stay above the
    // failure streak that pauses a routine (S2), which is counted from the kept runs.
    public static let maximumKeptRunsPerRoutine = 10

    // MARK: One routine

    // Every run of the routine, the most recently created first. Creation order, not
    // the store's most-recently-changed order: dismissing an old run's card changes it,
    // but it is still the older run.
    public static func runsNewestFirst(ofRoutine routineID: RoutineID, in jobRecords: [JobRecord]) -> [JobRecord] {
        jobRecords
            .filter { $0.routineRun?.routineID == routineID }
            .sorted(by: wasCreatedLater)
    }

    // The routine's most recently created run, whatever state it is in.
    public static func latestRun(ofRoutine routineID: RoutineID, in jobRecords: [JobRecord]) -> JobRecord? {
        runsNewestFirst(ofRoutine: routineID, in: jobRecords).first
    }

    // Whether any run of the routine is still queued, working, waiting on the user or
    // being cancelled. A new occurrence then is skipped, never stacked behind it. Every
    // run counts, not only the latest: a follow-up can bring an older run back.
    public static func hasUnfinishedRun(ofRoutine routineID: RoutineID, in jobRecords: [JobRecord]) -> Bool {
        jobRecords.contains { jobRecord in
            jobRecord.routineRun?.routineID == routineID && !isFinished(jobRecord)
        }
    }

    // The latest scheduled occurrence a run was started for (Run now's runs have none).
    // Occurrences up to it are spent, together with `RoutineRecord.consumedThrough`.
    public static func latestRunOccurrence(ofRoutine routineID: RoutineID, in jobRecords: [JobRecord]) -> Date? {
        jobRecords
            .filter { $0.routineRun?.routineID == routineID }
            .compactMap(\.routineRun?.occurrence)
            .max()
    }

    // How many of the routine's latest runs, created since `failureStreakResetAt`,
    // failed their brief turn without a success in between. Only the brief turn counts
    // (`JobRoutineRun.briefTurnOutcome`); a run whose brief turn is still going, was
    // cancelled or was interrupted neither adds to the streak nor ends it.
    public static func consecutiveFailedRunCount(of routineRecord: RoutineRecord, in jobRecords: [JobRecord]) -> Int {
        var consecutiveFailedRunCount = 0
        for runRecord in runsNewestFirst(ofRoutine: routineRecord.id, in: jobRecords) {
            guard runRecord.createdAt >= routineRecord.failureStreakResetAt else {
                break
            }
            switch runRecord.routineRun?.briefTurnOutcome {
            case .failed?:
                consecutiveFailedRunCount += 1
            case .completed?:
                return consecutiveFailedRunCount
            case .cancelled?, .interrupted?, nil:
                continue
            }
        }
        return consecutiveFailedRunCount
    }

    // MARK: Lists

    // `jobRecords` with each routine's older finished runs left out, in their given order:
    // a routine's latest run is kept, and so is any run that hasn't finished (one waiting
    // on the user must stay listed, and its id offered for continue and cancel). The
    // user's own jobs are all kept. For the chat's recall block and the panel's Jobs list,
    // so a routine that runs often can't push every other job out.
    public static func keepingOnlyLatestRunPerRoutine(_ jobRecords: [JobRecord]) -> [JobRecord] {
        let latestRunIDByRoutineID = latestRunIDByRoutineID(in: jobRecords)
        return jobRecords.filter { jobRecord in
            guard let routineID = jobRecord.routineRun?.routineID else { return true }
            return latestRunIDByRoutineID[routineID] == jobRecord.id || !isFinished(jobRecord)
        }
    }

    // MARK: Pruning

    // The routine runs to delete (record and folder), oldest first: per routine, any
    // finished run with no session process past the newest `maximumKeptRunsPerRoutine`.
    // That includes runs that could still be resumed (failed, cancelled, interrupted):
    // once a newer run exists they're hidden from the recall block and the Jobs list
    // (`keepingOnlyLatestRunPerRoutine`), so nobody can reach them to resume, and keeping
    // them would let a routine that keeps failing grow the store without limit. Never
    // pruned:
    // - a run that hasn't finished, which is still shown and may be working;
    // - the routine's latest run, whatever it is;
    // - the run carrying the routine's latest scheduled occurrence, which records that
    //   the occurrence is spent (see `latestRunOccurrence`).
    // The user's own jobs are never pruned. A deleted routine's runs are pruned the same way.
    public static func runsToPrune(from jobRecords: [JobRecord]) -> [JobID] {
        let routineIDs = Set(jobRecords.compactMap(\.routineRun?.routineID))
        var prunedRuns: [JobRecord] = []
        for routineID in routineIDs {
            let latestOccurrence = latestRunOccurrence(ofRoutine: routineID, in: jobRecords)
            let runsPastTheKeptOnes = runsNewestFirst(ofRoutine: routineID, in: jobRecords).dropFirst(maximumKeptRunsPerRoutine)
            prunedRuns += runsPastTheKeptOnes.filter { runRecord in
                let carriesLatestOccurrence = latestOccurrence != nil && runRecord.routineRun?.occurrence == latestOccurrence
                return isFinished(runRecord) && runRecord.sessionProcess == nil && !carriesLatestOccurrence
            }
        }
        return prunedRuns.sorted { wasCreatedLater($1, than: $0) }.map(\.id)
    }

    private static func latestRunIDByRoutineID(in jobRecords: [JobRecord]) -> [RoutineID: JobID] {
        var latestRunByRoutineID: [RoutineID: JobRecord] = [:]
        for jobRecord in jobRecords {
            guard let routineID = jobRecord.routineRun?.routineID else { continue }
            if let latestRunSoFar = latestRunByRoutineID[routineID], !wasCreatedLater(jobRecord, than: latestRunSoFar) {
                continue
            }
            latestRunByRoutineID[routineID] = jobRecord
        }
        return latestRunByRoutineID.mapValues(\.id)
    }

    private static func isFinished(_ jobRecord: JobRecord) -> Bool {
        if case .finished = jobRecord.lifecycleState {
            return true
        }
        return false
    }

    // Creation order, with the id as a tie-break so the order never depends on how the
    // records were listed.
    private static func wasCreatedLater(_ jobRecord: JobRecord, than otherJobRecord: JobRecord) -> Bool {
        if jobRecord.createdAt != otherJobRecord.createdAt {
            return jobRecord.createdAt > otherJobRecord.createdAt
        }
        return jobRecord.id.uuid.uuidString > otherJobRecord.id.uuid.uuidString
    }
}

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

    // Why Run now can't start a run of the routine now, or nil if it can: never one
    // awaiting Turn on (a chat-made routine may have been asked for by a page the agent
    // read), and never beside one of its own unfinished runs (the rule that skips a
    // scheduled occurrence). The one rule: `JobCenter.runRoutineNow` refuses by it, and
    // Settings disables Run now by it.
    public static func runNowRefusal(of routineRecord: RoutineRecord, in jobRecords: [JobRecord]) -> RoutineRunRefusal? {
        if routineRecord.activation == .awaitingConfirmation {
            return .awaitingTurnOn
        }
        return hasUnfinishedRun(ofRoutine: routineRecord.id, in: jobRecords) ? .runStillUnfinished : nil
    }

    // The earlier runs of the routine whose cards to dismiss now that `newRunRecord`
    // started, so a routine shows one card, its latest run's. Only finished cards that
    // aren't dismissed yet: an unfinished run (which the overlap rule and Run now's
    // refusal keep from existing beside a new one) may still need the user, and must
    // never be hidden. Records and folders are kept; only the cards go.
    public static func earlierRunCardsToDismiss(whenRunStarts newRunRecord: JobRecord, in jobRecords: [JobRecord]) -> [JobID] {
        guard let routineID = newRunRecord.routineRun?.routineID else { return [] }
        return runsNewestFirst(ofRoutine: routineID, in: jobRecords)
            .filter { earlierRunRecord in
                earlierRunRecord.id != newRunRecord.id
                    && wasCreatedLater(newRunRecord, than: earlierRunRecord)
                    && isFinished(earlierRunRecord)
                    && !earlierRunRecord.isDismissed
            }
            .map(\.id)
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
    // cancelled or was interrupted neither adds to the streak nor ends it. Nor does a
    // failure whose brief turn spanned a system sleep (`briefTurnSpannedSleep`): it
    // counts as an interruption.
    public static func consecutiveFailedRunCount(of routineRecord: RoutineRecord, in jobRecords: [JobRecord]) -> Int {
        var consecutiveFailedRunCount = 0
        for runRecord in runsNewestFirst(ofRoutine: routineRecord.id, in: jobRecords) {
            guard runRecord.createdAt >= routineRecord.failureStreakResetAt else {
                break
            }
            switch runRecord.routineRun?.briefTurnOutcome {
            case .failed? where runRecord.routineRun?.briefTurnSpannedSleep == true:
                continue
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
    // finished run with no session process past the newest `maximumKeptRunsPerRoutine`,
    // except one whose card still offers Resume. A run that finished resumably without
    // completing (failed, cancelled, interrupted) is out of the recall block and the Jobs
    // list once a newer run exists, but its card stays in the stack until dismissed
    // (`JobCardPresentation.stackedCards`), and deleting it would take away a Resume the
    // user can still click. Once its card is dismissed it is pruned like any other, so
    // pruning stays bounded by the user's dismissals (and the previous run's card is
    // dismissed when a new run starts, S4). Never pruned:
    // - a run that hasn't finished, which is still shown and may be working;
    // - the routine's latest run, whatever it is;
    // - the run carrying the routine's latest scheduled occurrence, which records that
    //   the occurrence is spent (see `latestRunOccurrence`).
    // The user's own jobs are never pruned. A deleted routine's runs are pruned the same way.
    //
    // `JobCenter` deletes some time after reading the records, so the store re-checks
    // `isPrunable` right before each delete (`JobStore.deleteRoutineRunIfStillPrunable`):
    // a Resume or follow-up may have queued it again meanwhile.
    public static func runsToPrune(from jobRecords: [JobRecord]) -> [JobID] {
        let routineIDs = Set(jobRecords.compactMap(\.routineRun?.routineID))
        var prunedRuns: [JobRecord] = []
        for routineID in routineIDs {
            let latestOccurrence = latestRunOccurrence(ofRoutine: routineID, in: jobRecords)
            let runsPastTheKeptOnes = runsNewestFirst(ofRoutine: routineID, in: jobRecords).dropFirst(maximumKeptRunsPerRoutine)
            prunedRuns += runsPastTheKeptOnes.filter { runRecord in
                let carriesLatestOccurrence = latestOccurrence != nil && runRecord.routineRun?.occurrence == latestOccurrence
                return isPrunable(runRecord) && !carriesLatestOccurrence
            }
        }
        return prunedRuns.sorted { wasCreatedLater($1, than: $0) }.map(\.id)
    }

    // Finished, with no session process, and not showing a card that offers Resume.
    // The one definition, also re-checked by `JobStore.deleteRoutineRunIfStillPrunable`
    // right before each delete.
    static func isPrunable(_ runRecord: JobRecord) -> Bool {
        guard runRecord.sessionProcess == nil, case .finished(let outcome) = runRecord.lifecycleState else {
            return false
        }
        if case .completed = outcome {
            return true
        }
        let cardOffersResume = outcome.isResumable && !runRecord.isDismissed
        return !cardOffersResume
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

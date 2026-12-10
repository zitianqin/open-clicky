import Foundation

// Why background jobs can't be used at all right now. Shown in the panel, and a
// directive is refused with it.
public enum JobsUnavailableReason: Error, Hashable, Sendable, CustomStringConvertible {
    // `JobCenter.start()` hasn't been called.
    case notStartedYet
    // Another OpenClicky (a second copy, or a build run from Xcode) holds the jobs
    // folder's lock. Two would both run and recover the same jobs.
    case jobsFolderInUseByAnotherOpenClicky(path: String)
    case couldNotLockJobsFolder(path: String, detail: String)
    case couldNotReadJobsFolder(path: String, detail: String)
    case quitting

    public var description: String {
        switch self {
        case .notStartedYet:
            return "Jobs haven't started yet"
        case .jobsFolderInUseByAnotherOpenClicky(let path):
            return "Another copy of OpenClicky is using the jobs folder at \(path)"
        case .couldNotLockJobsFolder(let path, let detail):
            return "Couldn't lock the jobs folder at \(path): \(detail)"
        case .couldNotReadJobsFolder(let path, let detail):
            return "Couldn't read the jobs folder at \(path): \(detail)"
        case .quitting:
            return "OpenClicky is quitting"
        }
    }
}

public enum JobsAvailability: Hashable, Sendable {
    case available
    case unavailable(JobsUnavailableReason)
}

// Why a JOB directive from a chat reply wasn't carried out. `spokenLine` is what the
// user hears instead (the chat already spoke its acknowledgement).
public enum JobDirectiveRefusal: Error, Hashable, Sendable, CustomStringConvertible {
    case directiveRejected(JobDirectiveRejection)
    case jobsUnavailable(JobsUnavailableReason)
    // Jobs run on Claude Code only, so a chat on another agent can't start one.
    case jobsUnavailableWithThisAgent(AgentKind)
    // The job was deleted after the recall block named it.
    case unknownJob(JobShortID)
    // A follow-up can only be added once the job's turn is over (or before it starts).
    case jobStillWorking(JobShortID)
    case jobAlreadyStopping(JobShortID)
    case jobAlreadyFinished(JobShortID)
    case jobCannotBeResumed(JobShortID)
    // OpenClicky stopped while the job's agent was starting, so another copy may still
    // be working on its session. Only the user, from the card, can resume it.
    case jobNeedsUserConfirmationToResume(JobShortID)
    // A chat job was asked for at a level only routine runs may have
    // (`JobAutonomyLevel.isRoutineOnly`).
    case autonomyLevelOnlyForRoutines(JobAutonomyLevel)
    // The job runs at a level only a routine may set (`JobAutonomyLevel.isRoutineOnly`),
    // whose searches run unasked: work the chat sends it would get searches the user never
    // approved, and a page could inject that work through the chat. Its card's Resume still works.
    case jobTakesNoWorkFromChat(JobShortID)
    // The job stopped at its routine's spend limit; spending more is the user's call,
    // from the card's Resume, never the chat's.
    case jobReachedSpendLimit(JobShortID)
    // The store or the job's folder refused the change.
    case couldNotStartJob(detail: String)
    case couldNotChangeJob(JobShortID, detail: String)
    // routines.json couldn't be read or saved (`RoutineStore` turned routines off), so
    // nothing about routines can change until the next launch.
    case routinesOff(RoutineStoreError)
    // The routine was deleted after the recall block named it.
    case unknownRoutine(RoutineShortID)
    // Pausing a routine that is waiting for the user's Turn on would let the chat change a
    // routine the user hasn't reviewed yet, for nothing: it doesn't run either way.
    case routineNotTurnedOnYet(RoutineShortID)
    case routineAlreadyPaused(RoutineShortID)
    case couldNotCreateRoutine(detail: String)
    case couldNotPauseRoutine(RoutineShortID, detail: String)

    public var spokenLine: String {
        switch self {
        case .directiveRejected(.invalidRoutineSchedule):
            return "I couldn't tell when that routine should run, so I didn't set it up."
        case .directiveRejected(.routineNotInRecallBlock), .unknownRoutine:
            return "I couldn't find that routine."
        case .directiveRejected(let rejection) where rejection.isAboutRoutines:
            return "I couldn't set up that routine."
        case .directiveRejected(.jobNotInRecallBlock), .unknownJob:
            return "I couldn't find that job."
        case .directiveRejected(.missingFollowUpText):
            return "I couldn't tell what to add to that job."
        case .directiveRejected(.invalidMacAppsField):
            return "I couldn't tell which Mac apps that job needs, so I didn't start it."
        case .directiveRejected:
            return "I couldn't start that job."
        case .jobsUnavailable(.notStartedYet):
            return "Background jobs aren't ready yet."
        case .jobsUnavailable(.jobsFolderInUseByAnotherOpenClicky):
            return "Background jobs are off because another copy of OpenClicky is using them."
        case .jobsUnavailable(.couldNotLockJobsFolder), .jobsUnavailable(.couldNotReadJobsFolder):
            return "Background jobs are off because OpenClicky couldn't open its jobs folder."
        case .jobsUnavailable(.quitting):
            return "OpenClicky is quitting, so I can't do that now."
        case .jobsUnavailableWithThisAgent:
            return "Background jobs run on Claude Code. Switch the agent to start one."
        case .jobStillWorking:
            return "That job is still working. Ask again when it's done."
        case .jobAlreadyStopping:
            return "That job is already stopping."
        case .jobAlreadyFinished:
            return "That job has already finished."
        case .jobCannotBeResumed:
            return "That job can't be continued."
        case .jobNeedsUserConfirmationToResume:
            return "You'll need to resume that job from its card first."
        case .jobTakesNoWorkFromChat:
            return "That's a routine's run, so I can't add work to it."
        case .jobReachedSpendLimit:
            return "That job reached its spending limit. Resume it from its card to let it spend more."
        case .couldNotStartJob, .autonomyLevelOnlyForRoutines:
            return "I couldn't start that job."
        case .couldNotChangeJob:
            return "I couldn't change that job."
        case .routinesOff:
            return "Routines are off until OpenClicky restarts, so I can't change them now."
        case .routineNotTurnedOnYet:
            return "That routine isn't on yet, so there's nothing to pause."
        case .routineAlreadyPaused:
            return "That routine is already paused."
        case .couldNotCreateRoutine:
            return "I couldn't set up that routine."
        case .couldNotPauseRoutine:
            return "I couldn't pause that routine."
        }
    }

    public var description: String {
        switch self {
        case .directiveRejected(let rejection):
            return "The job directive was rejected: \(rejection)"
        case .jobsUnavailable(let reason):
            return reason.description
        case .jobsUnavailableWithThisAgent(let agentKind):
            return "Jobs aren't available with \(agentKind.displayName)"
        case .unknownJob(let jobShortID):
            return "There is no job \(jobShortID)"
        case .jobStillWorking(let jobShortID):
            return "Job \(jobShortID) is still working"
        case .jobAlreadyStopping(let jobShortID):
            return "Job \(jobShortID) is already being cancelled"
        case .jobAlreadyFinished(let jobShortID):
            return "Job \(jobShortID) has already finished"
        case .jobCannotBeResumed(let jobShortID):
            return "Job \(jobShortID) can't be resumed"
        case .jobNeedsUserConfirmationToResume(let jobShortID):
            return "Job \(jobShortID) needs the user's confirmation to resume"
        case .jobTakesNoWorkFromChat(let jobShortID):
            return "Job \(jobShortID) runs at a routine-only level and takes no follow-ups from chat"
        case .jobReachedSpendLimit(let jobShortID):
            return "Job \(jobShortID) reached its spend limit"
        case .autonomyLevelOnlyForRoutines(let autonomyLevel):
            return "Autonomy level \(autonomyLevel.rawValue) is only for routine runs"
        case .couldNotStartJob(let detail):
            return "Couldn't start the job: \(detail)"
        case .couldNotChangeJob(let jobShortID, let detail):
            return "Couldn't change job \(jobShortID): \(detail)"
        case .routinesOff(let routineStoreError):
            return "Routines are off: \(routineStoreError.description)"
        case .unknownRoutine(let routineShortID):
            return "There is no routine \(routineShortID)"
        case .routineNotTurnedOnYet(let routineShortID):
            return "Routine \(routineShortID) is still waiting for the user's Turn on"
        case .routineAlreadyPaused(let routineShortID):
            return "Routine \(routineShortID) is already paused"
        case .couldNotCreateRoutine(let detail):
            return "Couldn't create the routine: \(detail)"
        case .couldNotPauseRoutine(let routineShortID, let detail):
            return "Couldn't pause routine \(routineShortID): \(detail)"
        }
    }
}

// What to do with a JOB directive.
enum JobDirectiveRoute: Hashable, Sendable {
    // `requestedMacAppGroups` is the start tag's apps field (empty without one).
    case startNew(title: String, brief: String, requestedMacAppGroups: [MacToolGroup] = [])
    // Resume the finished job (if it isn't still queued), then queue the text as its
    // next turn.
    case queueFollowUp(JobID, followUpText: String)
    case cancel(JobID)
    // Saved through `RoutineChange.createFromChat`: awaiting Turn on, no web. Never starts a run.
    case createRoutine(title: String, schedule: RoutineSchedule, brief: String)
    case pauseRoutine(RoutineID)
    case refuse(JobDirectiveRefusal)
}

// Decides what a parsed JOB directive from a chat reply does, from the chat's agent,
// whether jobs are available and the job's record as it is now. Pure: `JobCenter`
// carries the route out.
enum JobDirectiveRouting {
    // `jobRecords` are the stored jobs; continue and cancel name one by short id (the
    // parser already checked the id was in this turn's recall block). `routineRecords`
    // are the stored routines as `RoutineStore.routinesToPlan` returns them, or why
    // routines are off; pause names one by short id, checked the same way. The default,
    // no routines, refuses every pause.
    //
    // Pause is routed from any origin (voice, typed or a suggestion), unlike a resume that
    // needs the user's confirmation: pausing only stops future runs, starting no work and
    // spending nothing, and the spoken line names the routine, so one the agent picked
    // wrongly (or a page steered it to) is heard and turned back on in Settings.
    static func route(
        _ parsedDirective: Result<JobDirective, JobDirectiveRejection>,
        chatAgentKind: AgentKind,
        jobsAvailability: JobsAvailability,
        jobRecords: [JobRecord],
        routineRecords: Result<[RoutineRecord], RoutineStoreError> = .success([])
    ) -> JobDirectiveRoute {
        guard chatAgentKind == .claudeCode else {
            return .refuse(.jobsUnavailableWithThisAgent(chatAgentKind))
        }
        if case .unavailable(let unavailableReason) = jobsAvailability {
            return .refuse(.jobsUnavailable(unavailableReason))
        }
        // Said before a routine tag's own problems: while routines are off, nothing about
        // them can change, and a pause naming a routine the block couldn't list is why.
        if isAboutRoutines(parsedDirective), case .failure(let routineStoreError) = routineRecords {
            return .refuse(.routinesOff(routineStoreError))
        }
        let jobDirective: JobDirective
        switch parsedDirective {
        case .success(let parsedJobDirective):
            jobDirective = parsedJobDirective
        case .failure(let rejection):
            return .refuse(.directiveRejected(rejection))
        }

        switch jobDirective {
        case .start(let title, let brief, let requestedMacAppGroups):
            return .startNew(title: title, brief: brief, requestedMacAppGroups: requestedMacAppGroups)
        case .continueJob(let jobShortID, let followUpText):
            guard let jobRecord = jobRecords.first(where: { $0.id.shortID == jobShortID }) else {
                return .refuse(.unknownJob(jobShortID))
            }
            return routeFollowUp(followUpText, to: jobRecord)
        case .cancel(let jobShortID):
            guard let jobRecord = jobRecords.first(where: { $0.id.shortID == jobShortID }) else {
                return .refuse(.unknownJob(jobShortID))
            }
            return routeCancel(of: jobRecord)
        case .createRoutine(let title, let schedule, let brief):
            return .createRoutine(title: title, schedule: schedule, brief: brief)
        case .pauseRoutine(let routineShortID):
            let storedRoutineRecords: [RoutineRecord]
            switch routineRecords {
            case .success(let readRoutineRecords):
                storedRoutineRecords = readRoutineRecords
            case .failure(let routineStoreError):
                return .refuse(.routinesOff(routineStoreError))
            }
            guard let routineRecord = storedRoutineRecords.first(where: { $0.id.shortID == routineShortID }) else {
                return .refuse(.unknownRoutine(routineShortID))
            }
            return routePause(of: routineRecord)
        }
    }

    private static func isAboutRoutines(_ parsedDirective: Result<JobDirective, JobDirectiveRejection>) -> Bool {
        switch parsedDirective {
        case .success(.createRoutine), .success(.pauseRoutine):
            return true
        case .success(.start), .success(.continueJob), .success(.cancel):
            return false
        case .failure(let rejection):
            return rejection.isAboutRoutines
        }
    }

    private static func routePause(of routineRecord: RoutineRecord) -> JobDirectiveRoute {
        switch routineRecord.pausedFromChat() {
        case .success:
            return .pauseRoutine(routineRecord.id)
        case .failure(let refusal):
            return .refuse(refusal)
        }
    }

    private static func routeFollowUp(_ followUpText: String, to jobRecord: JobRecord) -> JobDirectiveRoute {
        let jobShortID = jobRecord.id.shortID
        // In any state: even a queued job's turn would carry the text.
        if jobRecord.autonomyLevel.isRoutineOnly {
            return .refuse(.jobTakesNoWorkFromChat(jobShortID))
        }
        switch jobRecord.lifecycleState {
        // Not started yet: the text joins the turn waiting for its slot.
        case .queued:
            return .queueFollowUp(jobRecord.id, followUpText: followUpText)
        case .starting, .running, .awaitingApproval, .cancelling:
            return .refuse(.jobStillWorking(jobShortID))
        case .finished(let outcome):
            guard outcome.isResumable else {
                return .refuse(.jobCannotBeResumed(jobShortID))
            }
            if case .failed(reason: .reachedSpendLimit) = outcome {
                return .refuse(.jobReachedSpendLimit(jobShortID))
            }
            // Never by voice: the user must see the warning on the card.
            if case .interrupted(let interruptionReason) = outcome, interruptionReason.requiresUserConfirmationBeforeResume {
                return .refuse(.jobNeedsUserConfirmationToResume(jobShortID))
            }
            return .queueFollowUp(jobRecord.id, followUpText: followUpText)
        }
    }

    private static func routeCancel(of jobRecord: JobRecord) -> JobDirectiveRoute {
        switch jobRecord.lifecycleState {
        case .queued, .starting, .running, .awaitingApproval:
            return .cancel(jobRecord.id)
        case .cancelling:
            return .refuse(.jobAlreadyStopping(jobRecord.id.shortID))
        case .finished:
            return .refuse(.jobAlreadyFinished(jobRecord.id.shortID))
        }
    }
}

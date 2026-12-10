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

    public var spokenLine: String {
        switch self {
        case .directiveRejected(.jobNotInRecallBlock), .unknownJob:
            return "I couldn't find that job."
        case .directiveRejected(.missingFollowUpText):
            return "I couldn't tell what to add to that job."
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
            return "That job needs you to resume it from its card first."
        case .jobTakesNoWorkFromChat:
            return "That's a routine's run, so I can't add work to it."
        case .jobReachedSpendLimit:
            return "That job reached its spending limit. Resume it from its card to let it spend more."
        case .couldNotStartJob, .autonomyLevelOnlyForRoutines:
            return "I couldn't start that job."
        case .couldNotChangeJob:
            return "I couldn't change that job."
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
        }
    }
}

// What to do with a JOB directive.
enum JobDirectiveRoute: Hashable, Sendable {
    case startNew(title: String, brief: String)
    // Resume the finished job (if it isn't still queued), then queue the text as its
    // next turn.
    case queueFollowUp(JobID, followUpText: String)
    case cancel(JobID)
    case refuse(JobDirectiveRefusal)
}

// Decides what a parsed JOB directive from a chat reply does, from the chat's agent,
// whether jobs are available and the job's record as it is now. Pure: `JobCenter`
// carries the route out.
enum JobDirectiveRouting {
    // `jobRecords` are the stored jobs; continue and cancel name one by short id (the
    // parser already checked the id was in this turn's recall block).
    static func route(
        _ parsedDirective: Result<JobDirective, JobDirectiveRejection>,
        chatAgentKind: AgentKind,
        jobsAvailability: JobsAvailability,
        jobRecords: [JobRecord]
    ) -> JobDirectiveRoute {
        guard chatAgentKind == .claudeCode else {
            return .refuse(.jobsUnavailableWithThisAgent(chatAgentKind))
        }
        if case .unavailable(let unavailableReason) = jobsAvailability {
            return .refuse(.jobsUnavailable(unavailableReason))
        }
        let jobDirective: JobDirective
        switch parsedDirective {
        case .success(let parsedJobDirective):
            jobDirective = parsedJobDirective
        case .failure(let rejection):
            return .refuse(.directiveRejected(rejection))
        }

        switch jobDirective {
        case .start(let title, let brief):
            return .startNew(title: title, brief: brief)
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
        case .starting, .running, .needsYou, .cancelling:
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
        case .queued, .starting, .running, .needsYou:
            return .cancel(jobRecord.id)
        case .cancelling:
            return .refuse(.jobAlreadyStopping(jobRecord.id.shortID))
        case .finished:
            return .refuse(.jobAlreadyFinished(jobRecord.id.shortID))
        }
    }
}

import Foundation
import Testing
@testable import OpenClickyCore

struct JobLifecycleTests {
    private func approvalRequest(_ requestID: String) -> JobApprovalRequest {
        JobApprovalRequest(
            requestID: requestID,
            toolName: "Bash",
            displayName: "Bash",
            inputSummary: "make build",
            toolInput: .object(["command": .string("make build")]),
            target: .command(commandLine: "make build", workingDirectoryPath: nil)
        )
    }

    private func state(after events: [JobLifecycleEvent], from startState: JobLifecycleState = .queued) throws -> JobLifecycleState {
        try events.reduce(startState) { currentState, event in try currentState.applying(event) }
    }

    @Test func aJobRunsToCompletionAndCanBeFollowedUp() throws {
        let completedState = try state(after: [.slotGranted, .sessionStarted, .turnFinished(.completed)])
        #expect(completedState == .finished(outcome: .completed))
        #expect(try completedState.applying(.resumeRequested) == .queued)
    }

    // A job whose last turn its agent answered (cancelled partway) gets a turn to run on
    // Resume, telling it to carry on; a follow-up queued with it replaces that turn.
    @Test func resumingAnAnsweredJobQueuesACarryOnTurn() throws {
        let eventDate = Date(timeIntervalSince1970: 1_800_000_000)
        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Report", brief: "Write it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: eventDate)
        for event in [JobLifecycleEvent.slotGranted, .sessionStarted] {
            try jobRecord.applyLifecycleEvent(event, at: eventDate)
        }
        // The agent's first answer clears the unanswered turn.
        jobRecord.unansweredTurn = nil
        for event in [JobLifecycleEvent.cancelRequested, .turnFinished(.cancelled), .resumeRequested] {
            try jobRecord.applyLifecycleEvent(event, at: eventDate)
        }

        #expect(jobRecord.pendingTurn == .continueWhereItStopped)
        try jobRecord.queueFollowUp(message: "Add a summary.")
        #expect(jobRecord.pendingTurn == .followUp(message: "Add a summary."))
    }

    @Test func parallelApprovalRequestsWaitInOrderUntilAllAreAnswered() throws {
        let awaitingApprovalState = try state(after: [.slotGranted, .sessionStarted, .approvalRequested(approvalRequest("a")), .approvalRequested(approvalRequest("b"))])
        #expect(awaitingApprovalState == .awaitingApproval(pendingApprovalRequests: [approvalRequest("a"), approvalRequest("b")]))

        let afterFirstAnswer = try awaitingApprovalState.applying(.approvalAnswered(requestID: "a"))
        #expect(afterFirstAnswer == .awaitingApproval(pendingApprovalRequests: [approvalRequest("b")]))
        #expect(throws: JobLifecycleTransitionError.unknownApprovalRequest(requestID: "a")) {
            try afterFirstAnswer.applying(.approvalAnswered(requestID: "a"))
        }
        #expect(try afterFirstAnswer.applying(.approvalAnswered(requestID: "b")) == .running)
    }

    // Cancel interrupts; whatever terminal event follows (a late completion included)
    // ends the job as cancelled. Force stop is offered once, by the user, not a timer.
    @Test func cancellingEndsAsCancelledWhateverTheTurnReports() throws {
        let cancellingState = try state(after: [.slotGranted, .sessionStarted, .cancelRequested])
        #expect(cancellingState == .cancelling(pendingApprovalRequestIDs: [], forceStopRequested: false))
        #expect(try cancellingState.applying(.turnFinished(.completed)) == .finished(outcome: .cancelled))

        let forceStoppingState = try cancellingState.applying(.forceStopRequested)
        #expect(forceStoppingState == .cancelling(pendingApprovalRequestIDs: [], forceStopRequested: true))
        #expect(throws: JobLifecycleTransitionError.illegalTransition(from: forceStoppingState, event: .forceStopRequested)) {
            try forceStoppingState.applying(.forceStopRequested)
        }
        #expect(try forceStoppingState.applying(.turnFinished(.failed(reason: .processExitedUnexpectedly(detail: "SIGTERM")))) == .finished(outcome: .cancelled))
    }

    // Regression: a cancel used to hide a failure that rules out resuming, so the card
    // offered a Resume that couldn't work.
    @Test func aNonResumableFailureWhileCancellingStaysAFailure() throws {
        let cancellingState = try state(after: [.slotGranted, .sessionStarted, .cancelRequested])
        for unresumableReason in [JobFailureReason.workspaceFolderMissing(path: "/jobs/x"), .recordSaveFailed(detail: "disk full")] {
            #expect(try cancellingState.applying(.turnFinished(.failed(reason: unresumableReason))) == .finished(outcome: .failed(reason: unresumableReason)))
        }
    }

    @Test func cancellingAQueuedJobNeedsNoInterrupt() throws {
        #expect(try JobLifecycleState.queued.applying(.cancelRequested) == .finished(outcome: .cancelled))
    }

    // The runner must deny every waiting request before it interrupts, so cancelling
    // (and force stopping) keeps their ids.
    @Test func cancellingWhileApprovalsWaitKeepsTheirIDsForTheRunnerToDeny() throws {
        let awaitingApprovalState = try state(after: [.slotGranted, .sessionStarted, .approvalRequested(approvalRequest("a")), .approvalRequested(approvalRequest("b"))])
        let cancellingState = try awaitingApprovalState.applying(.cancelRequested)
        #expect(cancellingState == .cancelling(pendingApprovalRequestIDs: ["a", "b"], forceStopRequested: false))
        #expect(try cancellingState.applying(.forceStopRequested) == .cancelling(pendingApprovalRequestIDs: ["a", "b"], forceStopRequested: true))
    }

    // A usage-limit failure or a cancel can be continued; a missing folder or an
    // untrustworthy record can't.
    @Test func finishedJobsResumeUnlessTheirFolderOrRecordIsGone() throws {
        let resumableOutcomes: [JobOutcome] = [
            .completed, .cancelled,
            .interrupted(reason: .appStoppedWhileAgentWasWorking), .interrupted(reason: .appStoppedWhileStartingAgent),
            .failed(reason: .agentReportedError(message: "usage limit")),
            .failed(reason: .couldNotStart(detail: "missing")),
            .failed(reason: .processExitedUnexpectedly(detail: "SIGKILL")),
            .failed(reason: .agentConversationNotFound),
        ]
        for resumableOutcome in resumableOutcomes {
            #expect(try JobLifecycleState.finished(outcome: resumableOutcome).applying(.resumeRequested) == .queued, "\(resumableOutcome)")
        }
        for unresumableReason in [JobFailureReason.workspaceFolderMissing(path: "/jobs/x"), .recordSaveFailed(detail: "disk full")] {
            let finishedState = JobLifecycleState.finished(outcome: .failed(reason: unresumableReason))
            #expect(throws: JobLifecycleTransitionError.illegalTransition(from: finishedState, event: .resumeRequested)) {
                try finishedState.applying(.resumeRequested)
            }
        }
    }

    // Every pair of state and event that isn't a listed transition throws, rather than
    // being silently ignored.
    @Test func everyUnlistedTransitionIsRejected() {
        let allStates: [JobLifecycleState] = [
            .queued, .starting, .running,
            .awaitingApproval(pendingApprovalRequests: [approvalRequest("a")]),
            .cancelling(pendingApprovalRequestIDs: [], forceStopRequested: false), .cancelling(pendingApprovalRequestIDs: ["a"], forceStopRequested: true),
            .finished(outcome: .completed), .finished(outcome: .cancelled), .finished(outcome: .interrupted(reason: .appStoppedWhileAgentWasWorking)),
            .finished(outcome: .failed(reason: .couldNotStart(detail: "missing"))),
            .finished(outcome: .failed(reason: .workspaceFolderMissing(path: "/jobs/x"))),
        ]
        let allEvents: [JobLifecycleEvent] = [
            .slotGranted, .sessionStarted, .approvalRequested(approvalRequest("b")), .approvalAnswered(requestID: "a"),
            .turnFinished(.completed), .turnFinished(.failed(reason: .couldNotStart(detail: "missing"))),
            .turnFinished(.interrupted(reason: .appStoppedWhileAgentWasWorking)),
            .cancelRequested, .forceStopRequested, .resumeRequested,
        ]
        let legalTransitions: Set<String> = [
            "queued slotGranted", "queued cancelRequested",
            "starting sessionStarted", "starting turnFinished(failed)", "starting turnFinished(interrupted)", "starting cancelRequested",
            "running approvalRequested", "running turnFinished(completed)", "running turnFinished(failed)", "running turnFinished(interrupted)", "running cancelRequested",
            "awaitingApproval approvalRequested", "awaitingApproval approvalAnswered", "awaitingApproval turnFinished(completed)", "awaitingApproval turnFinished(failed)", "awaitingApproval turnFinished(interrupted)", "awaitingApproval cancelRequested",
            "cancelling(false) turnFinished(completed)", "cancelling(false) turnFinished(failed)", "cancelling(false) turnFinished(interrupted)", "cancelling(false) forceStopRequested",
            "cancelling(true) turnFinished(completed)", "cancelling(true) turnFinished(failed)", "cancelling(true) turnFinished(interrupted)",
            "finished(completed) resumeRequested", "finished(cancelled) resumeRequested", "finished(interrupted) resumeRequested",
            "finished(failed, resumable) resumeRequested",
        ]
        for startState in allStates {
            for event in allEvents {
                let transitionName = "\(Self.shortName(startState)) \(Self.shortName(event))"
                let isLegal = (try? startState.applying(event)) != nil
                #expect(isLegal == legalTransitions.contains(transitionName), "\(transitionName)")
            }
        }
    }

    @Test func relaunchInterruptsWorkingJobsAndCompletesCancellations() {
        let interruptedWhileWorking = JobLifecycleState.finished(outcome: .interrupted(reason: .appStoppedWhileAgentWasWorking))
        let cancellingState = JobLifecycleState.cancelling(pendingApprovalRequestIDs: [], forceStopRequested: false)
        #expect(JobLifecycleState.running.recoveredAfterAppLaunch(agentProcessMayBeUntracked: false) == interruptedWhileWorking)
        #expect(JobLifecycleState.awaitingApproval(pendingApprovalRequests: [approvalRequest("a")]).recoveredAfterAppLaunch(agentProcessMayBeUntracked: false) == interruptedWhileWorking)
        #expect(cancellingState.recoveredAfterAppLaunch(agentProcessMayBeUntracked: false) == .finished(outcome: .cancelled))
        #expect(JobLifecycleState.queued.recoveredAfterAppLaunch(agentProcessMayBeUntracked: false) == .queued)
        #expect(JobLifecycleState.finished(outcome: .completed).recoveredAfterAppLaunch(agentProcessMayBeUntracked: false) == .finished(outcome: .completed))

        // A spawn was in progress: whatever the state, resuming needs confirmation, even
        // for a job being cancelled, or a queued or finished one that shouldn't have the
        // marker at all.
        let interruptedWhileStarting = JobLifecycleState.finished(outcome: .interrupted(reason: .appStoppedWhileStartingAgent))
        let statesWithASpawnMarker: [JobLifecycleState] = [.queued, .starting, cancellingState, .finished(outcome: .completed)]
        for stateWithASpawnMarker in statesWithASpawnMarker {
            #expect(stateWithASpawnMarker.recoveredAfterAppLaunch(agentProcessMayBeUntracked: true) == interruptedWhileStarting, "\(stateWithASpawnMarker)")
        }
        // Except a failure that rules out resuming: it can never start another process.
        let nonResumableFailure = JobLifecycleState.finished(outcome: .failed(reason: .recordSaveFailed(detail: "disk full")))
        #expect(nonResumableFailure.recoveredAfterAppLaunch(agentProcessMayBeUntracked: true) == nonResumableFailure)
    }

    // Records written by v0.5.0 and earlier name the approval state "needsYou"; they still
    // load, and are written back under the current name.
    @Test func aRecordWithTheLegacyApprovalStateKeyStillDecodes() throws {
        let eventDate = Date(timeIntervalSince1970: 1_800_000_000)
        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Report", brief: "Write it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: eventDate)
        for event in [JobLifecycleEvent.slotGranted, .sessionStarted, .approvalRequested(approvalRequest("a"))] {
            try jobRecord.applyLifecycleEvent(event, at: eventDate)
        }
        let encodedRecordText = String(decoding: try JSONEncoder().encode(jobRecord), as: UTF8.self)
        #expect(encodedRecordText.contains(#""awaitingApproval":"#))
        #expect(!encodedRecordText.contains(#""needsYou""#))

        let legacyRecordText = encodedRecordText.replacingOccurrences(of: #""awaitingApproval":"#, with: #""needsYou":"#)
        let decodedRecord = try JSONDecoder().decode(JobRecord.self, from: Data(legacyRecordText.utf8))
        #expect(decodedRecord.lifecycleState == .awaitingApproval(pendingApprovalRequests: [approvalRequest("a")]))
        #expect(!String(decoding: try JSONEncoder().encode(decodedRecord), as: UTF8.self).contains(#""needsYou""#))
    }

    // A record's agent is stored as `AgentKind`'s raw value, the same names the records
    // written before `AgentKind` became the job's kind used, so every job.json still loads.
    @Test func aStoredRecordsAgentKindDecodesByItsRawValue() throws {
        let jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Report", brief: "Write it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: .now)
        let storedRecordText = String(decoding: try JSONEncoder().encode(jobRecord), as: UTF8.self)
        #expect(storedRecordText.contains(#""agentKind":"claudeCode""#))
        #expect(try JSONDecoder().decode(JobRecord.self, from: Data(storedRecordText.utf8)).agentKind == .claudeCode)

        let codexRecordText = storedRecordText.replacingOccurrences(of: #""agentKind":"claudeCode""#, with: #""agentKind":"codex""#)
        #expect(try JSONDecoder().decode(JobRecord.self, from: Data(codexRecordText.utf8)).agentKind == .codex)
    }

    private static func shortName(_ lifecycleState: JobLifecycleState) -> String {
        switch lifecycleState {
        case .queued: "queued"
        case .starting: "starting"
        case .running: "running"
        case .awaitingApproval: "awaitingApproval"
        case .cancelling(_, let forceStopRequested): "cancelling(\(forceStopRequested))"
        case .finished(.completed): "finished(completed)"
        case .finished(.failed(let failureReason)): failureReason.allowsResume ? "finished(failed, resumable)" : "finished(failed, not resumable)"
        case .finished(.cancelled): "finished(cancelled)"
        case .finished(.interrupted): "finished(interrupted)"
        }
    }

    private static func shortName(_ event: JobLifecycleEvent) -> String {
        switch event {
        case .slotGranted: "slotGranted"
        case .sessionStarted: "sessionStarted"
        case .approvalRequested: "approvalRequested"
        case .approvalAnswered: "approvalAnswered"
        case .turnFinished(.completed): "turnFinished(completed)"
        case .turnFinished(.failed): "turnFinished(failed)"
        case .turnFinished(.cancelled): "turnFinished(cancelled)"
        case .turnFinished(.interrupted): "turnFinished(interrupted)"
        case .cancelRequested: "cancelRequested"
        case .forceStopRequested: "forceStopRequested"
        case .resumeRequested: "resumeRequested"
        }
    }
}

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

    @Test func parallelApprovalRequestsWaitInOrderUntilAllAreAnswered() throws {
        let needsYouState = try state(after: [.slotGranted, .sessionStarted, .approvalRequested(approvalRequest("a")), .approvalRequested(approvalRequest("b"))])
        #expect(needsYouState == .needsYou(pendingApprovalRequests: [approvalRequest("a"), approvalRequest("b")]))

        let afterFirstAnswer = try needsYouState.applying(.approvalAnswered(requestID: "a"))
        #expect(afterFirstAnswer == .needsYou(pendingApprovalRequests: [approvalRequest("b")]))
        #expect(throws: JobLifecycleTransitionError.unknownApprovalRequest(requestID: "a")) {
            try afterFirstAnswer.applying(.approvalAnswered(requestID: "a"))
        }
        #expect(try afterFirstAnswer.applying(.approvalAnswered(requestID: "b")) == .running)
    }

    // Cancel interrupts; whatever terminal event follows (a late completion included)
    // ends the job as cancelled. Force stop is offered once, by the user, not a timer.
    @Test func cancellingEndsAsCancelledWhateverTheTurnReports() throws {
        let cancellingState = try state(after: [.slotGranted, .sessionStarted, .cancelRequested])
        #expect(cancellingState == .cancelling(forceStopRequested: false))
        #expect(try cancellingState.applying(.turnFinished(.completed)) == .finished(outcome: .cancelled))

        let forceStoppingState = try cancellingState.applying(.forceStopRequested)
        #expect(forceStoppingState == .cancelling(forceStopRequested: true))
        #expect(throws: JobLifecycleTransitionError.illegalTransition(from: forceStoppingState, event: .forceStopRequested)) {
            try forceStoppingState.applying(.forceStopRequested)
        }
        #expect(try forceStoppingState.applying(.turnFinished(.failed(reason: .processExitedUnexpectedly(detail: "SIGTERM")))) == .finished(outcome: .cancelled))
    }

    @Test func cancellingAQueuedJobNeedsNoInterrupt() throws {
        #expect(try JobLifecycleState.queued.applying(.cancelRequested) == .finished(outcome: .cancelled))
    }

    @Test func onlyCompletedAndInterruptedJobsCanBeResumed() throws {
        #expect(try JobLifecycleState.finished(outcome: .interrupted).applying(.resumeRequested) == .queued)
        for unresumableOutcome in [JobOutcome.cancelled, .failed(reason: .agentReportedError(message: "usage limit"))] {
            let finishedState = JobLifecycleState.finished(outcome: unresumableOutcome)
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
            .needsYou(pendingApprovalRequests: [approvalRequest("a")]),
            .cancelling(forceStopRequested: false), .cancelling(forceStopRequested: true),
            .finished(outcome: .completed), .finished(outcome: .cancelled), .finished(outcome: .interrupted),
            .finished(outcome: .failed(reason: .couldNotStart(detail: "missing"))),
        ]
        let allEvents: [JobLifecycleEvent] = [
            .slotGranted, .sessionStarted, .approvalRequested(approvalRequest("b")), .approvalAnswered(requestID: "a"),
            .turnFinished(.completed), .turnFinished(.failed(reason: .couldNotStart(detail: "missing"))),
            .cancelRequested, .forceStopRequested, .resumeRequested,
        ]
        let legalTransitions: Set<String> = [
            "queued slotGranted", "queued cancelRequested",
            "starting sessionStarted", "starting turnFinished(failed)", "starting cancelRequested",
            "running approvalRequested", "running turnFinished(completed)", "running turnFinished(failed)", "running cancelRequested",
            "needsYou approvalRequested", "needsYou approvalAnswered", "needsYou turnFinished(completed)", "needsYou turnFinished(failed)", "needsYou cancelRequested",
            "cancelling(false) turnFinished(completed)", "cancelling(false) turnFinished(failed)", "cancelling(false) forceStopRequested",
            "cancelling(true) turnFinished(completed)", "cancelling(true) turnFinished(failed)",
            "finished(completed) resumeRequested", "finished(interrupted) resumeRequested",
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
        #expect(JobLifecycleState.running.recoveredAfterAppLaunch == .finished(outcome: .interrupted))
        #expect(JobLifecycleState.needsYou(pendingApprovalRequests: [approvalRequest("a")]).recoveredAfterAppLaunch == .finished(outcome: .interrupted))
        #expect(JobLifecycleState.cancelling(forceStopRequested: false).recoveredAfterAppLaunch == .finished(outcome: .cancelled))
        #expect(JobLifecycleState.queued.recoveredAfterAppLaunch == .queued)
        #expect(JobLifecycleState.finished(outcome: .completed).recoveredAfterAppLaunch == .finished(outcome: .completed))
    }

    private static func shortName(_ lifecycleState: JobLifecycleState) -> String {
        switch lifecycleState {
        case .queued: "queued"
        case .starting: "starting"
        case .running: "running"
        case .needsYou: "needsYou"
        case .cancelling(let forceStopRequested): "cancelling(\(forceStopRequested))"
        case .finished(.completed): "finished(completed)"
        case .finished(.failed): "finished(failed)"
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

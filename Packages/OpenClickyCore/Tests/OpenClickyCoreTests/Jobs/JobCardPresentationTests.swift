import Foundation
import Testing
@testable import OpenClickyCore

struct JobCardPresentationTests {
    private let creationDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeRecord(title: String = "Report", afterEvents events: [JobLifecycleEvent], at eventDate: Date? = nil) throws -> JobRecord {
        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: title, brief: "Write it.", agentKind: .claudeCode, modelIdentifier: "", createdAt: creationDate)
        for event in events {
            try jobRecord.applyLifecycleEvent(event, at: eventDate ?? creationDate)
        }
        return jobRecord
    }

    private func approvalRequest(_ requestID: String) -> JobApprovalRequest {
        JobApprovalRequest(requestID: requestID, toolName: "WebFetch", displayName: "Fetch", inputSummary: "Read a page", toolInput: .object(["url": .string("https://example.com")]), target: .url("https://example.com"))
    }

    private static let running: [JobLifecycleEvent] = [.slotGranted, .sessionStarted]

    @Test func eachStateOffersItsActions() throws {
        let cases: [([JobLifecycleEvent], [JobCardAction], String)] = [
            ([], [.cancel, .dismiss], "Waiting to start"),
            (Self.running, [.cancel, .dismiss], "Working"),
            (Self.running + [.cancelRequested], [.forceStop, .dismiss], "Stopping…"),
            (Self.running + [.turnFinished(.completed)], [.showDetails, .openFolder, .dismiss], "Done"),
            (Self.running + [.cancelRequested, .turnFinished(.cancelled)], [.resume, .dismiss], "Stopped by you"),
            (Self.running + [.turnFinished(.interrupted(reason: .appStoppedWhileAgentWasWorking))], [.resume, .dismiss], "Interrupted when OpenClicky quit"),
            (Self.running + [.turnFinished(.failed(reason: .agentReportedError(message: "Usage limit reached")))], [.resume, .dismiss], "Usage limit reached"),
        ]
        for (events, expectedActions, expectedStateLine) in cases {
            let card = JobCardPresentation(jobRecord: try makeRecord(afterEvents: events))
            #expect(card.actions == expectedActions)
            #expect(card.stateLine == expectedStateLine)
        }
    }

    // Resume only when the job can resume; a job that can't offers its folder instead.
    @Test func failureThatCantResumeOffersNoResume() throws {
        let card = JobCardPresentation(jobRecord: try makeRecord(afterEvents: Self.running + [.turnFinished(.failed(reason: .recordSaveFailed(detail: "Disk full")))]))
        #expect(card.actions == [.openFolder, .dismiss])
        #expect(card.status == .failed(.recordSaveFailed(detail: "Disk full")))
    }

    // OpenClicky stopped while the agent was starting: Resume asks first.
    @Test func interruptionWhileStartingAsksBeforeResuming() throws {
        let card = JobCardPresentation(jobRecord: try makeRecord(afterEvents: [.slotGranted, .turnFinished(.interrupted(reason: .appStoppedWhileStartingAgent))]))
        #expect(card.actions == [.resumeAfterConfirming, .dismiss])
        #expect(card.status == .interrupted(requiresConfirmationBeforeResume: true))
    }

    @Test func needsYouShowsTheFirstRequestAndHowManyWait() throws {
        let card = JobCardPresentation(jobRecord: try makeRecord(afterEvents: Self.running + [.approvalRequested(approvalRequest("first")), .approvalRequested(approvalRequest("second"))]))
        #expect(card.status == .needsYou(firstPendingRequest: approvalRequest("first"), pendingRequestCount: 2))
        #expect(card.actions == [.allowOnce(requestID: "first"), .deny(requestID: "first"), .cancel, .dismiss])
    }

    @Test func longPlanCollapsesItsTailAndNamesTheCurrentStep() throws {
        var jobRecord = try makeRecord(afterEvents: Self.running)
        let stepCount = JobCardPresentation.maximumVisiblePlanStepCount + 2
        jobRecord.planSteps = (0..<stepCount).map { stepIndex in
            JobPlanStep(text: "Step \(stepIndex)", status: stepIndex < 2 ? .completed : (stepIndex == 2 ? .inProgress : .pending), agentTaskID: "\(stepIndex)")
        }

        let planProgress = try #require(JobCardPresentation(jobRecord: jobRecord).planProgress)

        #expect(planProgress.visibleSteps.count == JobCardPresentation.maximumVisiblePlanStepCount)
        #expect(planProgress.hiddenStepCount == 2)
        #expect(planProgress.completedStepCount == 2)
        #expect(planProgress.totalStepCount == stepCount)
        #expect(planProgress.currentStep?.text == "Step 2")
    }

    // Needs you first, then working, then waiting, then finished; newest first within
    // each; dismissed cards aren't stacked; past the limit they're counted.
    @Test func stackPutsTheMostUrgentFirstAndCountsTheRest() throws {
        let olderFinished = try makeRecord(title: "Older finished", afterEvents: Self.running + [.turnFinished(.completed)], at: creationDate + 1)
        let newerFinished = try makeRecord(title: "Newer finished", afterEvents: Self.running + [.turnFinished(.completed)], at: creationDate + 2)
        let waiting = try makeRecord(title: "Waiting", afterEvents: [])
        let working = try makeRecord(title: "Working", afterEvents: Self.running)
        let needingYou = try makeRecord(title: "Needs you", afterEvents: Self.running + [.approvalRequested(approvalRequest("first"))])
        var dismissed = try makeRecord(title: "Dismissed", afterEvents: Self.running)
        dismissed.isDismissed = true

        let (visibleCards, hiddenCardCount) = JobCardPresentation.cardStack(from: [olderFinished, waiting, dismissed, newerFinished, working, needingYou])

        #expect(visibleCards.map(\.title) == ["Needs you", "Working", "Waiting"])
        #expect(hiddenCardCount == 2)
        let (allCards, _) = JobCardPresentation.cardStack(from: [olderFinished, newerFinished])
        #expect(allCards.map(\.title) == ["Newer finished", "Older finished"])
    }

    // A dismissed card comes back when the job needs the user again: an approval, the
    // end of the turn, or a Resume. Otherwise it stays hidden.
    @Test func dismissedCardReturnsWhenTheJobNeedsTheUser() throws {
        var jobRecord = try makeRecord(afterEvents: Self.running)
        jobRecord.isDismissed = true
        try jobRecord.applyLifecycleEvent(.approvalRequested(approvalRequest("first")), at: creationDate)
        #expect(!jobRecord.isDismissed)

        jobRecord.isDismissed = true
        try jobRecord.applyLifecycleEvent(.approvalAnswered(requestID: "first"), at: creationDate)
        #expect(jobRecord.isDismissed)
        try jobRecord.applyLifecycleEvent(.turnFinished(.completed), at: creationDate)
        #expect(!jobRecord.isDismissed)

        jobRecord.isDismissed = true
        try jobRecord.applyLifecycleEvent(.resumeRequested, at: creationDate)
        #expect(!jobRecord.isDismissed)
    }

    // A follow-up (which the chat agent may have chosen on its own) shows while it
    // waits and for the whole turn that runs it, not just until the model's first answer.
    @Test func followUpShowsWhileItWaitsAndRuns() throws {
        var jobRecord = try makeRecord(afterEvents: Self.running + [.turnFinished(.completed), .resumeRequested])
        try jobRecord.queueFollowUp(message: "Add a section on prices.")
        #expect(JobCardPresentation(jobRecord: jobRecord).followUpMessage == "Add a section on prices.")

        try jobRecord.applyLifecycleEvent(.slotGranted, at: creationDate)
        try jobRecord.applyLifecycleEvent(.sessionStarted, at: creationDate)
        // The model has answered: the turn is no longer unanswered, but still running.
        jobRecord.unansweredTurn = nil
        #expect(JobCardPresentation(jobRecord: jobRecord).followUpMessage == "Add a section on prices.")

        try jobRecord.applyLifecycleEvent(.turnFinished(.completed), at: creationDate)
        #expect(JobCardPresentation(jobRecord: jobRecord).followUpMessage == nil)
        #expect(jobRecord.turnInProgress == nil)

        // The brief isn't a follow-up.
        #expect(JobCardPresentation(jobRecord: try makeRecord(afterEvents: Self.running)).followUpMessage == nil)
    }
}

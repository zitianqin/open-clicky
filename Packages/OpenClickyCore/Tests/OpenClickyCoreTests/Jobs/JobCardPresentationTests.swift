import Foundation
import Testing
@testable import OpenClickyCore

struct JobCardPresentationTests {
    private let creationDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeRecord(title: String = "Report", afterEvents events: [JobLifecycleEvent], at eventDate: Date? = nil) throws -> JobRecord {
        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: title, brief: "Write it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: creationDate)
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

    @Test func awaitingApprovalShowsTheFirstRequestAndHowManyWait() throws {
        let card = JobCardPresentation(jobRecord: try makeRecord(afterEvents: Self.running + [.approvalRequested(approvalRequest("first")), .approvalRequested(approvalRequest("second"))]))
        #expect(card.status == .awaitingApproval(firstPendingRequest: approvalRequest("first"), pendingRequestCount: 2))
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

    // Awaiting approval first, then working, then waiting, then finished; newest first within
    // each; dismissed cards aren't stacked; past the limit they're counted.
    @Test func stackPutsTheMostUrgentFirstAndCountsTheRest() throws {
        let olderFinished = try makeRecord(title: "Older finished", afterEvents: Self.running + [.turnFinished(.completed)], at: creationDate + 1)
        let newerFinished = try makeRecord(title: "Newer finished", afterEvents: Self.running + [.turnFinished(.completed)], at: creationDate + 2)
        let waiting = try makeRecord(title: "Waiting", afterEvents: [])
        let working = try makeRecord(title: "Working", afterEvents: Self.running)
        let needingYou = try makeRecord(title: "Waiting for you", afterEvents: Self.running + [.approvalRequested(approvalRequest("first"))])
        var dismissed = try makeRecord(title: "Dismissed", afterEvents: Self.running)
        dismissed.isDismissed = true

        let (visibleCards, hiddenCardCount) = JobCardPresentation.cardStack(ofStackedCards: JobCardPresentation.stackedCards(from: [olderFinished, waiting, dismissed, newerFinished, working, needingYou]))

        #expect(visibleCards.map(\.title) == ["Waiting for you", "Working", "Waiting"])
        #expect(hiddenCardCount == 2)
        let (allCards, _) = JobCardPresentation.cardStack(ofStackedCards: JobCardPresentation.stackedCards(from: [olderFinished, newerFinished]))
        #expect(allCards.map(\.title) == ["Newer finished", "Older finished"])

        // Expanded, the stack shows every card that isn't dismissed, in the same order.
        let expandedCards = JobCardPresentation.stackedCards(from: [olderFinished, waiting, dismissed, newerFinished, working, needingYou])
        #expect(expandedCards.map(\.title) == ["Waiting for you", "Working", "Waiting", "Newer finished", "Older finished"])
    }

    // A follow-up the chat agent sent on its own must be seen, so it brings a dismissed
    // card back even when the job was already waiting.
    @Test func followUpBringsADismissedCardBack() throws {
        var waitingRecord = try makeRecord(afterEvents: [])
        waitingRecord.isDismissed = true
        try waitingRecord.queueFollowUp(message: "Add a section on prices.")
        #expect(!waitingRecord.isDismissed)
    }

    // Text from the agent (or a page it read) can't hide what an approval reaches: format
    // and control scalars become visible escapes, an address shows its host on its own
    // line, and only pretty-printed JSON keeps its line breaks.
    @Test func approvalTextShowsInvisibleScalars() {
        let reversedAddress = "https://example.com/\u{202E}moc.knab"
        let fetchRequest = JobApprovalRequest(
            requestID: "fetch",
            toolName: "WebFetch",
            displayName: "Fe\u{200B}tch",
            inputSummary: "Read https://example.com/\u{202E}moc.knab\u{2028}now",
            toolInput: .object(["url": .string(reversedAddress), "note": .string("zero\u{200B}width\u{85}next")]),
            target: .url(reversedAddress)
        )
        let fetchText = JobApprovalCardText(approvalRequest: fetchRequest)
        #expect(fetchText.targetLines == ["Host: example.com", "https://example.com/\\u{202E}moc.knab"])
        #expect(fetchText.displayName == "Fe\\u{200B}tch")
        #expect(fetchText.inputSummary == "Read https://example.com/\\u{202E}moc.knab\\u{2028}now")
        #expect(fetchText.rawInputText.contains("\\u{202E}moc.knab"))
        #expect(fetchText.rawInputText.contains("zero\\u{200B}width\\u{0085}next"))
        #expect(fetchText.rawInputText.contains("\n"))
        let rawInputHiddenScalars = fetchText.rawInputText.unicodeScalars.filter { unicodeScalar in
            let generalCategory = unicodeScalar.properties.generalCategory
            return (generalCategory == .format || generalCategory == .control) && unicodeScalar != "\n"
        }
        #expect(rawInputHiddenScalars.isEmpty)

        let unreadableAddressText = JobApprovalCardText(approvalRequest: JobApprovalRequest(
            requestID: "fetch", toolName: "WebFetch", displayName: "Fetch", inputSummary: "", toolInput: .null, target: .url("not an address")
        ))
        #expect(unreadableAddressText.targetLines == ["Host: can't be read, check the full address", "not an address"])

        let commandText = JobApprovalCardText(approvalRequest: JobApprovalRequest(
            requestID: "command", toolName: "Bash", displayName: "Bash", inputSummary: "", toolInput: .null,
            target: .command(commandLine: "echo one\necho two", workingDirectoryPath: "/tmp/\u{200F}job")
        ))
        #expect(commandText.targetLines == ["echo one\\u{000A}echo two", "in /tmp/\\u{200F}job"])

        #expect(JobApprovalCardText.showingInvisibleScalars(in: "plain café") == "plain café")
    }

    // A card shows what the latest turn was refused in any state, escaped like an
    // approval (so a hidden character can't fake the host), with the true count past the
    // kept ones; a turn refused nothing shows no section.
    @Test func refusalsShowEscapedTargetsAndTheirCount() throws {
        #expect(JobCardPresentation(jobRecord: try makeRecord(afterEvents: Self.running)).refusals == nil)

        var jobRecord = try makeRecord(afterEvents: Self.running + [.turnFinished(.completed)])
        let reversedAddress = "https://example.com/\u{202E}moc.knab"
        let firstRefusedActions = [
            JobRefusedAction(toolName: "WebFetch", target: .url(reversedAddress)),
            JobRefusedAction(toolName: "WebSearch", target: .unspecified),
            JobRefusedAction(toolName: "Glob", target: .files(paths: ["/private/tmp/\u{200B}secrets"])),
        ]
        let laterRefusedActions = Array(repeating: JobRefusedAction(toolName: "WebSearch", target: .unspecified), count: JobTurnRefusals.maximumKeptRefusedActionCount)
        jobRecord.latestTurnRefusals = JobTurnRefusals(refusedActions: firstRefusedActions + laterRefusedActions)

        let refusals = try #require(JobCardPresentation(jobRecord: jobRecord).refusals)
        #expect(refusals.refusedActionCount == firstRefusedActions.count + laterRefusedActions.count)
        #expect(refusals.refusedActionTexts.count == JobTurnRefusals.maximumKeptRefusedActionCount)
        #expect(refusals.hiddenRefusedActionCount == firstRefusedActions.count)
        #expect(refusals.refusedActionTexts.first == JobRefusedActionCardText(refusedAction: firstRefusedActions[0]))
        #expect(refusals.refusedActionTexts[0].toolName == "WebFetch")
        #expect(refusals.refusedActionTexts[0].targetLines == ["Host: example.com", "https://example.com/\\u{202E}moc.knab"])
        #expect(refusals.refusedActionTexts[1].targetLines.isEmpty)
        #expect(refusals.refusedActionTexts[2].targetLines == ["/private/tmp/\\u{200B}secrets"])
        // The summary is the turn's own, unaffected.
        #expect(JobCardPresentation(jobRecord: jobRecord).status == .done(finalMessage: nil))
    }

    // The host line names a host only when Foundation and the WHATWG parser the CLI's
    // fetch follows would read the same one (regression: `\\@` read as apple.com).
    @Test func approvalHostIsOnlyNamedWhenUnambiguous() {
        #expect(JobApprovalCardText.unambiguousHost(of: "https://example.com/page?q=1") == "example.com")
        #expect(JobApprovalCardText.unambiguousHost(of: "https://evil.com\\@apple.com/") == nil)
        #expect(JobApprovalCardText.unambiguousHost(of: "https:evil.com") == nil)
        #expect(JobApprovalCardText.unambiguousHost(of: "https:/evil.com") == nil)
        #expect(JobApprovalCardText.unambiguousHost(of: "https://apple.com@evil.com/") == nil)
        #expect(JobApprovalCardText.unambiguousHost(of: "https://user:secret@evil.com/") == nil)
        #expect(JobApprovalCardText.unambiguousHost(of: "https://example.com/caf\u{E9}") == "example.com")
        #expect(JobApprovalCardText.unambiguousHost(of: "https://ex\u{E4}mple.com/") == nil)
        #expect(JobApprovalCardText.unambiguousHost(of: "https://paypaI.com/") == "paypai.com")
        #expect(JobApprovalCardText.unambiguousHost(of: "https://127.0.0.1:8080/") == "127.0.0.1")
        #expect(JobApprovalCardText.unambiguousHost(of: "https://0x7f.1/") == nil)
        #expect(JobApprovalCardText.unambiguousHost(of: "https://2130706433/") == nil)
        #expect(JobApprovalCardText.unambiguousHost(of: "https://0177.0.0.1/") == nil)
        #expect(JobApprovalCardText.unambiguousHost(of: "https://cafe.be/") == "cafe.be")
        // Fullwidth `0x7f.1`, percent-encoded: WHATWG folds it to ASCII and reaches 127.0.0.1.
        #expect(JobApprovalCardText.unambiguousHost(of: "https://%EF%BC%90%EF%BD%98%EF%BC%97%EF%BD%86.%EF%BC%91/") == nil)
        #expect(JobApprovalCardText.unambiguousHost(of: "https://pay%C2%ADpal.com/") == nil)
        #expect(JobApprovalCardText.unambiguousHost(of: "https://en.wikipedia.org/wiki/Caf%C3%A9") == "en.wikipedia.org")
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

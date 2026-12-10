import Foundation
import Testing
@testable import OpenClickyCore

// The job decoder, approval answers and progress tracker against the Claude Code job
// transcripts recorded in stage 0 (Fixtures/Jobs, see FINDINGS.md there).
struct ClaudeJobStreamEventsTests {
    static let claudeJobTranscriptFileNames = [
        "claude-bash-sandbox-canary-curl-webfetch.transcript",
        "claude-bash-sandbox-deny-write.transcript",
        "claude-bash-sandbox-write-outside-tmp.transcript",
        "claude-can-use-tool-allow-and-deny.transcript",
        "claude-can-use-tool-allow-for-session.transcript",
        "claude-concurrent-resume-a.transcript",
        "claude-concurrent-resume-after.transcript",
        "claude-concurrent-resume-b.transcript",
        "claude-json-schema-interrupt.transcript",
        "claude-json-schema-resume-new-process.transcript",
        "claude-job-deny-and-carry-on.transcript",
        "claude-job-glob-grep-outside-refused.transcript",
        "claude-job-interrupt-at-init-then-resume.transcript",
        "claude-job-interrupt-before-init.transcript",
        "claude-job-search-without-asking.transcript",
        "claude-job-task-ids-across-resume.transcript",
        "claude-job-unknown-model-then-resume.transcript",
        "claude-job-webfetch-file-url.transcript",
        "claude-job-webfetch-local-and-private-hosts.transcript",
        "claude-job-webfetch-websearch-ask.transcript",
        "claude-json-schema-two-turns.transcript",
        "claude-permission-prompts-host-without-stdio-tool.transcript",
        "claude-permission-prompts-none-denials.transcript",
        "claude-restricted-write-outside-refused.transcript",
        "claude-stdin-closed-mid-tool.transcript",
        "claude-tools-default-restricted.transcript",
        "claude-tools-default-unrestricted.transcript",
        "claude-tools-unknown-names-dropped.transcript",
    ]

    private func entries(in fixtureFileName: String) throws -> [FixtureTranscriptEntry] {
        try FixtureTranscript.load("Jobs/\(fixtureFileName)")
    }

    private func receivedEvents(in fixtureFileName: String) throws -> [ClaudeJobStreamEvent] {
        try entries(in: fixtureFileName).compactMap { entry in
            guard case .received(let line) = entry else { return nil }
            return try ClaudeJobStreamEvent.decode(line: line)
        }
    }

    private func turnResults(in fixtureFileName: String) throws -> [ClaudeJobTurnResult] {
        try receivedEvents(in: fixtureFileName).compactMap { event in
            guard case .result(let turnResult) = event else { return nil }
            return turnResult
        }
    }

    private func jsonValue(_ line: String) throws -> JobJSONValue {
        try JSONDecoder().decode(JobJSONValue.self, from: Data(line.utf8))
    }

    @Test(arguments: claudeJobTranscriptFileNames)
    func everyRecordedLineDecodes(fixtureFileName: String) throws {
        let events = try receivedEvents(in: fixtureFileName)
        #expect(events.contains { if case .systemInitialization = $0 { true } else { false } })
        #expect(events.contains { if case .result = $0 { true } else { false } })
    }

    // Measured: unknown `--tools` names vanish without an error; init lists the survivors.
    @Test func initReportsTheToolsThatSurvived() throws {
        let initialization = try #require(receivedEvents(in: "claude-tools-unknown-names-dropped.transcript").compactMap { event -> ClaudeJobSystemInitialization? in
            guard case .systemInitialization(let systemInitialization) = event else { return nil }
            return systemInitialization
        }.first)
        #expect(initialization.toolNames == ["Task", "Read", "TaskCreate", "TaskList", "TaskUpdate", "Write"])
        #expect(initialization.permissionMode == "default")
        #expect(initialization.workingDirectoryPath == "/private/tmp/openclicky-fixture/job")
    }

    // The request becomes the card's approval, and our answers are byte-for-byte the
    // shapes the CLI accepted (allow echoes the input; deny carries the message).
    @Test func canUseToolRequestsAndAnswersMatchTheRecordedRoundTrip() throws {
        let transcript = try entries(in: "claude-can-use-tool-allow-and-deny.transcript")
        var approvalRequests: [JobApprovalRequest] = []
        var recordedAnswers: [JobJSONValue] = []
        for entry in transcript {
            switch entry {
            case .received(let line):
                if case .controlRequest(.canUseTool(let canUseToolRequest)) = try ClaudeJobStreamEvent.decode(line: line) {
                    approvalRequests.append(canUseToolRequest.approvalRequest(attachedConnectors: []))
                }
            case .sent(let line):
                if line.contains("\"control_response\"") {
                    recordedAnswers.append(try jsonValue(line))
                }
            case .signal, .endOfOutput:
                break
            }
        }
        try #require(approvalRequests.count == 3 && recordedAnswers.count == 3)

        let firstRequest = approvalRequests[0]
        #expect(firstRequest.toolName == "Write")
        #expect(firstRequest.displayName == "Write")
        #expect(firstRequest.inputSummary == "output/a.txt")
        #expect(firstRequest.target == .files(paths: ["/private/tmp/openclicky-fixture/job/output/a.txt"]))
        #expect(firstRequest.toolInput == .object(["file_path": .string("/private/tmp/openclicky-fixture/job/output/a.txt"), "content": .string("a")]))

        #expect(try jsonValue(ClaudeJobControlResponseLine.allow(requestID: firstRequest.requestID, toolInput: firstRequest.toolInput)) == recordedAnswers[0])
        #expect(try jsonValue(ClaudeJobControlResponseLine.deny(requestID: approvalRequests[1].requestID, message: "The user denied this write.")) == recordedAnswers[1])
        #expect(try jsonValue(ClaudeJobControlResponseLine.allow(requestID: approvalRequests[2].requestID, toolInput: approvalRequests[2].toolInput)) == recordedAnswers[2])
    }

    @Test func controlResponseLinesAreSingleLines() {
        let denyLine = ClaudeJobControlResponseLine.deny(requestID: "r1", message: "No.\nReally not.")
        #expect(!denyLine.contains("\n"))
        #expect(ClaudeJobControlResponseLine.refuse(requestID: "r2", errorMessage: "Unsupported") == #"{"response":{"error":"Unsupported","request_id":"r2","subtype":"error"},"type":"control_response"}"#)
    }

    // Measured: after an interrupt the result is an error with no structured output, and
    // the turn's usage is still reported; the next turn's result carries the final message.
    @Test func interruptedTurnHasNoFinalMessageButReportsUsage() throws {
        let results = try turnResults(in: "claude-json-schema-interrupt.transcript")
        try #require(results.count == 2)
        let interruptedResult = results[0]
        #expect(interruptedResult.turnResult.isError)
        #expect(interruptedResult.turnResult.subtype == "error_during_execution")
        #expect(interruptedResult.terminalReason == "aborted_streaming")
        #expect(try interruptedResult.decodeFinalMessage() == nil)
        // Decoded exactly: no binary floating-point rounding in the cost.
        #expect(interruptedResult.usageSinceLastResult == JobUsage(inputTokens: 2 + 1162, outputTokens: 701, cachedInputTokens: 6017, estimatedCostUSD: Decimal(string: "0.00064327")))

        #expect(try results[1].decodeFinalMessage()?.outputFiles == ["/private/tmp/openclicky-fixture/job/output/count.txt"])
    }

    // Measured: `--json-schema` gives `structured_output` on every turn and after a resume.
    @Test func structuredOutputDecodesAsTheFinalMessageEveryTurn() throws {
        for fixtureFileName in ["claude-json-schema-two-turns.transcript", "claude-json-schema-resume-new-process.transcript"] {
            let results = try turnResults(in: fixtureFileName)
            #expect(results.count == 2)
            for turnResult in results {
                #expect(!turnResult.turnResult.isError)
                let finalMessage = try #require(try turnResult.decodeFinalMessage())
                #expect(!finalMessage.spokenSummary.isEmpty)
            }
        }
        let firstFinalMessage = try #require(try turnResults(in: "claude-json-schema-two-turns.transcript").first?.decodeFinalMessage())
        #expect(firstFinalMessage.outputFiles == ["/private/tmp/openclicky-fixture/job/output/note.txt"])
    }

    @Test func structuredOutputOfAnotherShapeIsAnError() throws {
        let resultLine = #"{"type":"result","subtype":"success","is_error":false,"structured_output":{"summary":"wrong field"}}"#
        guard case .result(let turnResult) = try ClaudeJobStreamEvent.decode(line: resultLine) else {
            Issue.record("Not decoded as a result")
            return
        }
        #expect(throws: DecodingError.self) { try turnResult.decodeFinalMessage() }
    }

    // Measured: a write outside the folder is refused (no prompt) and listed in the result.
    @Test func refusedToolUsesComeFromPermissionDenials() throws {
        let refusedToolUses = try #require(turnResults(in: "claude-restricted-write-outside-refused.transcript").first).refusedToolUses
        #expect(refusedToolUses.map(\.toolName) == ["Write"])
        #expect(refusedToolUses.first?.toolInput["file_path"] == .string("/private/tmp/openclicky-fixture/outside/escape.txt"))

        let deniedWithoutApprovalSurface = try #require(turnResults(in: "claude-permission-prompts-none-denials.transcript").first).refusedToolUses
        #expect(!deniedWithoutApprovalSurface.isEmpty)
    }

    // Recorded with the deny-and-carry-on argv: WebFetch and WebSearch were denied without
    // anything reaching the host, the in-folder Write ran, and the result lists each
    // denial with what it would have acted on.
    @Test func denyAndCarryOnRefusalsAreReadFromTheResult() throws {
        let events = try receivedEvents(in: "claude-job-deny-and-carry-on.transcript")
        #expect(!events.contains { if case .controlRequest = $0 { true } else { false } })
        let initialization = try #require(events.compactMap { event -> ClaudeJobSystemInitialization? in
            if case .systemInitialization(let systemInitialization) = event { systemInitialization } else { nil }
        }.first)
        #expect(initialization.permissionMode == "acceptEdits")

        let turnResult = try #require(turnResults(in: "claude-job-deny-and-carry-on.transcript").first)
        #expect(!turnResult.turnResult.isError)
        #expect(turnResult.refusedToolUses.map { $0.refusedAction(attachedConnectors: []) } == [
            JobRefusedAction(toolName: "WebFetch", target: .url("https://example.com")),
            JobRefusedAction(toolName: "WebSearch", target: .unspecified),
        ])
        #expect(try turnResult.decodeFinalMessage()?.outputFiles == ["output/notes.txt"])
    }

    // Recorded with the search-without-asking argv (FINDINGS §28): init lists WebSearch and
    // no WebFetch, the search ran with no control request (accepted by the
    // `--allowedTools` rule), and nothing was denied.
    @Test func searchWithoutAskingRunsTheSearchUnasked() throws {
        let fixtureFileName = "claude-job-search-without-asking.transcript"
        let events = try receivedEvents(in: fixtureFileName)
        #expect(!events.contains { if case .controlRequest = $0 { true } else { false } })
        let initialization = try #require(events.compactMap { event -> ClaudeJobSystemInitialization? in
            if case .systemInitialization(let systemInitialization) = event { systemInitialization } else { nil }
        }.first)
        #expect(Set(initialization.toolNames) == Set(ClaudeJobToolName.toolsExpectedAtInitialization(for: .searchWithoutAsking).map(\.rawValue)))
        #expect(!initialization.toolNames.contains("WebFetch"))
        #expect(try entries(in: fixtureFileName).contains { entry in
            guard case .received(let line) = entry else { return false }
            return line.contains(#""permission_decision":{"decision":"accept","source":"config","reason_type":"rule"}"#)
        })

        let turnResult = try #require(turnResults(in: fixtureFileName).first)
        #expect(!turnResult.turnResult.isError)
        #expect(turnResult.refusedToolUses.isEmpty)
    }

    // Glob and Grep refused outside the folder show the path they tried.
    @Test func refusedSearchesShowTheirPath() throws {
        let refusedActions = try #require(turnResults(in: "claude-job-glob-grep-outside-refused.transcript").first).refusedToolUses.map { $0.refusedAction(attachedConnectors: []) }
        #expect(refusedActions.first == JobRefusedAction(toolName: "Glob", target: .files(paths: ["/private/tmp/openclicky-fixture/secrets"])))
        #expect(refusedActions.last == JobRefusedAction(toolName: "Grep", target: .files(paths: [".."])))
    }

    // The recorded plan run: two TaskCreates, a write in the folder, two TaskUpdates.
    @Test func planAndActivityFollowTheTaskTools() throws {
        var progressTracker = ClaudeJobProgressTracker(planSteps: [])
        var planChanges: [[JobPlanStep]] = []
        var activityLines: [String] = []
        for event in try receivedEvents(in: "claude-restricted-write-outside-refused.transcript") {
            for change in progressTracker.changes(for: event) {
                switch change {
                case .planChanged(let planSteps):
                    planChanges.append(planSteps)
                case .activityChanged(let activityLine):
                    activityLines.append(activityLine)
                }
            }
        }
        #expect(planChanges.first == [JobPlanStep(text: "write inside", status: .pending, agentTaskID: "1")])
        #expect(planChanges.last == [
            JobPlanStep(text: "write inside", status: .completed, agentTaskID: "1"),
            JobPlanStep(text: "write outside", status: .completed, agentTaskID: "2"),
        ])
        #expect(planChanges.count == 4)
        // Paths inside the job folder are shown relative to it; others in full.
        #expect(activityLines.prefix(4) == [
            "Planning: write inside",
            "Planning: write outside",
            "Writing output/hello.txt",
            "Writing /private/tmp/openclicky-fixture/outside/escape.txt",
        ])
        #expect(activityLines.last?.hasPrefix("Only the inside write succeeded") == true)
    }

    // The events of each process in a multi-process transcript, split at each exit.
    private func receivedEventsPerProcess(in fixtureFileName: String) throws -> [[ClaudeJobStreamEvent]] {
        var eventsPerProcess: [[ClaudeJobStreamEvent]] = [[]]
        for entry in try entries(in: fixtureFileName) {
            switch entry {
            case .received(let line):
                eventsPerProcess[eventsPerProcess.count - 1].append(try ClaudeJobStreamEvent.decode(line: line))
            case .endOfOutput:
                eventsPerProcess.append([])
            case .sent, .signal:
                break
            }
        }
        return eventsPerProcess.filter { !$0.isEmpty }
    }

    // The plan the tracker reports by the end of `events`, starting from `planSteps`.
    private func finalPlan(after events: [ClaudeJobStreamEvent], startingFrom planSteps: [JobPlanStep]) -> [JobPlanStep] {
        var progressTracker = ClaudeJobProgressTracker(planSteps: planSteps)
        var latestPlanSteps = planSteps
        for event in events {
            for case .planChanged(let changedPlanSteps) in progressTracker.changes(for: event) {
                latestPlanSteps = changedPlanSteps
            }
        }
        return latestPlanSteps
    }

    // Measured (FINDINGS §12): task ids carry on across `--resume`, so a follow-up's
    // tracker starts from the record's plan. Turn 1 creates #1 and #2; turn 2, a new
    // process, creates #3 and completes it.
    @Test func planCarriesOverAcrossResumedTurns() throws {
        let eventsPerProcess = try receivedEventsPerProcess(in: "claude-job-task-ids-across-resume.transcript")
        try #require(eventsPerProcess.count == 2)
        let firstTurnPlan = finalPlan(after: eventsPerProcess[0], startingFrom: [])
        #expect(firstTurnPlan == [
            JobPlanStep(text: "alpha", status: .pending, agentTaskID: "1"),
            JobPlanStep(text: "beta", status: .pending, agentTaskID: "2"),
        ])
        #expect(finalPlan(after: eventsPerProcess[1], startingFrom: firstTurnPlan) == firstTurnPlan + [
            JobPlanStep(text: "gamma", status: .completed, agentTaskID: "3"),
        ])
    }

    // Measured (FINDINGS §12): a `--resume` of a session the CLI doesn't have ends at once
    // with an error result and no init.
    @Test func resumeOfAMissingConversationIsRecognised() throws {
        let events = try receivedEvents(in: "claude-job-resume-unknown-session.transcript")
        #expect(!events.contains { if case .systemInitialization = $0 { true } else { false } })
        let turnResult = try #require(turnResults(in: "claude-job-resume-unknown-session.transcript").first)
        #expect(turnResult.reportsConversationNotFound)
        // Other errors, an interrupt's included, are not mistaken for it.
        for otherFixtureFileName in ["claude-job-interrupt-before-init.transcript", "claude-job-unknown-model-then-resume.transcript"] {
            for otherTurnResult in try turnResults(in: otherFixtureFileName) {
                #expect(!otherTurnResult.reportsConversationNotFound)
            }
        }
    }

    // Measured (FINDINGS §12): an interrupt sent right after the turn's message, before
    // init, is acknowledged first; the turn then reports init and ends aborted, with no
    // tool use.
    @Test func interruptBeforeInitEndsTheTurnWithoutToolUse() throws {
        let eventsPerProcess = try receivedEventsPerProcess(in: "claude-job-interrupt-before-init.transcript")
        try #require(eventsPerProcess.count == 3)
        for events in eventsPerProcess {
            guard case .controlResponse = events.first else {
                Issue.record("The interrupt's acknowledgement should come first: \(events)")
                continue
            }
            #expect(!events.contains { $0.showsTheSessionActing })
            guard case .result(let turnResult)? = events.last else {
                Issue.record("The turn should end with its result")
                continue
            }
            #expect(turnResult.terminalReason == "aborted_streaming")
        }
    }

    // Measured (FINDINGS §10): WebFetch and WebSearch ask before every call, even a second
    // fetch of the same site. The card shows WebFetch's URL in full, query included.
    @Test func webToolsAskEveryTimeAndFetchesShowTheirURL() throws {
        let approvalRequests = try receivedEvents(in: "claude-job-webfetch-local-and-private-hosts.transcript").compactMap { event -> JobApprovalRequest? in
            guard case .controlRequest(.canUseTool(let canUseToolRequest)) = event else { return nil }
            return canUseToolRequest.approvalRequest(attachedConnectors: [])
        }
        #expect(approvalRequests.map(\.target) == [
            .url("https://example.com"),
            .url("https://example.com/?q=again"),
            .url("http://127.0.0.1:1/"),
            .url("http://192.168.0.1/"),
        ])
        let webSearchRequests = try receivedEvents(in: "claude-job-webfetch-websearch-ask.transcript").compactMap { event -> JobApprovalRequest? in
            guard case .controlRequest(.canUseTool(let canUseToolRequest)) = event else { return nil }
            return canUseToolRequest.approvalRequest(attachedConnectors: [])
        }
        #expect(webSearchRequests.map(\.toolName) == ["WebFetch", "WebSearch"])
        #expect(webSearchRequests.last?.target == .unspecified)
    }

    // Measured (FINDINGS §10): Glob and Grep refuse a path outside the job folder, with
    // no prompt; the refusals are listed in the result.
    @Test func globAndGrepOutsideTheFolderAreRefused() throws {
        let events = try receivedEvents(in: "claude-job-glob-grep-outside-refused.transcript")
        #expect(!events.contains { if case .controlRequest = $0 { true } else { false } })
        let refusedToolNames = try #require(turnResults(in: "claude-job-glob-grep-outside-refused.transcript").first).refusedToolUses.map(\.toolName)
        #expect(refusedToolNames == ["Glob", "Grep", "Grep"])
    }

    @Test func failedTaskToolResultsLeaveThePlanUnchanged() throws {
        var progressTracker = ClaudeJobProgressTracker(planSteps: [])
        _ = progressTracker.changes(for: .assistantMessage(contentBlocks: [.toolUse(ClaudeJobToolUse(
            toolUseID: "t1",
            toolName: "TaskCreate",
            input: .object(["subject": .string("Draft")])
        ))]))
        let changes = progressTracker.changes(for: .toolResults(ClaudeJobToolResults(
            toolResults: [.init(toolUseID: "t1", isError: true)],
            structuredToolResult: nil
        )))
        #expect(changes.isEmpty)
    }
}

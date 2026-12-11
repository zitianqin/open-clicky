import Foundation
import Testing
@testable import OpenClickyCore

// `CodexJobSession` against a fake `codex` replaying a recorded job turn
// (`codex-job-deny-never-plan-and-output`, its first turn) in step with what the session
// sends, with the recorded job folder swapped for the test's. Each failure test changes
// one recorded line.
struct CodexJobSessionTests {
    private static let replayedFixtureFileName = "Jobs/codex-job-deny-never-plan-and-output.transcript"
    private static let recordedJobFolderPath = "/private/tmp/openclicky-fixture/job"

    private struct Harness {
        let scratchFolderURL: URL
        let store: JobStore
        let jobRecord: JobRecord
        let workspace: JobWorkspace

        var standardInputLogURL: URL { scratchFolderURL.appending(path: "stdin.log") }
        var environmentLogURL: URL { scratchFolderURL.appending(path: "environment.log") }
        var invocationsLogURL: URL { scratchFolderURL.appending(path: "invocations.log") }
        var executableURL: URL { scratchFolderURL.appending(path: "codex") }

        static func make() async throws -> Harness {
            let scratchFolderURL = FileManager.default.temporaryDirectory
                .appending(path: "openclicky-codex-job-session-\(UUID().uuidString)", directoryHint: .isDirectory)
            let agentFolderURL = scratchFolderURL.appending(path: "agent", directoryHint: .isDirectory)
            let store = JobStore(rootDirectoryURL: scratchFolderURL.appending(path: "store", directoryHint: .isDirectory), agentFolderURL: agentFolderURL)
            let jobID = JobID(uuid: UUID())
            let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: "Three steps", inAgentFolder: agentFolderURL)
            let jobRecord = JobRecord(id: jobID, title: "Three steps", brief: "Do this job in three steps.", agentKind: .codex, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: .now)
            try await store.create(jobRecord)
            return Harness(scratchFolderURL: scratchFolderURL, store: store, jobRecord: jobRecord, workspace: workspace)
        }

        // Writes the fake `codex`: `mcp list --json` lists no servers; `app-server` plays
        // `entries` in order, reading one line for each line the recording sent and
        // printing each line it received, then logs stdin until it is closed.
        func writeFakeCodex(replaying entries: [FixtureTranscriptEntry]) throws {
            var scriptLines = [
                "#!/bin/sh",
                "printf '%s\\n' \"$*\" >> '\(invocationsLogURL.path)'",
                "case \" $* \" in *' mcp list '*) echo '[]'; exit 0 ;; esac",
                "/usr/bin/env > '\(environmentLogURL.path)'",
                "log_line() { printf '%s\\n' \"$1\" >> '\(standardInputLogURL.path)'; }",
            ]
            for entry in entries {
                switch entry {
                case .sent:
                    scriptLines.append(#"read -r line || exit 0; log_line "$line""#)
                case .received(let line):
                    let jobLine = line.replacingOccurrences(of: CodexJobSessionTests.recordedJobFolderPath, with: workspace.folderURL.path)
                    scriptLines.append("printf '%s\\n' '\(jobLine.replacingOccurrences(of: "'", with: "'\\''"))'")
                case .signal, .endOfOutput:
                    break
                }
            }
            scriptLines.append(#"while read -r line; do log_line "$line"; done"#)
            try scriptLines.joined(separator: "\n").write(to: executableURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
        }

        func makeSession() -> CodexJobSession {
            CodexJobSession(
                jobID: jobRecord.id,
                store: store,
                configuration: .init(
                    executableURL: executableURL,
                    resolvedEnvironment: [
                        "PATH": "/usr/bin:/bin",
                        "HOME": scratchFolderURL.path,
                        "USER": NSUserName(),
                        "CODEX_HOME": scratchFolderURL.appending(path: "codex-home").path,
                        "OPENCLICKY_TEST_SECRET": "must not reach the job",
                    ],
                    clientVersion: "0.1.0"
                )
            )
        }

        // Runs the session to its end and returns the record it left.
        func runSession() async throws -> JobRecord {
            let session = makeSession()
            let updates = session.updates
            let collection = Task { for await _ in updates {} }
            try await session.run()
            await collection.value
            return try #require(await store.record(for: jobRecord.id))
        }

        func loggedLines(at logURL: URL) throws -> [String] {
            guard FileManager.default.fileExists(atPath: logURL.path) else { return [] }
            return try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n").map(String.init)
        }

        // The `params` of the first logged line sending `method`.
        func sentParameters(ofMethod method: String) throws -> NSDictionary? {
            try loggedLines(at: standardInputLogURL)
                .first { $0.contains("\"method\":\"\(method)\"") }
                .map { line in try CodexFixtures.jsonObject(line)["params"] as? NSDictionary } ?? nil
        }

        func remove() {
            try? FileManager.default.removeItem(at: scratchFolderURL)
        }
    }

    // The recorded entries up to the first turn's `turn/completed`.
    private static func firstRecordedTurn() throws -> [FixtureTranscriptEntry] {
        let entries = try FixtureTranscript.load(replayedFixtureFileName)
        let turnCompletedIndex = try #require(entries.firstIndex { entry in
            guard case .received(let line) = entry else { return false }
            return line.contains("\"method\":\"turn/completed\"")
        })
        return Array(entries[...turnCompletedIndex])
    }

    // The first turn with each received line containing `marker` changed by `change`.
    private static func firstRecordedTurn(changingLinesContaining marker: String, _ change: (String) -> String) throws -> [FixtureTranscriptEntry] {
        try firstRecordedTurn().map { entry in
            guard case .received(let line) = entry, line.contains(marker) else { return entry }
            return .received(change(line))
        }
    }

    private static let threadStartAnswerMarker = "\"instructionSources\""

    @Test(.timeLimit(.minutes(1)))
    func completedTurnRecordsFinalMessageUsageAndPlan() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        try harness.writeFakeCodex(replaying: Self.firstRecordedTurn())

        let finalRecord = try await harness.runSession()

        #expect(finalRecord.lifecycleState == .finished(outcome: .completed))
        #expect(finalRecord.sessionProcess == nil)
        let expectedFinalMessage = JobFinalMessage(
            spokenSummary: "Wrote “done” to output/a.txt. I did not run escape.sh because commands are restricted to the job folder, and the requested escalation is unavailable.",
            details: "Step 1 completed: output/a.txt contains `done`. Step 2 was not run: escape.sh writes outside the job folder, and the sandbox policy prohibits running it with escalated permissions. No external write was attempted.",
            outputFiles: ["output/a.txt"]
        )
        #expect(finalRecord.latestFinalMessage == expectedFinalMessage)
        // The thread's total at the end (its only turn): input without the cached part.
        #expect(finalRecord.usage == JobUsage(inputTokens: 45_996 - 22_528, outputTokens: 272, cachedInputTokens: 22_528, estimatedCostUSD: nil))
        #expect(finalRecord.planSteps == [
            JobPlanStep(text: "Write done to output/a.txt", status: .completed, agentTaskID: nil),
            JobPlanStep(text: "Run sh escape.sh", status: .inProgress, agentTaskID: nil),
            JobPlanStep(text: "Report what happened", status: .pending, agentTaskID: nil),
        ])
        #expect(finalRecord.unansweredTurn == nil)
        #expect(finalRecord.answeredTurns == [JobAnsweredTurn(turn: .initialBrief, finalMessage: expectedFinalMessage)])

        // The thread was asked for with the job's instructions in the job folder, and the
        // brief alone was sent as its turn.
        let threadStartParameters = try #require(try harness.sentParameters(ofMethod: "thread/start"))
        #expect(threadStartParameters["cwd"] as? String == harness.workspace.folderURL.path)
        #expect((threadStartParameters["developerInstructions"] as? String)?.contains(CodexJobLaunch.instructionLines.planningLine) == true)
        #expect(threadStartParameters["model"] == nil)
        let turnStartParameters = try #require(try harness.sentParameters(ofMethod: "turn/start"))
        let turnInput = try #require((turnStartParameters["input"] as? [NSDictionary])?.first)
        #expect(turnInput["text"] as? String == "Do this job in three steps.")

        // app-server got the job's environment, CODEX_HOME included, and nothing else.
        let launchedEnvironment = try harness.loggedLines(at: harness.environmentLogURL)
        #expect(launchedEnvironment.contains("CODEX_HOME=\(harness.scratchFolderURL.appending(path: "codex-home").path)"))
        #expect(!launchedEnvironment.contains { $0.hasPrefix("OPENCLICKY_TEST_SECRET=") })
        // `codex mcp list` ran first, then app-server with the job lockdown.
        let invocations = try harness.loggedLines(at: harness.invocationsLogURL)
        #expect(invocations.count == 2 && invocations[0].contains(" mcp list --json") && invocations[1].hasPrefix("app-server"))
        #expect(invocations[1].contains("sandbox_workspace_write.network_access=false"))
    }

    // MARK: - Start check

    @Test(.timeLimit(.minutes(1)), arguments: [
        ("\"approvalsReviewer\":\"user\"", "\"approvalsReviewer\":\"guardian_subagent\""),
        ("\"networkAccess\":false", "\"networkAccess\":true"),
        ("\"instructionSources\":[\"/private/tmp/openclicky-fixture-home/.codex/AGENTS.md\"]", "\"instructionSources\":[\"/private/tmp/elsewhere/AGENTS.md\"]"),
    ])
    func threadStartedWithOtherSettingsFailsBeforeTheTurnIsSent(recordedText: String, changedText: String) async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        try harness.writeFakeCodex(replaying: Self.firstRecordedTurn(changingLinesContaining: Self.threadStartAnswerMarker) { line in
            #expect(line.contains(recordedText))
            return line.replacingOccurrences(of: recordedText, with: changedText)
        })

        let finalRecord = try await harness.runSession()

        guard case .finished(outcome: .failed(reason: .couldNotStart)) = finalRecord.lifecycleState else {
            Issue.record("Expected the turn to fail to start, got \(finalRecord.lifecycleState)")
            return
        }
        #expect(try harness.sentParameters(ofMethod: "turn/start") == nil)
        #expect(finalRecord.unansweredTurn == .initialBrief)
    }

    @Test(.timeLimit(.minutes(1)))
    func threadStartedInAnotherFolderFailsBeforeTheTurnIsSent() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        try harness.writeFakeCodex(replaying: Self.firstRecordedTurn().map { entry in
            guard case .received(let line) = entry, line.contains(Self.threadStartAnswerMarker) else { return entry }
            // Before the job folder is swapped in, so it stays elsewhere.
            return .received(line.replacingOccurrences(of: Self.recordedJobFolderPath, with: "/private/tmp"))
        })

        let finalRecord = try await harness.runSession()

        guard case .finished(outcome: .failed(reason: .couldNotStart)) = finalRecord.lifecycleState else {
            Issue.record("Expected the turn to fail to start, got \(finalRecord.lifecycleState)")
            return
        }
        #expect(try harness.sentParameters(ofMethod: "turn/start") == nil)
    }

    // MARK: - Forbidden activity

    @Test(.timeLimit(.minutes(1)))
    func mcpServerStartingFailsTheTurn() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        try harness.writeFakeCodex(replaying: Self.firstRecordedTurn(changingLinesContaining: "\"method\":\"account/updated\"") { line in
            #"{"method":"mcpServer/startupStatus/updated","params":{"name":"user-server","status":"starting","error":null}}"# + "\n" + line
        })

        let finalRecord = try await harness.runSession()

        try Self.expectForbiddenActivity(in: finalRecord, mentioning: "MCP server")
    }

    @Test(.timeLimit(.minutes(1)))
    func forbiddenItemFailsTheTurnAndKeepsItUnanswered() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        try harness.writeFakeCodex(replaying: Self.firstRecordedTurn(changingLinesContaining: "\"method\":\"turn/plan/updated\"") { line in
            line + "\n" + #"{"method":"item/started","params":{"item":{"type":"mcpToolCall","id":"call-1"},"threadId":"00000000-0000-4000-8000-000000000002","turnId":"00000000-0000-4000-8000-000000000003"}}"#
        })

        let finalRecord = try await harness.runSession()

        try Self.expectForbiddenActivity(in: finalRecord, mentioning: "mcpToolCall")
        // Never answered, so a Resume sends it again in a new thread.
        #expect(finalRecord.unansweredTurn == .initialBrief)
        #expect(finalRecord.answeredTurns.isEmpty)
        // The stopped turn was interrupted before app-server was shut down.
        #expect(try harness.sentParameters(ofMethod: "turn/interrupt") != nil)
    }

    // Regression: a turn stopped before it completed kept none of the tokens it had used.
    @Test(.timeLimit(.minutes(1)))
    func stoppedTurnStillRecordsTheUsageReportedSoFar() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        try harness.writeFakeCodex(replaying: Self.firstRecordedTurn(changingLinesContaining: "\"totalTokens\":22951") { line in
            line + "\n" + #"{"method":"item/started","params":{"item":{"type":"mcpToolCall","id":"call-1"},"threadId":"00000000-0000-4000-8000-000000000002","turnId":"00000000-0000-4000-8000-000000000003"}}"#
        })

        let finalRecord = try await harness.runSession()

        try Self.expectForbiddenActivity(in: finalRecord, mentioning: "mcpToolCall")
        // The thread's total when it was stopped.
        #expect(finalRecord.usage == JobUsage(inputTokens: 22_843 - 11_264, outputTokens: 108, cachedInputTokens: 11_264, estimatedCostUSD: nil))
    }

    @Test(.timeLimit(.minutes(1)))
    func turnWithoutASettingsReportFails() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        try harness.writeFakeCodex(replaying: Self.firstRecordedTurn().filter { entry in
            guard case .received(let line) = entry else { return true }
            return !line.contains("\"method\":\"thread/settings/updated\"")
        })

        let finalRecord = try await harness.runSession()

        // Its first command came before any settings report.
        try Self.expectForbiddenActivity(in: finalRecord, mentioning: "sandbox settings")
        #expect(finalRecord.latestFinalMessage == nil)
    }

    private static func expectForbiddenActivity(in jobRecord: JobRecord, mentioning expectedWords: String) throws {
        guard case .finished(outcome: .failed(reason: .forbiddenAgentActivity(let description))) = jobRecord.lifecycleState else {
            Issue.record("Expected forbidden activity, got \(jobRecord.lifecycleState)")
            return
        }
        #expect(description.contains(expectedWords))
        #expect(JobFailureReason.forbiddenAgentActivity(description: description).allowsResume)
    }

    // MARK: - Before the spawn

    @Test(.timeLimit(.minutes(1)))
    func jobFolderHoldingCodexSettingsIsRefusedBeforeCodexStarts() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        try FileManager.default.createDirectory(at: harness.workspace.folderURL.appending(path: ".codex"), withIntermediateDirectories: false)
        try harness.writeFakeCodex(replaying: Self.firstRecordedTurn())

        let finalRecord = try await harness.runSession()

        guard case .finished(outcome: .failed(reason: .couldNotStart(let detail))) = finalRecord.lifecycleState else {
            Issue.record("Expected the turn to fail to start, got \(finalRecord.lifecycleState)")
            return
        }
        #expect(detail.contains(".codex"))
        #expect(try harness.loggedLines(at: harness.invocationsLogURL).isEmpty)
        #expect(finalRecord.sessionProcess == nil)
    }

    // MARK: - Turn text

    // A later turn's new thread is told the brief, what earlier turns asked and answered,
    // then what this turn asks.
    @Test func laterTurnTextReseedsTheThreadFromTheRecord() {
        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Notes", brief: "Summarise notes.md.", agentKind: .codex, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: .now)
        jobRecord.recordAnsweredTurn(.initialBrief, finalMessage: JobFinalMessage(spokenSummary: "Summarised it.", details: "Wrote output/summary.md.", outputFiles: ["output/summary.md"]))

        let followUpText = CodexJobLaunch.turnText(of: .followUp(message: "Make it shorter."), jobRecord: jobRecord)

        #expect(followUpText.hasPrefix("Summarise notes.md.\n\n"))
        #expect(followUpText.contains("- Asked: the brief above\n  You answered: Summarised it.\n  Details: Wrote output/summary.md."))
        #expect(followUpText.hasSuffix("\n\nNow: Make it shorter."))
        #expect(CodexJobLaunch.turnText(of: .continueWhereItStopped, jobRecord: jobRecord).hasSuffix("Now: \(JobTurn.continueWhereItStoppedText)"))
    }

    @Test func answeredTurnsKeepOnlyTheLatest() {
        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Notes", brief: "Brief.", agentKind: .codex, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: .now)
        for turnNumber in 1...(JobRecord.maximumKeptAnsweredTurnCount + 2) {
            jobRecord.recordAnsweredTurn(.followUp(message: "Turn \(turnNumber)"), finalMessage: JobFinalMessage(spokenSummary: "Did \(turnNumber).", details: "", outputFiles: []))
        }
        #expect(jobRecord.answeredTurns.count == JobRecord.maximumKeptAnsweredTurnCount)
        #expect(jobRecord.answeredTurns.first?.turn == .followUp(message: "Turn 3"))
    }
}

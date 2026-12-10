import Foundation
import Testing
@testable import OpenClickyCore

// A shell script standing in for `claude`: it prints scripted stream-json lines and logs
// what the session sends, so a test can drive a whole turn through the real process
// plumbing. Each script reads the turn's user message first. The job's environment is
// minimal, so the logs' absolute paths are baked into the script rather than passed in.
// Every printed line has `sessionIDPlaceholder` replaced by the session id the script
// was given (`--session-id` or `--resume`), since a new session's id is made per spawn.
private struct FakeClaudeJobCLI {
    let scratchFolderURL: URL
    let executableURL: URL

    var argumentsLogURL: URL { scratchFolderURL.appending(path: "arguments.log") }
    var standardInputLogURL: URL { scratchFolderURL.appending(path: "stdin.log") }
    var environmentLogURL: URL { scratchFolderURL.appending(path: "environment.log") }

    init(in scratchFolderURL: URL, scriptBody: String) throws {
        self.scratchFolderURL = scratchFolderURL
        executableURL = scratchFolderURL.appending(path: "claude")
        let script = """
            #!/bin/sh
            printf '%s\\n' "$@" > '\(scratchFolderURL.appending(path: "arguments.log").path)'
            /usr/bin/env > '\(scratchFolderURL.appending(path: "environment.log").path)'
            log_line() { printf '%s\\n' "$1" >> '\(scratchFolderURL.appending(path: "stdin.log").path)'; }
            session_id=''
            previous_argument=''
            for argument in "$@"; do
                case "$previous_argument" in --session-id|--resume) session_id="$argument" ;; esac
                previous_argument="$argument"
            done
            read -r turn_line; log_line "$turn_line"
            \(scriptBody)
            """
        try script.write(to: executableURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
    }

    func loggedLines(at logURL: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: logURL.path) else { return [] }
        return try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    static let sessionIDPlaceholder = "SESSION_ID_FROM_ARGUMENTS"

    // A shell line printing `jsonLine` on stdout, with the session id filled in.
    static func emit(_ jsonLine: String) -> String {
        "printf '%s\\n' '\(jsonLine.replacingOccurrences(of: "'", with: "'\\''"))' | sed \"s/\(sessionIDPlaceholder)/$session_id/g\""
    }

    // The value after `flag` in the logged arguments.
    func loggedArgument(after flag: String) throws -> String? {
        let arguments = try loggedLines(at: argumentsLogURL)
        guard let flagIndex = arguments.firstIndex(of: flag), arguments.indices.contains(flagIndex + 1) else { return nil }
        return arguments[flagIndex + 1]
    }

    // Logs every further stdin line until the session closes stdin.
    static let logStandardInputUntilClosed = #"while read -r line; do log_line "$line"; done"#

    static func initialization(workingDirectoryPath: String, sessionID: String, toolNames: [String] = allExpectedToolNames, permissionMode: String = "acceptEdits") -> String {
        let quotedToolNames = toolNames.map { "\"\($0)\"" }.joined(separator: ",")
        return #"{"type":"system","subtype":"init","cwd":"\#(workingDirectoryPath)","session_id":"\#(sessionID)","tools":[\#(quotedToolNames)],"permissionMode":"\#(permissionMode)","model":"claude-haiku-5-5"}"#
    }

    static let allExpectedToolNames = ClaudeJobToolName.allCases.map(\.rawValue)

    static let assistantText = #"{"type":"assistant","message":{"content":[{"type":"text","text":"On it."}]}}"#

    // Logs stdin in the background, so the script can go on ignoring everything.
    static let logStandardInputInTheBackground = #"(while read -r line; do log_line "$line"; done) <&0 &"#

    static func successfulResult(spokenSummary: String) -> String {
        #"{"type":"result","subtype":"success","is_error":false,"result":"{}","structured_output":{"spokenSummary":"\#(spokenSummary)","details":"Wrote output/hello.txt.","outputFiles":["output/hello.txt"]},"terminal_reason":"completed","permission_denials":[],"model_usage_since_last_result":{"claude-haiku-5-5":{"inputTokens":10,"outputTokens":20,"cacheReadInputTokens":30,"cacheCreationInputTokens":5,"costUSD":0.0125}}}"#
    }

    static let interruptedResult = #"{"type":"result","subtype":"error_during_execution","is_error":true,"result":null,"structured_output":null,"terminal_reason":"aborted_streaming","errors":[],"permission_denials":[],"model_usage_since_last_result":{}}"#

    static func canUseToolRequest(requestID: String, filePath: String) -> String {
        #"{"type":"control_request","request_id":"\#(requestID)","request":{"subtype":"can_use_tool","tool_name":"Write","display_name":"Write","input":{"file_path":"\#(filePath)","content":"hi","mode":100},"description":"output/hello.txt","permission_suggestions":[],"tool_use_id":"toolu_1"}}"#
    }
}

struct ClaudeJobSessionTests {
    private struct Harness {
        let scratchFolderURL: URL
        let storeRootURL: URL
        let store: JobStore
        let jobRecord: JobRecord
        let workspace: JobWorkspace

        static func make() async throws -> Harness {
            let scratchFolderURL = FileManager.default.temporaryDirectory
                .appending(path: "openclicky-claude-job-session-\(UUID().uuidString)", directoryHint: .isDirectory)
            let storeRootURL = scratchFolderURL.appending(path: "store", directoryHint: .isDirectory)
            let agentFolderURL = scratchFolderURL.appending(path: "agent", directoryHint: .isDirectory)
            let store = JobStore(rootDirectoryURL: storeRootURL, agentFolderURL: agentFolderURL)
            let jobID = JobID(uuid: UUID())
            let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: "Hello file", inAgentFolder: agentFolderURL)
            let jobRecord = JobRecord(id: jobID, title: "Hello file", brief: "Write hello.", agentKind: .claudeCode, modelIdentifier: "haiku", createdAt: .now)
            try await store.create(jobRecord)
            return Harness(scratchFolderURL: scratchFolderURL, storeRootURL: storeRootURL, store: store, jobRecord: jobRecord, workspace: workspace)
        }

        // The path the CLI reports as its cwd: the workspace with links resolved.
        var reportedWorkingDirectoryPath: String {
            workspace.folderURL.resolvingSymlinksInPath().path
        }

        // The `system/init` line of the session asked for.
        func initialization(toolNames: [String] = FakeClaudeJobCLI.allExpectedToolNames, permissionMode: String = "acceptEdits") -> String {
            FakeClaudeJobCLI.initialization(workingDirectoryPath: reportedWorkingDirectoryPath, sessionID: FakeClaudeJobCLI.sessionIDPlaceholder, toolNames: toolNames, permissionMode: permissionMode)
        }

        func makeFakeCLI(scriptBody: String) throws -> FakeClaudeJobCLI {
            try FakeClaudeJobCLI(in: scratchFolderURL, scriptBody: scriptBody)
        }

        func makeSession(for fakeCLI: FakeClaudeJobCLI) -> ClaudeJobSession {
            ClaudeJobSession(
                jobID: jobRecord.id,
                store: store,
                configuration: .init(
                    executableURL: fakeCLI.executableURL,
                    resolvedEnvironment: [
                        "PATH": "/usr/bin:/bin",
                        "HOME": scratchFolderURL.path,
                        "USER": NSUserName(),
                        "OPENCLICKY_TEST_SECRET": "must not reach the job",
                    ]
                )
            )
        }

        func finalRecord() async throws -> JobRecord {
            try #require(await store.record(for: jobRecord.id))
        }

        func remove() {
            try? FileManager.default.removeItem(at: scratchFolderURL)
        }
    }

    // Collects updates in the background and lets a test wait for one, without timers.
    private actor UpdateCollector {
        private(set) var updates: [JobSessionUpdate] = []
        private var waiters: [(predicate: @Sendable (JobSessionUpdate) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

        func collect(from updateStream: AsyncStream<JobSessionUpdate>) async {
            for await update in updateStream {
                updates.append(update)
                let (satisfiedWaiters, remainingWaiters) = (waiters.filter { $0.predicate(update) }, waiters.filter { !$0.predicate(update) })
                waiters = remainingWaiters
                for satisfiedWaiter in satisfiedWaiters {
                    satisfiedWaiter.continuation.resume()
                }
            }
        }

        func waitForUpdate(where predicate: @escaping @Sendable (JobSessionUpdate) -> Bool) async {
            if updates.contains(where: predicate) { return }
            await withCheckedContinuation { continuation in
                waiters.append((predicate, continuation))
            }
        }
    }

    private static func isLifecycleState(_ isWantedState: @escaping @Sendable (JobLifecycleState) -> Bool) -> @Sendable (JobSessionUpdate) -> Bool {
        { update in
            guard case .recordChanged(let jobRecord) = update else { return false }
            return isWantedState(jobRecord.lifecycleState)
        }
    }

    private func startRunning(_ session: ClaudeJobSession) async -> (collector: UpdateCollector, collection: Task<Void, Never>, run: Task<Void, any Error>) {
        let collector = UpdateCollector()
        let updates = session.updates
        let collection = Task { await collector.collect(from: updates) }
        let run = Task { try await session.run() }
        return (collector, collection, run)
    }

    @Test(.timeLimit(.minutes(1)))
    func successfulTurnRecordsPlanUsageAndFinalMessage() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let workingDirectoryPath = harness.reportedWorkingDirectoryPath
        let toolNamesWithoutWebSearch = FakeClaudeJobCLI.allExpectedToolNames.filter { $0 != "WebSearch" }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization(toolNames: toolNamesWithoutWebSearch)),
            FakeClaudeJobCLI.emit(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"TaskCreate","input":{"subject":"Write hello","description":"d"}}]}}"#),
            FakeClaudeJobCLI.emit(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"Task #1 created successfully: Write hello"}]},"tool_use_result":{"task":{"id":"1","subject":"Write hello"}}}"#),
            FakeClaudeJobCLI.emit(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"Write","input":{"file_path":"\#(workingDirectoryPath)/output/hello.txt","content":"hello"}}]}}"#),
            FakeClaudeJobCLI.emit(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":"File created"}]}}"#),
            FakeClaudeJobCLI.emit(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t3","name":"TaskUpdate","input":{"taskId":"1","status":"completed"}}]}}"#),
            FakeClaudeJobCLI.emit(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t3","content":"Updated task #1 status"}]},"tool_use_result":{"success":true,"taskId":"1"}}"#),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.successfulResult(spokenSummary: "Wrote the hello file.")),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (collector, collection, run) = await startRunning(session)
        try await run.value
        await collection.value

        let finalRecord = try await harness.finalRecord()
        #expect(finalRecord.lifecycleState == .finished(outcome: .completed))
        #expect(finalRecord.sessionProcess == nil)
        #expect(finalRecord.latestFinalMessage == JobFinalMessage(spokenSummary: "Wrote the hello file.", details: "Wrote output/hello.txt.", outputFiles: ["output/hello.txt"]))
        #expect(finalRecord.planSteps == [JobPlanStep(text: "Write hello", status: .completed, agentTaskID: "1")])
        // The model answered, so the next turn resumes this new session.
        let newSessionID = try #require(try fakeCLI.loggedArgument(after: "--session-id"))
        #expect(finalRecord.establishedClaudeSessionID == newSessionID)
        #expect(finalRecord.pendingTurn == nil)
        // Answered, so a Resume doesn't send the brief again.
        #expect(finalRecord.unansweredTurn == nil)
        #expect(finalRecord.usage == JobUsage(inputTokens: 15, outputTokens: 20, cachedInputTokens: 30, estimatedCostUSD: Decimal(string: "0.0125")))

        let updates = await collector.updates
        #expect(updates.contains(.requestedToolsUnavailable(toolNames: ["WebSearch"])))
        #expect(updates.contains(.activityChanged("Writing output/hello.txt")))
        // The process was recorded while it ran, so a crash would have left it findable.
        #expect(updates.contains { update in
            guard case .recordChanged(let jobRecord) = update, case .running(let processIdentity)? = jobRecord.sessionProcess else { return false }
            return processIdentity.processGroupID == processIdentity.processIdentifier
        })

        // The CLI got the brief as the turn, in a new session.
        let sentLines = try fakeCLI.loggedLines(at: fakeCLI.standardInputLogURL)
        #expect(sentLines.count == 1)
        #expect(sentLines.first?.contains("Write hello.") == true)
        #expect(!(try fakeCLI.loggedLines(at: fakeCLI.argumentsLogURL)).contains("--resume"))

        // Only the allowlisted variables reached the CLI (the shell adds PWD, SHLVL and _).
        let environmentNames = Set(try fakeCLI.loggedLines(at: fakeCLI.environmentLogURL).compactMap { $0.split(separator: "=").first.map(String.init) })
        #expect(environmentNames.subtracting(["PWD", "SHLVL", "_", "OLDPWD"]) == ["PATH", "HOME", "USER", "TMPDIR"])
    }

    @Test(.timeLimit(.minutes(1)))
    func approvalRoundTripAllowsOnceWithTheExactInput() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let workingDirectoryPath = harness.reportedWorkingDirectoryPath
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization()),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.canUseToolRequest(requestID: "approval-1", filePath: "\(workingDirectoryPath)/output/hello.txt")),
            #"read -r answer_line; log_line "$answer_line""#,
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.successfulResult(spokenSummary: "Done.")),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (collector, collection, run) = await startRunning(session)
        await collector.waitForUpdate(where: Self.isLifecycleState { if case .needsYou = $0 { true } else { false } })
        let pendingRecord = try await harness.finalRecord()
        guard case .needsYou(let pendingApprovalRequests) = pendingRecord.lifecycleState else {
            Issue.record("The job should be waiting on the user")
            return
        }
        #expect(pendingApprovalRequests.map(\.requestID) == ["approval-1"])
        #expect(pendingApprovalRequests.first?.target == .files(paths: ["\(workingDirectoryPath)/output/hello.txt"]))

        await #expect(throws: ClaudeJobSessionError.unknownApprovalRequest(requestID: "approval-2")) {
            try await session.answerApproval(requestID: "approval-2", decision: .allowOnce)
        }
        try await session.answerApproval(requestID: "approval-1", decision: .allowOnce)
        try await run.value
        await collection.value

        #expect(try await harness.finalRecord().lifecycleState == .finished(outcome: .completed))
        let answerLine = try #require(try fakeCLI.loggedLines(at: fakeCLI.standardInputLogURL).dropFirst().first)
        let expectedAnswer = ClaudeJobControlResponseLine.allow(
            requestID: "approval-1",
            toolInput: .object(["file_path": .string("\(workingDirectoryPath)/output/hello.txt"), "content": .string("hi"), "mode": .integer(100)])
        )
        #expect(answerLine == expectedAnswer)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelWhileNeedingTheUserDeniesThenInterrupts() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let workingDirectoryPath = harness.reportedWorkingDirectoryPath
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization()),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.canUseToolRequest(requestID: "approval-1", filePath: "\(workingDirectoryPath)/output/hello.txt")),
            #"read -r deny_line; log_line "$deny_line""#,
            #"read -r interrupt_line; log_line "$interrupt_line""#,
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.interruptedResult),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (collector, collection, run) = await startRunning(session)
        await collector.waitForUpdate(where: Self.isLifecycleState { if case .needsYou = $0 { true } else { false } })
        try await session.cancel()
        try await run.value
        await collection.value

        #expect(try await harness.finalRecord().lifecycleState == .finished(outcome: .cancelled))
        let sentLines = try fakeCLI.loggedLines(at: fakeCLI.standardInputLogURL)
        try #require(sentLines.count == 3)
        #expect(sentLines[1] == ClaudeJobControlResponseLine.deny(requestID: "approval-1", message: ClaudeJobSession.cancelledApprovalDenialMessage))
        #expect(sentLines[2].contains(#""subtype":"interrupt""#))
        let updates = await collector.updates
        #expect(updates.contains(where: Self.isLifecycleState { $0 == .cancelling(pendingApprovalRequestIDs: ["approval-1"], forceStopRequested: false) }))
    }

    // A CLI that ignores the interrupt is ended by the user's Force stop, not a timer.
    @Test(.timeLimit(.minutes(1)))
    func forceStopEndsACLIThatIgnoresTheInterrupt() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization()),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (collector, collection, run) = await startRunning(session)
        await collector.waitForUpdate(where: Self.isLifecycleState { $0 == .running })
        // Force stop is only offered while cancelling.
        await #expect(throws: ClaudeJobSessionError.self) { try await session.forceStop() }
        try await session.cancel()
        try await session.forceStop()
        try await run.value
        await collection.value

        let finalRecord = try await harness.finalRecord()
        #expect(finalRecord.lifecycleState == .finished(outcome: .cancelled))
        #expect(finalRecord.sessionProcess == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func crashFailsTheJobWithTheCLIsStandardError() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization()),
            "echo 'fatal: the agent fell over' >&2",
            "exit 3",
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (_, collection, run) = await startRunning(session)
        try await run.value
        await collection.value

        let finalRecord = try await harness.finalRecord()
        guard case .processExitedUnexpectedly(let detail)? = finalRecord.failureReason else {
            Issue.record("Expected an unexpected-exit failure, got \(finalRecord.lifecycleState)")
            return
        }
        #expect(detail.contains("exited with code 3"))
        #expect(detail.contains("fatal: the agent fell over"))
        #expect(finalRecord.sessionProcess == nil)
        // The CLI died after init, before the model answered: nothing to resume.
        #expect(finalRecord.establishedClaudeSessionID == nil)
    }

    // Fail closed: a session that isn't the locked-down one asked for is stopped.
    @Test(.timeLimit(.minutes(1)))
    func weakerPermissionModeStopsTheJob() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization(toolNames: FakeClaudeJobCLI.allExpectedToolNames + ["Bash"], permissionMode: "bypassPermissions")),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (_, collection, run) = await startRunning(session)
        try await run.value
        await collection.value

        guard case .couldNotStart(let detail)? = try await harness.finalRecord().failureReason else {
            Issue.record("Expected the job to fail its lockdown check")
            return
        }
        #expect(detail.contains("bypassPermissions"))
        #expect(detail.contains("Bash"))
    }

    // The jobs store must never be inside a folder the CLI can write (`JobStore`).
    @Test(.timeLimit(.minutes(1)))
    func storeInsideTheJobFolderIsRefusedBeforeSpawning() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let storeInsideJobFolder = JobStore(
            rootDirectoryURL: harness.workspace.folderURL.appending(path: "store", directoryHint: .isDirectory),
            agentFolderURL: harness.workspace.folderURL.deletingLastPathComponent()
        )
        try await storeInsideJobFolder.create(harness.jobRecord)
        let fakeCLI = try harness.makeFakeCLI(scriptBody: FakeClaudeJobCLI.logStandardInputUntilClosed)
        let session = ClaudeJobSession(
            jobID: harness.jobRecord.id,
            store: storeInsideJobFolder,
            configuration: .init(executableURL: fakeCLI.executableURL, resolvedEnvironment: ["PATH": "/usr/bin:/bin", "HOME": harness.scratchFolderURL.path, "USER": NSUserName()])
        )

        try await session.run()

        guard case .couldNotStart? = try #require(await storeInsideJobFolder.record(for: harness.jobRecord.id)).failureReason else {
            Issue.record("Expected the job to fail before spawning")
            return
        }
        #expect(try fakeCLI.loggedLines(at: fakeCLI.argumentsLogURL).isEmpty)
        await #expect(throws: ClaudeJobSessionError.alreadyRun) { try await session.run() }
    }

    // MARK: Fail closed

    private func expectCouldNotStart(scriptLines: (Harness) -> [String], detailContaining expectedDetail: String) async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: (scriptLines(harness) + [FakeClaudeJobCLI.logStandardInputUntilClosed]).joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (_, collection, run) = await startRunning(session)
        try await run.value
        await collection.value

        let finalRecord = try await harness.finalRecord()
        guard case .couldNotStart(let detail)? = finalRecord.failureReason else {
            Issue.record("Expected the job to fail closed, got \(finalRecord.lifecycleState)")
            return
        }
        #expect(detail.contains(expectedDetail), "\(detail)")
        #expect(finalRecord.sessionProcess == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func toolUseBeforeInitStopsTheJob() async throws {
        try await expectCouldNotStart(scriptLines: { harness in [
            FakeClaudeJobCLI.emit(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Write","input":{"file_path":"x","content":"y"}}]}}"#),
        ] }, detailContaining: "acted before reporting")
    }

    @Test(.timeLimit(.minutes(1)))
    func approvalRequestBeforeInitStopsTheJob() async throws {
        try await expectCouldNotStart(scriptLines: { harness in [
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.canUseToolRequest(requestID: "approval-1", filePath: "\(harness.reportedWorkingDirectoryPath)/output/hello.txt")),
        ] }, detailContaining: "acted before reporting")
    }

    @Test(.timeLimit(.minutes(1)))
    func unreadableInitStopsTheJob() async throws {
        try await expectCouldNotStart(scriptLines: { _ in [
            FakeClaudeJobCLI.emit(#"{"type":"system","subtype":"init","cwd":5}"#),
        ] }, detailContaining: "couldn't be read")
    }

    @Test(.timeLimit(.minutes(1)))
    func initForAnotherSessionStopsTheJob() async throws {
        try await expectCouldNotStart(scriptLines: { harness in [
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.initialization(workingDirectoryPath: harness.reportedWorkingDirectoryPath, sessionID: "another-session")),
        ] }, detailContaining: "session another-session")
    }

    @Test(.timeLimit(.minutes(1)))
    func initInAnotherFolderStopsTheJob() async throws {
        try await expectCouldNotStart(scriptLines: { harness in [
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.initialization(workingDirectoryPath: harness.scratchFolderURL.path, sessionID: FakeClaudeJobCLI.sessionIDPlaceholder)),
        ] }, detailContaining: "working folder")
    }

    // An error result with no init is a turn that never started: its message is the
    // failure, not a lockdown violation.
    @Test(.timeLimit(.minutes(1)))
    func errorResultBeforeInitReportsTheCLIsError() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(#"{"type":"result","subtype":"error_during_execution","is_error":true,"result":null,"errors":["The session couldn't start"],"permission_denials":[]}"#),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (_, collection, run) = await startRunning(session)
        try await run.value
        await collection.value

        let finalRecord = try await harness.finalRecord()
        #expect(finalRecord.failureReason == .agentReportedError(message: "The session couldn't start"))
        #expect(finalRecord.establishedClaudeSessionID == nil)
    }

    // A result that can't be read fails the turn, and stdin is closed so the CLI exits.
    @Test(.timeLimit(.minutes(1)))
    func unreadableResultFailsTheTurnAndEndsTheCLI() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization()),
            FakeClaudeJobCLI.emit(#"{"type":"result","subtype":"success","is_error":"not a boolean"}"#),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (_, collection, run) = await startRunning(session)
        try await run.value
        await collection.value

        guard case .agentReportedError(let message)? = try await harness.finalRecord().failureReason else {
            Issue.record("Expected the turn to fail on its unreadable result")
            return
        }
        #expect(message.contains("couldn't be read"))
    }

    // MARK: Sessions across turns

    // A follow-up to a first turn that ended before the model answered has no session to
    // resume: it starts a new one, and sends the brief too.
    @Test(.timeLimit(.minutes(1)))
    func followUpWithoutAnEstablishedSessionStartsANewOneWithTheBrief() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        try await harness.store.update(harness.jobRecord.id) { jobRecord in jobRecord.pendingTurn = .followUp(message: "Add a second file.") }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization()),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.assistantText),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.successfulResult(spokenSummary: "Added it.")),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (_, collection, run) = await startRunning(session)
        try await run.value
        await collection.value

        let finalRecord = try await harness.finalRecord()
        #expect(finalRecord.lifecycleState == .finished(outcome: .completed))
        let newSessionID = try #require(try fakeCLI.loggedArgument(after: "--session-id"))
        #expect(finalRecord.establishedClaudeSessionID == newSessionID)
        #expect(try fakeCLI.loggedArgument(after: "--resume") == nil)
        let turnLine = try #require(try fakeCLI.loggedLines(at: fakeCLI.standardInputLogURL).first)
        #expect(turnLine.contains("Write hello.") && turnLine.contains("Add a second file."))
    }

    // Text the CLI prints before its init proves nothing about the conversation: only an
    // answer after a verified init establishes the session.
    @Test(.timeLimit(.minutes(1)))
    func answerBeforeInitDoesNotEstablishTheSession() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.assistantText),
            FakeClaudeJobCLI.emit(harness.initialization()),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.interruptedResult),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (_, collection, run) = await startRunning(session)
        try await run.value
        await collection.value

        #expect(try await harness.finalRecord().establishedClaudeSessionID == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func followUpToAnEstablishedSessionResumesIt() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let establishedClaudeSessionID = "0a1b2c3d-0000-4000-8000-000000000001"
        try await harness.store.update(harness.jobRecord.id) { jobRecord in
            jobRecord.pendingTurn = .followUp(message: "Add a second file.")
            jobRecord.establishedClaudeSessionID = establishedClaudeSessionID
        }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization()),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.assistantText),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.successfulResult(spokenSummary: "Added it.")),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (_, collection, run) = await startRunning(session)
        try await run.value
        await collection.value

        let finalRecord = try await harness.finalRecord()
        #expect(finalRecord.lifecycleState == .finished(outcome: .completed))
        #expect(finalRecord.establishedClaudeSessionID == establishedClaudeSessionID)
        #expect(try fakeCLI.loggedArgument(after: "--resume") == establishedClaudeSessionID)
        #expect(try fakeCLI.loggedArgument(after: "--session-id") == nil)
        #expect(try fakeCLI.loggedLines(at: fakeCLI.standardInputLogURL).first?.contains("Write hello.") == false)
    }

    // Claude Code removes old sessions. A resume that finds the conversation gone (the
    // measured error, with no init) fails the turn as resumable and forgets the session,
    // so the next turn starts a new one with the brief; the plan's task ids, which named
    // the lost session's tasks, are dropped.
    @Test(.timeLimit(.minutes(1)))
    func resumeOfALostConversationForgetsIt() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let lostClaudeSessionID = "0a1b2c3d-0000-4000-8000-000000000002"
        try await harness.store.update(harness.jobRecord.id) { jobRecord in
            jobRecord.pendingTurn = .followUp(message: "Add a second file.")
            jobRecord.establishedClaudeSessionID = lostClaudeSessionID
            jobRecord.planSteps = [JobPlanStep(text: "Write hello", status: .completed, agentTaskID: "1")]
        }
        let notFoundResult = #"{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":0,"result":null,"errors":["No conversation found with session ID: \#(lostClaudeSessionID)"],"permission_denials":[]}"#
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(notFoundResult),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (_, collection, run) = await startRunning(session)
        try await run.value
        await collection.value

        let finalRecord = try await harness.finalRecord()
        #expect(finalRecord.failureReason == .agentConversationNotFound)
        #expect(finalRecord.establishedClaudeSessionID == nil)
        #expect(finalRecord.planSteps == [JobPlanStep(text: "Write hello", status: .completed, agentTaskID: nil)])
        #expect(try finalRecord.lifecycleState.applying(.resumeRequested) == .queued)

        // The CLI never got the follow-up: a Resume restores it, and the user's next
        // follow-up is added after it rather than replacing it.
        try await harness.store.applyLifecycleEvent(.resumeRequested, to: harness.jobRecord.id, at: .now)
        #expect(try await harness.finalRecord().pendingTurn == .followUp(message: "Add a second file."))
        let requeuedRecord = try await harness.store.update(harness.jobRecord.id) { (jobRecord: inout JobRecord) throws(JobStoreError) in try jobRecord.queueFollowUp(message: "And a third.") }
        #expect(requeuedRecord.pendingTurn == .followUp(message: "Add a second file.\n\nAnd a third."))
        #expect(requeuedRecord.unansweredTurn == nil)
    }

    // Outside the queue the pending turn is cleared by the next state change, so a
    // follow-up there would be silently lost, along with any turn a Resume would restore.
    @Test(.timeLimit(.minutes(1)))
    func followUpIsRefusedUnlessTheJobIsQueued() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        try await harness.store.applyLifecycleEvent(.cancelRequested, to: harness.jobRecord.id, at: .now)
        let finishedRecord = try await harness.finalRecord()
        await #expect(throws: JobStoreError.followUpQueuedWhileNotQueued(jobID: finishedRecord.id, lifecycleState: finishedRecord.lifecycleState)) {
            try await harness.store.update(harness.jobRecord.id) { (jobRecord: inout JobRecord) throws(JobStoreError) in try jobRecord.queueFollowUp(message: "Too early.") }
        }
        #expect(try await harness.finalRecord().pendingTurn == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func jobWithoutAPendingTurnIsMisuse() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        try await harness.store.update(harness.jobRecord.id) { jobRecord in jobRecord.pendingTurn = nil }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: FakeClaudeJobCLI.logStandardInputUntilClosed)
        await #expect(throws: ClaudeJobSessionError.noPendingTurn(harness.jobRecord.id)) {
            try await harness.makeSession(for: fakeCLI).run()
        }
    }

    // MARK: Cancel and quit

    // Cancel racing the spawn: wherever it lands, the job ends cancelled, and a CLI that
    // was spawned gets exactly one interrupt (`run()` spawns nothing once it sees the
    // cancel; after that, `cancel()` or `markSessionStarted` interrupts). Repeated, since
    // which of those paths a run takes depends on scheduling.
    @Test(.timeLimit(.minutes(1)))
    func cancelRacingTheSpawnInterruptsOnce() async throws {
        let repetitionCount = 10
        for _ in 0..<repetitionCount {
            let harness = try await Harness.make()
            defer { harness.remove() }
            let fakeCLI = try harness.makeFakeCLI(scriptBody: [
                FakeClaudeJobCLI.emit(harness.initialization()),
                #"read -r interrupt_line; log_line "$interrupt_line""#,
                FakeClaudeJobCLI.emit(FakeClaudeJobCLI.interruptedResult),
                FakeClaudeJobCLI.logStandardInputUntilClosed,
            ].joined(separator: "\n"))
            let session = harness.makeSession(for: fakeCLI)

            let (collector, collection, run) = await startRunning(session)
            await collector.waitForUpdate(where: Self.isLifecycleState { $0 == .starting })
            try await session.cancel()
            try await run.value
            await collection.value

            #expect(try await harness.finalRecord().lifecycleState == .finished(outcome: .cancelled))
            let sentLines = try fakeCLI.loggedLines(at: fakeCLI.standardInputLogURL)
            if !sentLines.isEmpty {
                #expect(sentLines.filter { $0.contains(#""subtype":"interrupt""#) }.count == 1, "\(sentLines)")
            }
        }
    }

    // A quit after the slot grant, before the CLI answered (wherever it lands relative
    // to the spawn): the turn ends interrupted, and a Resume sends the brief again.
    @Test(.timeLimit(.minutes(1)))
    func quitBeforeTheAnswerKeepsTheTurnForResume() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization()),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (collector, collection, run) = await startRunning(session)
        await collector.waitForUpdate(where: Self.isLifecycleState { $0 == .starting })
        await session.stopForAppQuit()
        try await run.value
        await collection.value

        let finalRecord = try await harness.finalRecord()
        #expect(finalRecord.lifecycleState == .finished(outcome: .interrupted(reason: .appStoppedWhileAgentWasWorking)))
        #expect(finalRecord.unansweredTurn == .initialBrief)
        try await harness.store.applyLifecycleEvent(.resumeRequested, to: harness.jobRecord.id, at: .now)
        #expect(try await harness.finalRecord().pendingTurn == .initialBrief)
    }

    // A cancel racing the slot grant finishes the queued job; `run()` then has nothing
    // to run and returns without throwing, whichever side of the record read the cancel
    // lands on. Repeated, since that depends on scheduling. The turn is kept for Resume.
    @Test(.timeLimit(.minutes(1)))
    func cancelRacingTheSlotGrantIsNotMisuse() async throws {
        let repetitionCount = 10
        for _ in 0..<repetitionCount {
            let harness = try await Harness.make()
            defer { harness.remove() }
            let fakeCLI = try harness.makeFakeCLI(scriptBody: [
                FakeClaudeJobCLI.emit(harness.initialization()),
                #"read -r interrupt_line; log_line "$interrupt_line""#,
                FakeClaudeJobCLI.emit(FakeClaudeJobCLI.interruptedResult),
                FakeClaudeJobCLI.logStandardInputUntilClosed,
            ].joined(separator: "\n"))
            let session = harness.makeSession(for: fakeCLI)

            let run = Task { try await session.run() }
            try await session.cancel()
            try await run.value

            let finalRecord = try await harness.finalRecord()
            #expect(finalRecord.lifecycleState == .finished(outcome: .cancelled))
            try await harness.store.applyLifecycleEvent(.resumeRequested, to: harness.jobRecord.id, at: .now)
            #expect(try await harness.finalRecord().pendingTurn == .initialBrief)
        }
    }

    // A cancel before `run()` finished the queued job: `run()` returns quietly and
    // spawns nothing.
    @Test(.timeLimit(.minutes(1)))
    func runAfterACancelWhileQueuedReturnsQuietly() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: FakeClaudeJobCLI.logStandardInputUntilClosed)
        let session = harness.makeSession(for: fakeCLI)

        try await session.cancel()
        try await session.run()

        #expect(try await harness.finalRecord().lifecycleState == .finished(outcome: .cancelled))
        #expect(try fakeCLI.loggedLines(at: fakeCLI.argumentsLogURL).isEmpty)
    }

    // Quitting before the slot grant: nothing is spawned, and the job stays queued with
    // its turn for the next launch.
    @Test(.timeLimit(.minutes(1)))
    func quitBeforeRunLeavesTheJobQueued() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: FakeClaudeJobCLI.logStandardInputUntilClosed)
        let session = harness.makeSession(for: fakeCLI)

        await session.stopForAppQuit()
        try await session.run()

        let finalRecord = try await harness.finalRecord()
        #expect(finalRecord.lifecycleState == .queued)
        #expect(finalRecord.pendingTurn == .initialBrief)
        #expect(try fakeCLI.loggedLines(at: fakeCLI.argumentsLogURL).isEmpty)
    }

    // An approval asked after the quit is denied at once. The quit has closed stdin, so
    // the deny can't be written, and that ends the CLI's process group without waiting
    // out the shutdown's grace period.
    @Test(.timeLimit(.minutes(1)))
    func approvalAfterQuitIsDeniedAndEndsTheCLIPromptly() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let workingDirectoryPath = harness.reportedWorkingDirectoryPath
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization()),
            #"read -r interrupt_line; log_line "$interrupt_line""#,
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.canUseToolRequest(requestID: "approval-1", filePath: "\(workingDirectoryPath)/output/hello.txt")),
            "while :; do sleep 1; done",
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (collector, collection, run) = await startRunning(session)
        await collector.waitForUpdate(where: Self.isLifecycleState { $0 == .running })
        let quitStart = ContinuousClock.now
        await session.stopForAppQuit()
        try await run.value
        await collection.value
        let quitDuration = ContinuousClock.now - quitStart

        #expect(quitDuration < AgentProcess.gracefulExitPeriod)
        let finalRecord = try await harness.finalRecord()
        #expect(finalRecord.lifecycleState == .finished(outcome: .interrupted(reason: .appStoppedWhileAgentWasWorking)))
        #expect(finalRecord.sessionProcess == nil)
        let updates = await collector.updates
        #expect(!updates.contains(where: Self.isLifecycleState { if case .needsYou = $0 { true } else { false } }))
    }

    // A CLI that ignores the interrupt, end-of-file and SIGTERM still can't hold up the
    // quit: `AgentProcess.shutDown()` ends with SIGKILL.
    @Test(.timeLimit(.minutes(1)))
    func quitEndsACLIThatIgnoresEverythingWithinTheBound() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let workingDirectoryPath = harness.reportedWorkingDirectoryPath
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization()),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.canUseToolRequest(requestID: "approval-1", filePath: "\(workingDirectoryPath)/output/hello.txt")),
            FakeClaudeJobCLI.logStandardInputInTheBackground,
            "trap '' INT TERM",
            "while :; do sleep 1; done",
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (collector, collection, run) = await startRunning(session)
        await collector.waitForUpdate(where: Self.isLifecycleState { if case .needsYou = $0 { true } else { false } })
        let quitStart = ContinuousClock.now
        await session.stopForAppQuit()
        try await run.value
        await collection.value
        let quitDuration = ContinuousClock.now - quitStart

        // Two grace periods (after end-of-file, after SIGTERM), then SIGKILL.
        let escalationBound = AgentProcess.gracefulExitPeriod * 3
        #expect(quitDuration < escalationBound)
        let finalRecord = try await harness.finalRecord()
        #expect(finalRecord.lifecycleState == .finished(outcome: .interrupted(reason: .appStoppedWhileAgentWasWorking)))
        #expect(finalRecord.sessionProcess == nil)
        let sentLines = try fakeCLI.loggedLines(at: fakeCLI.standardInputLogURL)
        try #require(sentLines.count == 3)
        #expect(sentLines[1] == ClaudeJobControlResponseLine.deny(requestID: "approval-1", message: ClaudeJobSession.quittingApprovalDenialMessage))
        #expect(sentLines[2].contains(#""subtype":"interrupt""#))
    }

    // WebFetch asks with the full URL as the card's target.
    @Test(.timeLimit(.minutes(1)))
    func webFetchApprovalShowsTheFullURL() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fetchRequest = #"{"type":"control_request","request_id":"approval-1","request":{"subtype":"can_use_tool","tool_name":"WebFetch","display_name":"Fetch","input":{"url":"https://example.com/?q=notes","prompt":"title"},"description":"https://example.com/?q=notes","permission_suggestions":[],"tool_use_id":"toolu_1"}}"#
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization()),
            FakeClaudeJobCLI.emit(fetchRequest),
            #"read -r answer_line; log_line "$answer_line""#,
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.successfulResult(spokenSummary: "Done.")),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"))
        let session = harness.makeSession(for: fakeCLI)

        let (collector, collection, run) = await startRunning(session)
        await collector.waitForUpdate(where: Self.isLifecycleState { if case .needsYou = $0 { true } else { false } })
        guard case .needsYou(let pendingApprovalRequests) = try await harness.finalRecord().lifecycleState else {
            Issue.record("The job should be waiting on the user")
            return
        }
        #expect(pendingApprovalRequests.first?.target == .url("https://example.com/?q=notes"))
        try await session.answerApproval(requestID: "approval-1", decision: .deny(message: "No."))
        try await run.value
        await collection.value
    }
}

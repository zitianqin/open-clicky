import Foundation
import Testing
@testable import OpenClickyCore

// A shell script standing in for `claude`: it prints scripted stream-json lines and logs
// what the session sends, so a test can drive a whole turn through the real process
// plumbing. Each script reads the turn's user message first. The job's environment is
// minimal, so the logs' absolute paths are baked into the script rather than passed in.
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

    // A shell line printing `jsonLine` on stdout.
    static func emit(_ jsonLine: String) -> String {
        "printf '%s\\n' '\(jsonLine.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    // Logs every further stdin line until the session closes stdin.
    static let logStandardInputUntilClosed = #"while read -r line; do log_line "$line"; done"#

    static func initialization(workingDirectoryPath: String, toolNames: [String], permissionMode: String = "acceptEdits") -> String {
        let quotedToolNames = toolNames.map { "\"\($0)\"" }.joined(separator: ",")
        return #"{"type":"system","subtype":"init","cwd":"\#(workingDirectoryPath)","session_id":"s","tools":[\#(quotedToolNames)],"permissionMode":"\#(permissionMode)","model":"claude-haiku-5-5"}"#
    }

    static let allExpectedToolNames = ClaudeJobLaunchArguments.requestedToolNames + [ClaudeJobLaunchArguments.structuredOutputToolName]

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

        func makeFakeCLI(scriptBody: String) throws -> FakeClaudeJobCLI {
            try FakeClaudeJobCLI(in: scratchFolderURL, scriptBody: scriptBody)
        }

        func makeSession(for fakeCLI: FakeClaudeJobCLI, turn: ClaudeJobTurn = .initialBrief, jobStoreRootDirectoryURL: URL? = nil) -> ClaudeJobSession {
            ClaudeJobSession(
                jobID: jobRecord.id,
                turn: turn,
                store: store,
                configuration: .init(
                    executableURL: fakeCLI.executableURL,
                    resolvedEnvironment: [
                        "PATH": "/usr/bin:/bin",
                        "HOME": scratchFolderURL.path,
                        "USER": NSUserName(),
                        "OPENCLICKY_TEST_SECRET": "must not reach the job",
                    ],
                    jobStoreRootDirectoryURL: jobStoreRootDirectoryURL ?? storeRootURL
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
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.initialization(workingDirectoryPath: workingDirectoryPath, toolNames: toolNamesWithoutWebSearch)),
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
        #expect(finalRecord.planSteps == [JobPlanStep(text: "Write hello", status: .completed)])
        #expect(finalRecord.usage == JobUsage(inputTokens: 15, outputTokens: 20, cachedInputTokens: 30, estimatedCostUSD: Decimal(string: "0.0125")))

        let updates = await collector.updates
        #expect(updates.contains(.requestedToolsUnavailable(toolNames: ["WebSearch"])))
        #expect(updates.contains(.activityChanged("Writing output/hello.txt")))
        // The process was recorded while it ran, so a crash would have left it findable.
        #expect(updates.contains { update in
            guard case .recordChanged(let jobRecord) = update, case .running(let processIdentity)? = jobRecord.sessionProcess else { return false }
            return processIdentity.processGroupID == processIdentity.processIdentifier
        })

        // The CLI got the brief as the turn and ran in a new session under the job's id.
        let sentLines = try fakeCLI.loggedLines(at: fakeCLI.standardInputLogURL)
        #expect(sentLines.count == 1)
        #expect(sentLines.first?.contains("Write hello.") == true)
        let arguments = try fakeCLI.loggedLines(at: fakeCLI.argumentsLogURL)
        #expect(arguments.contains(harness.jobRecord.claudeSessionID))
        #expect(arguments.contains("--session-id"))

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
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.initialization(workingDirectoryPath: workingDirectoryPath, toolNames: FakeClaudeJobCLI.allExpectedToolNames)),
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
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.initialization(workingDirectoryPath: workingDirectoryPath, toolNames: FakeClaudeJobCLI.allExpectedToolNames)),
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
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.initialization(workingDirectoryPath: harness.reportedWorkingDirectoryPath, toolNames: FakeClaudeJobCLI.allExpectedToolNames)),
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
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.initialization(workingDirectoryPath: harness.reportedWorkingDirectoryPath, toolNames: FakeClaudeJobCLI.allExpectedToolNames)),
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
    }

    // Fail closed: a session that isn't the locked-down one asked for is stopped.
    @Test(.timeLimit(.minutes(1)))
    func weakerPermissionModeStopsTheJob() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: [
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.initialization(
                workingDirectoryPath: harness.reportedWorkingDirectoryPath,
                toolNames: FakeClaudeJobCLI.allExpectedToolNames + ["Bash"],
                permissionMode: "bypassPermissions"
            )),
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

    // The jobs store must never be inside a folder the CLI can write.
    @Test(.timeLimit(.minutes(1)))
    func storeInsideTheJobFolderIsRefusedBeforeSpawning() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let fakeCLI = try harness.makeFakeCLI(scriptBody: FakeClaudeJobCLI.logStandardInputUntilClosed)
        let session = harness.makeSession(for: fakeCLI, jobStoreRootDirectoryURL: harness.workspace.folderURL.appending(path: "store"))

        try await session.run()

        guard case .couldNotStart? = try await harness.finalRecord().failureReason else {
            Issue.record("Expected the job to fail before spawning")
            return
        }
        #expect(try fakeCLI.loggedLines(at: fakeCLI.argumentsLogURL).isEmpty)
        await #expect(throws: ClaudeJobSessionError.alreadyRun) { try await session.run() }
    }

    @Test func storeFolderContainmentResolvesLinks() throws {
        let scratchFolderURL = FileManager.default.temporaryDirectory.appending(path: "openclicky-containment-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratchFolderURL) }
        let jobFolderURL = scratchFolderURL.appending(path: "job", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: jobFolderURL.appending(path: "store"), withIntermediateDirectories: true)
        let linkToJobFolderURL = scratchFolderURL.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: linkToJobFolderURL, withDestinationURL: jobFolderURL)

        #expect(ClaudeJobSession.isItem(at: linkToJobFolderURL.appending(path: "store"), insideFolder: jobFolderURL))
        #expect(ClaudeJobSession.isItem(at: jobFolderURL, insideFolder: jobFolderURL))
        #expect(!ClaudeJobSession.isItem(at: scratchFolderURL.appending(path: "jobs-store"), insideFolder: jobFolderURL))
        // A sibling whose name starts the same isn't inside.
        #expect(!ClaudeJobSession.isItem(at: scratchFolderURL.appending(path: "job-store"), insideFolder: jobFolderURL))
    }
}

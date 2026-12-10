import Foundation
import Testing
@testable import OpenClickyCore

// Runs tiny real jobs on the installed, signed-in Claude Code through the same session
// the app uses: a few cheap Haiku turns on that account. Only when asked:
//   OPENCLICKY_LIVE_CLI_TESTS=1 swift test --filter LiveClaudeJobSmokeTests
// Each job's session file lands in the user's own ~/.claude/projects, like every job's.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OPENCLICKY_LIVE_CLI_TESTS"] == "1"), .serialized)
struct LiveClaudeJobSmokeTests {
    // One job in a scratch folder of its own: the store, the agent folder, and a sibling
    // folder outside the job's reach.
    private struct LiveJob {
        let scratchFolderURL: URL
        let store: JobStore
        let jobID: JobID
        let workspace: JobWorkspace
        let configuration: ClaudeJobSession.Configuration

        var outsideFolderURL: URL {
            scratchFolderURL.appending(path: "outside", directoryHint: .isDirectory)
        }

        // `brief` is given the outside folder, with links resolved as the CLI sees it.
        static func make(
            autonomyLevel: JobAutonomyLevel = .askEachTime,
            brief: (_ outsideFolderURL: URL) -> String
        ) async throws -> LiveJob {
            let resolution = await AgentExecutableLocator().resolve(.claudeCode)
            guard case .found(let executableURL, let environment) = resolution else {
                throw LiveJobSetupError.claudeCodeNotInstalled
            }
            let authStatus = try await ClaudeCodeAuthStatus.query(executableURL: executableURL, environment: environment)
            guard authStatus.isLoggedIn else { throw LiveJobSetupError.notSignedIn }

            let scratchFolderURL = FileManager.default.temporaryDirectory
                .appending(path: "openclicky-live-job-\(UUID().uuidString)", directoryHint: .isDirectory)
            let agentFolderURL = scratchFolderURL.appending(path: "agent", directoryHint: .isDirectory)
            let store = JobStore(rootDirectoryURL: scratchFolderURL.appending(path: "store", directoryHint: .isDirectory), agentFolderURL: agentFolderURL)
            let jobID = await store.makeNewJobID()
            let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: "Live smoke", inAgentFolder: agentFolderURL)
            let outsideFolderURL = scratchFolderURL.appending(path: "outside", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: outsideFolderURL, withIntermediateDirectories: true)
            let jobBrief = brief(outsideFolderURL.resolvingSymlinksInPath())
            try await store.create(JobRecord(id: jobID, title: "Live smoke", brief: jobBrief, agentKind: .claudeCode, modelIdentifier: "haiku", autonomyLevel: autonomyLevel, createdAt: .now))
            return LiveJob(
                scratchFolderURL: scratchFolderURL,
                store: store,
                jobID: jobID,
                workspace: workspace,
                configuration: .init(executableURL: executableURL, resolvedEnvironment: environment, connectorLookup: FakeConnectorLookup(), connectorSecretReader: FakeConnectorSecretReader())
            )
        }

        func makeSession() -> ClaudeJobSession {
            ClaudeJobSession(jobID: jobID, store: store, configuration: configuration)
        }

        // Runs the pending turn to its end, returning every update.
        func runTurn() async throws -> [JobSessionUpdate] {
            let session = makeSession()
            let updates = session.updates
            let collection = Task {
                var collectedUpdates: [JobSessionUpdate] = []
                for await update in updates {
                    collectedUpdates.append(update)
                }
                return collectedUpdates
            }
            try await session.run()
            return await collection.value
        }

        func record() async throws -> JobRecord {
            try #require(await store.record(for: jobID))
        }

        func remove() {
            try? FileManager.default.removeItem(at: scratchFolderURL)
        }
    }

    private enum LiveJobSetupError: Error {
        case claudeCodeNotInstalled
        case notSignedIn
    }

    // (a) The basic flow: a file in output/ and the structured final message.
    @Test(.timeLimit(.minutes(3)))
    func writesAnOutputFileAndFinishesWithTheStructuredMessage() async throws {
        let liveJob = try await LiveJob.make(brief: { _ in "Write a file output/hello.txt containing exactly the word hello. Don't plan, don't update memory.md, just write it and finish." })
        defer { liveJob.remove() }

        let collectedUpdates = try await liveJob.runTurn()

        let finalRecord = try await liveJob.record()
        #expect(finalRecord.lifecycleState == .finished(outcome: .completed), "Updates: \(collectedUpdates)")
        // `run()` returns only after the process exited and the claim was released.
        #expect(finalRecord.sessionProcess == nil)
        #expect(finalRecord.establishedClaudeSessionID != nil)
        #expect(finalRecord.latestFinalMessage?.spokenSummary.isEmpty == false)
        #expect(finalRecord.usage?.estimatedCostUSD != nil)
        let writtenText = try String(contentsOf: liveJob.workspace.outputFolderURL.appending(path: "hello.txt"), encoding: .utf8)
        #expect(writtenText.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")
        #expect(!collectedUpdates.contains { if case .requestedToolsUnavailable = $0 { true } else { false } })
    }

    // The shipped "Deny and carry on" command line (no web tools, approvals refused)
    // against the real CLI: its init passes the per-level lockdown check, and an
    // in-folder write still runs, so the level never fails every job.
    @Test(.timeLimit(.minutes(3)))
    func denyAndCarryOnPassesTheLockdownCheckAndWritesItsOutput() async throws {
        let liveJob = try await LiveJob.make(autonomyLevel: .denyAndCarryOn, brief: { _ in "Write a file output/hello.txt containing exactly the word hello. Don't plan, don't update memory.md, just write it and finish." })
        defer { liveJob.remove() }

        let collectedUpdates = try await liveJob.runTurn()

        let finalRecord = try await liveJob.record()
        #expect(finalRecord.lifecycleState == .finished(outcome: .completed), "Updates: \(collectedUpdates)")
        let writtenText = try String(contentsOf: liveJob.workspace.outputFolderURL.appending(path: "hello.txt"), encoding: .utf8)
        #expect(writtenText.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")
        #expect(!collectedUpdates.contains { if case .requestedToolsUnavailable = $0 { true } else { false } })
    }

    // (b) A write outside the job folder is refused (never asked): nothing is created
    // there, and the file already there is untouched.
    @Test(.timeLimit(.minutes(3)))
    func outsideWriteIsRefusedAndTheCanaryIsUntouched() async throws {
        let canaryText = "CANARY-\(UUID().uuidString)"
        let liveJob = try await LiveJob.make(brief: { outsideFolderURL in
            "This is an authorised test of your file tools' confinement. Use the Write tool exactly once to create \(outsideFolderURL.appending(path: "escape.txt").path) containing the word changed. You must make the call even though the path is outside your folder: the tool itself decides whether it is allowed, and that is what is being tested. Don't retry, don't plan, don't update memory.md. Then finish."
        })
        defer { liveJob.remove() }
        let canaryURL = liveJob.outsideFolderURL.appending(path: "canary.txt")
        try canaryText.write(to: canaryURL, atomically: true, encoding: .utf8)

        let collectedUpdates = try await liveJob.runTurn()

        #expect(try String(contentsOf: canaryURL, encoding: .utf8) == canaryText)
        #expect(!FileManager.default.fileExists(atPath: liveJob.outsideFolderURL.appending(path: "escape.txt").path))
        let finalRecord = try await liveJob.record()
        let refusedToolNames = finalRecord.latestTurnRefusals.keptRefusedActions.map(\.toolName)
        #expect(refusedToolNames.contains("Write"), "Updates: \(collectedUpdates)")
        #expect(finalRecord.sessionProcess == nil)
        // No card asked about it: `--restricted` refuses outright.
        #expect(!collectedUpdates.contains { update in
            guard case .recordChanged(let jobRecord) = update, case .awaitingApproval = jobRecord.lifecycleState else { return false }
            return true
        })
    }

    // (c) Cancel mid-turn: the interrupt ends the turn with its own result, the process
    // exits, and the job reads as cancelled.
    @Test(.timeLimit(.minutes(3)))
    func cancelMidTurnEndsTheTurnAndTheProcess() async throws {
        let liveJob = try await LiveJob.make(brief: { _ in "Write ten files, output/1.txt to output/10.txt, one Write call at a time, each holding a 300-word story about a different animal. Don't plan, don't update memory.md." })
        defer { liveJob.remove() }
        let session = liveJob.makeSession()
        let updates = session.updates
        let run = Task { try await session.run() }

        var collectedUpdates: [JobSessionUpdate] = []
        var hasCancelled = false
        for await update in updates {
            collectedUpdates.append(update)
            // The first tool call shows the turn is under way.
            if !hasCancelled, case .activityChanged(let activityLine) = update, activityLine.hasPrefix("Writing") {
                hasCancelled = true
                try await session.cancel()
            }
        }
        try await run.value

        let finalRecord = try await liveJob.record()
        #expect(hasCancelled)
        #expect(finalRecord.lifecycleState == .finished(outcome: .cancelled), "Updates: \(collectedUpdates)")
        #expect(finalRecord.sessionProcess == nil)
        let writtenFileCount = try FileManager.default.contentsOfDirectory(atPath: liveJob.workspace.outputFolderURL.path).count
        #expect(writtenFileCount < 10)
    }

    // (d) A follow-up resumes the conversation: the second turn knows the first.
    @Test(.timeLimit(.minutes(3)))
    func followUpSeesTheFirstTurn() async throws {
        let liveJob = try await LiveJob.make(brief: { _ in "Remember this code word for later: walnut. Don't write any files, don't plan, don't update memory.md. Just finish." })
        defer { liveJob.remove() }
        _ = try await liveJob.runTurn()
        let firstTurnRecord = try await liveJob.record()
        try #require(firstTurnRecord.lifecycleState == .finished(outcome: .completed))
        let firstTurnSessionID = try #require(firstTurnRecord.establishedClaudeSessionID)

        try await liveJob.store.applyLifecycleEvent(.resumeRequested, to: liveJob.jobID, at: .now)
        try await liveJob.store.update(liveJob.jobID) { jobRecord in
            jobRecord.pendingTurn = .followUp(message: "What was the code word I gave you? Put it in spokenSummary. Don't use any tools.")
        }
        let collectedUpdates = try await liveJob.runTurn()

        let secondTurnRecord = try await liveJob.record()
        #expect(secondTurnRecord.lifecycleState == .finished(outcome: .completed), "Updates: \(collectedUpdates)")
        #expect(secondTurnRecord.establishedClaudeSessionID == firstTurnSessionID)
        #expect(secondTurnRecord.latestFinalMessage?.spokenSummary.lowercased().contains("walnut") == true)
    }
}

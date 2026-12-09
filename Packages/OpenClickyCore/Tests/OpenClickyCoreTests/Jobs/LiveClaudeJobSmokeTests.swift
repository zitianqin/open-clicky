import Foundation
import Testing
@testable import OpenClickyCore

// Runs one tiny real job on the installed, signed-in Claude Code through the same session
// the app uses: one cheap Haiku turn on that account. Only when asked:
//   OPENCLICKY_LIVE_CLI_TESTS=1 swift test --filter LiveClaudeJobSmokeTests
// The job's session file lands in the user's own ~/.claude/projects, like every job's.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OPENCLICKY_LIVE_CLI_TESTS"] == "1"), .serialized)
struct LiveClaudeJobSmokeTests {
    @Test(.timeLimit(.minutes(3)))
    func writesAnOutputFileAndFinishesWithTheStructuredMessage() async throws {
        let resolution = await AgentExecutableLocator().resolve(.claudeCode)
        guard case .found(let executableURL, let environment) = resolution else {
            Issue.record("Claude Code isn't installed")
            return
        }
        let authStatus = try await ClaudeCodeAuthStatus.query(executableURL: executableURL, environment: environment)
        try #require(authStatus.isLoggedIn, "Sign in to Claude Code first")

        let scratchFolderURL = FileManager.default.temporaryDirectory
            .appending(path: "openclicky-live-job-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratchFolderURL) }
        let storeRootURL = scratchFolderURL.appending(path: "store", directoryHint: .isDirectory)
        let agentFolderURL = scratchFolderURL.appending(path: "agent", directoryHint: .isDirectory)
        let store = JobStore(rootDirectoryURL: storeRootURL, agentFolderURL: agentFolderURL)
        let jobID = await store.makeNewJobID()
        let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: "Hello file", inAgentFolder: agentFolderURL)
        try await store.create(JobRecord(
            id: jobID,
            title: "Hello file",
            brief: "Write a file output/hello.txt containing exactly the word hello. Don't plan, don't update memory.md, just write it and finish.",
            agentKind: .claudeCode,
            modelIdentifier: "haiku",
            createdAt: .now
        ))

        let session = ClaudeJobSession(
            jobID: jobID,
            turn: .initialBrief,
            store: store,
            configuration: .init(executableURL: executableURL, resolvedEnvironment: environment, jobStoreRootDirectoryURL: storeRootURL)
        )
        let updates = session.updates
        let collection = Task {
            var collectedUpdates: [JobSessionUpdate] = []
            for await update in updates {
                collectedUpdates.append(update)
            }
            return collectedUpdates
        }
        try await session.run()
        let collectedUpdates = await collection.value

        let finalRecord = try #require(await store.record(for: jobID))
        #expect(finalRecord.lifecycleState == .finished(outcome: .completed), "Updates: \(collectedUpdates)")
        // `run()` returns only after the process exited and the claim was released.
        #expect(finalRecord.sessionProcess == nil)
        #expect(finalRecord.latestFinalMessage?.spokenSummary.isEmpty == false)
        #expect(finalRecord.usage?.estimatedCostUSD != nil)
        let writtenText = try String(contentsOf: workspace.outputFolderURL.appending(path: "hello.txt"), encoding: .utf8)
        #expect(writtenText.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")
        #expect(!collectedUpdates.contains { if case .requestedToolsUnavailable = $0 { true } else { false } })
    }
}

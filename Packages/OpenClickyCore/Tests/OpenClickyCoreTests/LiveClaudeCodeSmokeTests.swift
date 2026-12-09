import Darwin
import Foundation
import os
import Testing
@testable import OpenClickyCore

// Runs real turns against the installed Claude Code through the same code the app uses.
// Costs a few cheap Haiku turns on the signed-in account, so it only runs when asked:
//   OPENCLICKY_LIVE_CLI_TESTS=1 swift test --filter LiveClaudeCodeSmokeTests
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OPENCLICKY_LIVE_CLI_TESTS"] == "1"), .serialized)
struct LiveClaudeCodeSmokeTests {
    @Test(.timeLimit(.minutes(2)))
    func imageTurnInterruptAndShutdown() async throws {
        let resolution = await AgentExecutableLocator().resolve(.claudeCode)
        guard case .found(let executableURL, let environment) = resolution else {
            Issue.record("Claude Code isn't installed")
            return
        }
        let installedVersion = try await ClaudeCodeVersion.query(executableURL: executableURL, environment: environment)
        #expect(installedVersion.isAtLeastMinimumTestedVersion)
        let authStatus = try await ClaudeCodeAuthStatus.query(executableURL: executableURL, environment: environment)
        try #require(authStatus.isLoggedIn, "Sign in to Claude Code first")

        let workingDirectoryURL = FileManager.default.temporaryDirectory.appendingPathComponent("openclicky-live-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workingDirectoryURL) }
        let claudeCodeHarness = ClaudeCodeHarness(configuration: .init(
            executableURL: executableURL,
            environment: environment,
            workingDirectoryURL: workingDirectoryURL,
            modelValue: "haiku",
            baseSystemPrompt: "You are a concise assistant. Plain text only."
        ))

        let testImageData = try Data(contentsOf: FixtureTranscript.fixtureURL("red-and-blue-test-image.jpg"))
        let streamedDeltas = StreamedDeltaCollector()
        let answer = try await claudeCodeHarness.respond(
            to: AgentTurnInput(
                userText: "What two colours are in this image? Answer in one short sentence.",
                images: [AgentTurnImage(label: "Screen 1 of 1:", base64EncodedJPEG: testImageData.base64EncodedString())]
            ),
            onTextDelta: { streamedDeltas.append($0) }
        )
        #expect(streamedDeltas.joinedText == answer)
        #expect(answer.lowercased().contains("red") && answer.lowercased().contains("blue"))

        // Cancelling mid-stream interrupts the turn; the session keeps working afterwards.
        let firstDeltaArrived = AsyncStream.makeStream(of: Void.self)
        let longTurnTask = Task {
            try await claudeCodeHarness.respond(
                to: AgentTurnInput(userText: "Count from 1 to 300, one number per line.", images: []),
                onTextDelta: { _ in firstDeltaArrived.continuation.yield() }
            )
        }
        for await _ in firstDeltaArrived.stream { break }
        longTurnTask.cancel()
        await #expect(throws: CancellationError.self) { try await longTurnTask.value }

        let followUpAnswer = try await claudeCodeHarness.respond(
            to: AgentTurnInput(userText: "Reply with exactly the word: done", images: []),
            onTextDelta: { _ in }
        )
        #expect(followUpAnswer.lowercased().contains("done"))

        let agentProcessIdentifier = try #require(await claudeCodeHarness.currentProcessIdentifier)
        await claudeCodeHarness.shutDown()
        // The child is gone (and reaped): signalling its pid finds no process.
        #expect(kill(agentProcessIdentifier, 0) == -1 && errno == ESRCH)
    }
}

private final class StreamedDeltaCollector: Sendable {
    private let deltas = OSAllocatedUnfairLock(initialState: [String]())

    func append(_ delta: String) {
        deltas.withLock { $0.append(delta) }
    }

    var joinedText: String {
        deltas.withLock { $0.joined() }
    }
}

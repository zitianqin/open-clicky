import Darwin
import Foundation
import os
import Testing
@testable import OpenClickyCore

// Runs real turns against the installed Codex through the same code the app uses.
// Costs a few cheap turns (default model, reasoning low) on the signed-in account, so
// it only runs when asked:
//   OPENCLICKY_LIVE_CLI_TESTS=1 swift test --filter LiveCodexSmokeTests
// Set OPENCLICKY_CODEX_EXECUTABLE to a specific `codex` when the first one on PATH is
// a wrapper (some terminals put a shim there).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OPENCLICKY_LIVE_CLI_TESTS"] == "1"), .serialized)
struct LiveCodexSmokeTests {
    @Test(.timeLimit(.minutes(3)))
    func imageTurnInterruptAndShutdown() async throws {
        let (executableURL, environment) = try await resolveCodex()
        let installedVersion = try await CodexVersion.query(executableURL: executableURL, environment: environment)
        #expect(installedVersion.isAtLeastMinimumTestedVersion)
        let loginStatus = try await CodexLoginStatus.query(executableURL: executableURL, environment: environment)
        guard case .loggedIn = loginStatus else {
            Issue.record("Sign in to Codex first")
            return
        }

        let workingDirectoryURL = FileManager.default.temporaryDirectory.appendingPathComponent("openclicky-live-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workingDirectoryURL) }
        let codexHarness = CodexHarness(configuration: .init(
            executableURL: executableURL,
            environment: environment,
            workingDirectoryURL: workingDirectoryURL,
            model: nil,
            baseSystemPrompt: "You are a concise assistant. Plain text only.",
            clientVersion: "0.0.0-live-test"
        ))
        let statusCollector = StatusCollector()
        let statusTask = Task {
            for await status in codexHarness.statusUpdates {
                statusCollector.record(status)
            }
        }

        let testImageData = try Data(contentsOf: FixtureTranscript.fixtureURL("red-and-blue-test-image.jpg"))
        let streamedDeltas = StreamedTextCollector()
        let answer = try await codexHarness.respond(
            to: AgentTurnInput(
                userText: "What two colours are in this image? Answer in one short sentence.",
                images: [AgentTurnImage(label: "Screen 1 of 1:", base64EncodedJPEG: testImageData.base64EncodedString())]
            ),
            onTextDelta: { streamedDeltas.append($0) }
        )
        #expect(streamedDeltas.joinedText == answer)
        #expect(answer.lowercased().contains("red") && answer.lowercased().contains("blue"))

        // Cancelling mid-stream interrupts the turn; the thread keeps working afterwards.
        let firstDeltaArrived = AsyncStream.makeStream(of: Void.self)
        let longTurnTask = Task {
            try await codexHarness.respond(
                to: AgentTurnInput(userText: "Count from 1 to 300, one number per line.", images: []),
                onTextDelta: { _ in firstDeltaArrived.continuation.yield() }
            )
        }
        for await _ in firstDeltaArrived.stream { break }
        longTurnTask.cancel()
        await #expect(throws: CancellationError.self) { try await longTurnTask.value }

        // The thread remembers the first turn.
        let followUpAnswer = try await codexHarness.respond(
            to: AgentTurnInput(userText: "Which two colours did I ask you about first? Reply with just the two words.", images: []),
            onTextDelta: { _ in }
        )
        #expect(followUpAnswer.lowercased().contains("red") && followUpAnswer.lowercased().contains("blue"))

        let latestStatus = try #require(statusCollector.latest)
        #expect(!latestStatus.isRunningWithoutLockdownFlags)
        #expect(latestStatus.activeModel != nil)
        #expect(latestStatus.availableModels.contains { $0.isDefault })

        let agentProcessIdentifier = try #require(await codexHarness.currentProcessIdentifier)
        await codexHarness.shutDown()
        statusTask.cancel()
        // The child is gone (and reaped): signalling its pid finds no process.
        #expect(kill(agentProcessIdentifier, 0) == -1 && errno == ESRCH)
    }

    private func resolveCodex() async throws -> (URL, [String: String]) {
        if let explicitExecutablePath = ProcessInfo.processInfo.environment["OPENCLICKY_CODEX_EXECUTABLE"] {
            let executableDirectoryPath = URL(fileURLWithPath: explicitExecutablePath).deletingLastPathComponent().path
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = executableDirectoryPath + ":" + (environment["PATH"] ?? "")
            let resolution = AgentExecutableLocator.resolve(
                executableName: "codex",
                environment: environment,
                homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser
            )
            guard case .found(let executableURL, let resolvedEnvironment) = resolution else {
                throw CocoaError(.fileNoSuchFile)
            }
            return (executableURL, resolvedEnvironment)
        }
        guard case .found(let executableURL, let environment) = await AgentExecutableLocator().resolve(.codex) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return (executableURL, environment)
    }
}

private final class StreamedTextCollector: Sendable {
    private let deltas = OSAllocatedUnfairLock(initialState: [String]())

    func append(_ delta: String) {
        deltas.withLock { $0.append(delta) }
    }

    var joinedText: String {
        deltas.withLock { $0.joined() }
    }
}

private final class StatusCollector: Sendable {
    private let latestStatus = OSAllocatedUnfairLock<CodexHarnessStatus?>(initialState: nil)

    func record(_ status: CodexHarnessStatus) {
        latestStatus.withLock { $0 = status }
    }

    var latest: CodexHarnessStatus? {
        latestStatus.withLock { $0 }
    }
}

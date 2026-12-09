import Foundation
import Testing
@testable import OpenClickyCore

struct ClaudeCodeHarnessLaunchTests {
    private func makeClaudeCodeHarness(for fakeClaude: FakeAgentExecutable) -> ClaudeCodeHarness {
        ClaudeCodeHarness(configuration: ClaudeCodeHarness.Configuration(
            executableURL: fakeClaude.executableURL,
            environment: fakeClaude.environment,
            workingDirectoryURL: fakeClaude.workingDirectoryURL,
            modelValue: nil,
            baseSystemPrompt: "Answer briefly."
        ))
    }

    // Regression: a turn whose task was already cancelled when it registered was never
    // answered, so its caller waited forever (fixed in both harnesses).
    @Test(.timeLimit(.minutes(1)))
    func alreadyCancelledTurnThrowsCancellationError() async throws {
        let fakeClaude = try FakeAgentExecutable(named: "claude", scriptBody: "exec cat > /dev/null")
        defer { fakeClaude.remove() }
        let claudeCodeHarness = makeClaudeCodeHarness(for: fakeClaude)
        let cancelledTurnTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await claudeCodeHarness.respond(to: AgentTurnInput(userText: "Hello", images: []), onTextDelta: { _ in })
        }
        await #expect(throws: CancellationError.self) { try await cancelledTurnTask.value }
        await claudeCodeHarness.shutDown()
    }

    // Chat starts with the flags jobs share (`ClaudeLockdownArguments`), then its own:
    // text deltas and no tools.
    @Test(.timeLimit(.minutes(1)))
    func chatLaunchesWithTheSharedLockdownFlags() async throws {
        let fakeClaude = try FakeAgentExecutable(named: "claude", scriptBody: """
            read initializeRequest
            echo '{"type":"control_response","response":{"subtype":"success","request_id":"openclicky-initialize-1"}}'
            exec cat > /dev/null
            """)
        defer { fakeClaude.remove() }
        let claudeCodeHarness = makeClaudeCodeHarness(for: fakeClaude)
        await claudeCodeHarness.start()
        for await status in claudeCodeHarness.statusUpdates where status.state == .ready {
            break
        }

        let invocation = try #require(try fakeClaude.invocations(startingWith: "-p").first)
        let expectedPrefix = (ClaudeLockdownArguments.arguments + ["--include-partial-messages", "--tools"]).joined(separator: " ")
        #expect(invocation.hasPrefix(expectedPrefix))
        #expect(invocation.contains("--no-session-persistence"))
        await claudeCodeHarness.shutDown()
    }

    // Regression: a process that exited while idle was relaunched at once, so one that
    // dies right after every start looped forever. With no turn sent to it, the
    // harness fails instead; the next turn or `start()` retries.
    @Test(.timeLimit(.minutes(1)))
    func idleExitBeforeAnyTurnFailsInsteadOfRelaunching() async throws {
        // Answers the first process's handshake, then exits.
        let fakeClaude = try FakeAgentExecutable(named: "claude", scriptBody: """
            read initializeRequest
            echo '{"type":"control_response","response":{"subtype":"success","request_id":"openclicky-initialize-1"}}'
            echo "crashed by the test" >&2
            exit 3
            """)
        defer { fakeClaude.remove() }
        let claudeCodeHarness = makeClaudeCodeHarness(for: fakeClaude)
        await claudeCodeHarness.start()

        let idleFailure = try #require(await claudeCodeHarness.firstReportedFailure())
        #expect(idleFailure.summary.contains("while idle"))
        #expect(idleFailure.privateDetail.contains("crashed by the test"))
        try await Task.sleep(for: FakeAgentExecutable.relaunchObservationWindow)
        #expect(try fakeClaude.invocations(startingWith: "-p").count == 1)
        await claudeCodeHarness.shutDown()
    }
}

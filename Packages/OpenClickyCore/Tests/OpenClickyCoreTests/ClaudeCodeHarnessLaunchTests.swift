import Foundation
import Testing
@testable import OpenClickyCore

struct ClaudeCodeHarnessLaunchTests {
    // Regression: a turn whose task was already cancelled when it registered was never
    // answered, so its caller waited forever (fixed in both harnesses).
    @Test(.timeLimit(.minutes(1)))
    func alreadyCancelledTurnThrowsCancellationError() async throws {
        let fakeClaude = try FakeAgentExecutable(named: "claude", scriptBody: "exec cat > /dev/null")
        defer { fakeClaude.remove() }
        let claudeCodeHarness = ClaudeCodeHarness(configuration: ClaudeCodeHarness.Configuration(
            executableURL: fakeClaude.executableURL,
            environment: fakeClaude.environment,
            workingDirectoryURL: fakeClaude.workingDirectoryURL,
            modelValue: nil,
            baseSystemPrompt: "Answer briefly."
        ))
        let cancelledTurnTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await claudeCodeHarness.respond(to: AgentTurnInput(userText: "Hello", images: []), onTextDelta: { _ in })
        }
        await #expect(throws: CancellationError.self) { try await cancelledTurnTask.value }
        await claudeCodeHarness.shutDown()
    }
}

import Foundation
import Testing
@testable import OpenClickyCore

struct CodexHarnessLaunchTests {
    // How long a harness that has failed is watched for a relaunch. A relaunch would
    // follow the failed process's exit within milliseconds (one actor hop); checking
    // that nothing happens can only be done over a window.
    private static let relaunchObservationWindow: Duration = .seconds(2)

    private func makeCodexHarness(for fakeCodex: FakeAgentExecutable) -> CodexHarness {
        CodexHarness(configuration: CodexHarness.Configuration(
            executableURL: fakeCodex.executableURL,
            environment: fakeCodex.environment,
            workingDirectoryURL: fakeCodex.workingDirectoryURL,
            model: nil,
            baseSystemPrompt: "Answer briefly.",
            clientVersion: "0.0.0-test"
        ))
    }

    private func firstFailure(of codexHarness: CodexHarness) async throws -> AgentHarnessFailure {
        var startupFailure: AgentHarnessFailure?
        for await status in codexHarness.statusUpdates {
            if case .failed(let failure) = status.state {
                startupFailure = failure
                break
            }
        }
        return try #require(startupFailure)
    }

    // Regression: Codex used to be restarted without the lockdown flags when it exited
    // during start-up with them, and without them it ran a command before the turn
    // tracker's interrupt landed. The harness must fail closed with the stderr the
    // panel shows, refuse turns, and never launch `app-server` without the flags.
    @Test(.timeLimit(.minutes(1)))
    func codexExitingBeforeInitializeFailsClosedWithoutRetryingWithoutLockdownFlags() async throws {
        let fakeCodex = try FakeAgentExecutable(named: "codex", scriptBody: """
            if [ "$1" = "app-server" ]; then
                echo "Error loading config: unknown variant for features.shell_tool" >&2
                exit 1
            fi
            echo '[{"name":"node_repl"}]'
            """)
        defer { fakeCodex.remove() }
        let codexHarness = makeCodexHarness(for: fakeCodex)
        await codexHarness.start()

        let startupFailure = try await firstFailure(of: codexHarness)
        // It may be the flags or the user's own config: both are named, neither assumed.
        #expect(startupFailure.summary.contains("safety settings"))
        #expect(startupFailure.summary.contains("Codex config"))
        #expect(startupFailure.privateDetail.contains("unknown variant for features.shell_tool"))

        // A turn relaunches with the flags, fails the same way, and never starts.
        await #expect(throws: AgentTurnError.harnessUnavailable(startupFailure)) {
            try await codexHarness.respond(to: AgentTurnInput(userText: "Hello", images: []), onTextDelta: { _ in })
        }
        await codexHarness.shutDown()

        let appServerInvocations = try fakeCodex.invocations(startingWith: "app-server")
        #expect(appServerInvocations.count == 2)
        for appServerInvocation in appServerInvocations {
            #expect(appServerInvocation.contains("-c features.shell_tool=false"))
            #expect(appServerInvocation.contains(#"-c mcp_servers.node_repl={command="/usr/bin/true",enabled=false}"#))
            #expect(appServerInvocation.contains("-c notify=[]"))
        }
    }

    // Regression: failing while the process was still alive left its exit to be
    // handled as a crash, which relaunched Codex, which failed again, forever.
    @Test(.timeLimit(.minutes(1)))
    func failingWithALiveProcessDoesNotRelaunchIt() async throws {
        let fakeCodex = try FakeAgentExecutable(named: "codex", scriptBody: """
            if [ "$1" = "app-server" ]; then
                read initializeRequest
                echo '{"id":1,"error":{"code":-32600,"message":"initialize rejected by the test"}}'
                exit 0
            fi
            echo '[]'
            """)
        defer { fakeCodex.remove() }
        let codexHarness = makeCodexHarness(for: fakeCodex)
        await codexHarness.start()

        // One task reads every status (the stream has a single consumer): it returns
        // the first status after the failure, or nil when cancelled first.
        let statusAfterFailureTask = Task { () -> AgentHarnessStatus? in
            var sawFailure = false
            for await status in codexHarness.statusUpdates {
                if sawFailure {
                    return status
                }
                if case .failed(let failure) = status.state {
                    #expect(failure.privateDetail.contains("initialize rejected by the test"))
                    sawFailure = true
                }
            }
            return nil
        }
        try await Task.sleep(for: Self.relaunchObservationWindow)
        statusAfterFailureTask.cancel()
        let statusAfterFailure = await statusAfterFailureTask.value
        #expect(statusAfterFailure == nil, "The harness published \(String(describing: statusAfterFailure)) after failing")
        #expect(try fakeCodex.invocations(startingWith: "app-server").count == 1)
        await codexHarness.shutDown()
    }

    // An MCP server `-c` can't address can't be turned off, and its tool calls would go
    // out before the turn tracker could stop them, so Codex isn't started at all. The
    // panel names the server (only ever logged privately).
    @Test(.timeLimit(.minutes(1)))
    func anMCPServerThatCantBeTurnedOffKeepsCodexFromStarting() async throws {
        let fakeCodex = try FakeAgentExecutable(named: "codex", scriptBody: """
            echo '[{"name":"board"},{"name":"team.tools"}]'
            """)
        defer { fakeCodex.remove() }
        let codexHarness = makeCodexHarness(for: fakeCodex)
        await codexHarness.start()

        let startupFailure = try await firstFailure(of: codexHarness)
        #expect(startupFailure.summary.contains("~/.codex/config.toml"))
        #expect(startupFailure.privateDetail == "team.tools")
        #expect(!startupFailure.summary.contains("team.tools"))
        await codexHarness.shutDown()
        #expect(try fakeCodex.invocations(startingWith: "app-server").isEmpty)
    }

    // Regression: a turn whose task was already cancelled when it registered was never
    // answered, so its caller waited forever.
    @Test(.timeLimit(.minutes(1)))
    func alreadyCancelledTurnThrowsCancellationError() async throws {
        let fakeCodex = try FakeAgentExecutable(named: "codex", scriptBody: """
            if [ "$1" = "app-server" ]; then
                exec cat > /dev/null
            fi
            echo '[]'
            """)
        defer { fakeCodex.remove() }
        let codexHarness = makeCodexHarness(for: fakeCodex)
        let cancelledTurnTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await codexHarness.respond(to: AgentTurnInput(userText: "Hello", images: []), onTextDelta: { _ in })
        }
        await #expect(throws: CancellationError.self) { try await cancelledTurnTask.value }
        await codexHarness.shutDown()
    }
}

struct ClaudeCodeHarnessCancellationTests {
    // Regression: the same never-answered cancelled turn, in the Claude Code harness.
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

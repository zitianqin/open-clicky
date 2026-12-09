import Foundation
import Testing
@testable import OpenClickyCore

struct CodexHarnessLaunchTests {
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

        let startupFailure = try #require(await codexHarness.firstReportedFailure())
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
        try await Task.sleep(for: FakeAgentExecutable.relaunchObservationWindow)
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

        let startupFailure = try #require(await codexHarness.firstReportedFailure())
        #expect(startupFailure.description.hasPrefix("Codex wasn't started because OpenClicky can't turn off these MCP servers: team.tools. Rename them in ~/.codex/config.toml"))
        #expect(!startupFailure.summary.contains("team.tools"))
        await codexHarness.shutDown()
        #expect(try fakeCodex.invocations(startingWith: "app-server").isEmpty)
    }

    // `codex mcp list` decides which MCP servers get turned off, so it must see the
    // same project config as `app-server`: both run in the agent's working directory.
    @Test(.timeLimit(.minutes(1)))
    func mcpServerListRunsInTheSameDirectoryAsTheAppServer() async throws {
        let fakeCodex = try FakeAgentExecutable(named: "codex", scriptBody: """
            echo "working-directory $(pwd -P)" >> "$INVOCATION_LOG_PATH"
            if [ "$1" = "app-server" ]; then
                exit 1
            fi
            echo '[]'
            """)
        defer { fakeCodex.remove() }
        let codexHarness = makeCodexHarness(for: fakeCodex)
        await codexHarness.start()
        _ = await codexHarness.firstReportedFailure()
        await codexHarness.shutDown()

        // The scratch directory is under /var, a symlink to /private/var.
        let resolvedWorkingDirectoryPath = try #require(realpath(fakeCodex.workingDirectoryURL.path, nil).map { resolvedPath in
            defer { free(resolvedPath) }
            return String(cString: resolvedPath)
        })
        #expect(try fakeCodex.invocations(startingWith: "working-directory") == Array(repeating: "working-directory \(resolvedWorkingDirectoryPath)", count: 2))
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

    // Answers `initialize` and `thread/start` (request ids 1 and 2), as a fresh
    // process does, then runs the shell command line `afterThreadStarted`.
    private func fakeCodexWithAReadyThread(afterThreadStarted: String) throws -> FakeAgentExecutable {
        try FakeAgentExecutable(named: "codex", scriptBody: """
            if [ "$1" = "app-server" ]; then
                read initializeRequest
                echo '{"id":1,"result":{}}'
                read initializedNotification
                read threadStartRequest
                echo '{"id":2,"result":{"thread":{"id":"thread-1"},"model":"test-model"}}'
                \(afterThreadStarted)
            fi
            echo '[]'
            """)
    }

    // Regression: a process that exited while idle was relaunched at once, so one that
    // dies right after every start looped forever. With no turn sent to it, the
    // harness fails instead; the next turn or `start()` retries.
    @Test(.timeLimit(.minutes(1)))
    func idleExitBeforeAnyTurnFailsInsteadOfRelaunching() async throws {
        let fakeCodex = try fakeCodexWithAReadyThread(afterThreadStarted: #"echo "crashed by the test" >&2; exit 3"#)
        defer { fakeCodex.remove() }
        let codexHarness = makeCodexHarness(for: fakeCodex)
        await codexHarness.start()

        let idleFailure = try #require(await codexHarness.firstReportedFailure())
        #expect(idleFailure.summary.contains("while idle"))
        #expect(idleFailure.privateDetail.contains("crashed by the test"))
        try await Task.sleep(for: FakeAgentExecutable.relaunchObservationWindow)
        #expect(try fakeCodex.invocations(startingWith: "app-server").count == 1)
        await codexHarness.shutDown()
    }

    // Forbidden activity from a process that hasn't been sent a turn (here a hook,
    // which an admin-managed config can keep on) would repeat after every relaunch, so
    // the harness fails instead of replacing the process forever.
    @Test(.timeLimit(.minutes(1)))
    func forbiddenActivityBeforeAnyTurnFailsInsteadOfRelaunching() async throws {
        let fakeCodex = try fakeCodexWithAReadyThread(afterThreadStarted: #"echo '{"method":"hook/started","params":{"threadId":"thread-1","run":{}}}'; exec cat > /dev/null"#)
        defer { fakeCodex.remove() }
        let codexHarness = makeCodexHarness(for: fakeCodex)
        await codexHarness.start()

        let forbiddenActivityFailure = try #require(await codexHarness.firstReportedFailure())
        #expect(forbiddenActivityFailure.summary.contains("before it was asked anything"))
        try await Task.sleep(for: FakeAgentExecutable.relaunchObservationWindow)
        #expect(try fakeCodex.invocations(startingWith: "app-server").count == 1)
        await codexHarness.shutDown()
    }
}

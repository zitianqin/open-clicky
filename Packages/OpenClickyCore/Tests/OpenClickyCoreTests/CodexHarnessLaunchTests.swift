import Foundation
import Testing
@testable import OpenClickyCore

struct CodexHarnessLaunchTests {
    // A stand-in `codex` that lists one MCP server and, as `app-server`, exits before
    // answering `initialize` the way Codex does on a config value it doesn't accept.
    // Each invocation's arguments are appended to the file at $INVOCATION_LOG_PATH.
    private static let codexRejectingLockdownFlagsScript = """
        #!/bin/sh
        echo "$*" >> "$INVOCATION_LOG_PATH"
        if [ "$1" = "app-server" ]; then
            echo "Error loading config: unknown variant for features.shell_tool" >&2
            exit 1
        fi
        echo '[{"name":"node_repl"}]'
        """

    // Regression: Codex used to be restarted without the lockdown flags when it exited
    // during start-up with them, and without them it ran a command before the turn
    // tracker's interrupt landed. The harness must fail closed with a reason the app
    // can show, refuse turns, and never launch `app-server` without the flags.
    @Test(.timeLimit(.minutes(1)))
    func codexExitingBeforeInitializeFailsClosedWithoutRetryingWithoutLockdownFlags() async throws {
        let scratchDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexHarnessLaunchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDirectoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDirectoryURL) }

        let fakeCodexExecutableURL = scratchDirectoryURL.appendingPathComponent("codex")
        try Self.codexRejectingLockdownFlagsScript.write(to: fakeCodexExecutableURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCodexExecutableURL.path)
        let invocationLogURL = scratchDirectoryURL.appendingPathComponent("invocations.log")

        let codexHarness = CodexHarness(configuration: CodexHarness.Configuration(
            executableURL: fakeCodexExecutableURL,
            environment: ["INVOCATION_LOG_PATH": invocationLogURL.path],
            workingDirectoryURL: scratchDirectoryURL.appendingPathComponent("workspace", isDirectory: true),
            model: nil,
            baseSystemPrompt: "Answer briefly.",
            clientVersion: "0.0.0-test"
        ))
        await codexHarness.start()

        var startupFailure: AgentHarnessFailure?
        for await status in codexHarness.statusUpdates {
            if case .failed(let failure) = status.state {
                startupFailure = failure
                break
            }
        }
        let lockdownFailure = try #require(startupFailure)
        #expect(lockdownFailure.reason == .lockdownFlagsRejected)
        #expect(lockdownFailure.summary.contains("Update Codex"))
        #expect(lockdownFailure.privateDetail.contains("unknown variant for features.shell_tool"))

        // A turn relaunches with the flags, fails the same way, and never starts.
        await #expect(throws: AgentTurnError.harnessUnavailable(lockdownFailure)) {
            try await codexHarness.respond(to: AgentTurnInput(userText: "Hello", images: []), onTextDelta: { _ in })
        }
        await codexHarness.shutDown()

        let appServerInvocations = try String(contentsOf: invocationLogURL, encoding: .utf8)
            .split(separator: "\n")
            .filter { $0.hasPrefix("app-server") }
        #expect(appServerInvocations.count == 2)
        for appServerInvocation in appServerInvocations {
            #expect(appServerInvocation.contains("-c features.shell_tool=false"))
            #expect(appServerInvocation.contains("-c mcp_servers.node_repl.enabled=false"))
        }
    }
}

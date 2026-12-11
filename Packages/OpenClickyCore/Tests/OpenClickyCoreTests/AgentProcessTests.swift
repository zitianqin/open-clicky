import Foundation
import Testing
@testable import OpenClickyCore

struct AgentProcessTests {
    // Regression: stdout read through `FileHandle.bytes` only arrived once the child's
    // stdin closed, so a streamed turn produced nothing until it timed out. A line the
    // child echoes must arrive while its stdin is still open.
    @Test(.timeLimit(.minutes(1)))
    func linesArriveWhileTheChildIsStillRunning() async throws {
        let echoProcess = try AgentProcess.launch(
            executableURL: URL(fileURLWithPath: "/bin/cat"),
            arguments: [],
            environment: [:],
            workingDirectoryURL: FileManager.default.temporaryDirectory,
            generation: 7
        )
        echoProcess.enqueueLineWrite("{\"text\":\"line\u{2028}separator stays inside the line\"}") { writeError in
            Issue.record("Writing to cat failed: \(writeError)")
        }

        var eventIterator = echoProcess.events.makeAsyncIterator()
        #expect(await eventIterator.next() == .standardOutputLine("{\"text\":\"line\u{2028}separator stays inside the line\"}"))

        // Closing stdin is how agent CLIs are told to exit.
        echoProcess.closeStandardInput()
        #expect(await eventIterator.next() == .exited(AgentProcessExitReport(generation: 7, exitStatus: .exited(exitCode: 0), recentStandardError: "")))
        #expect(await eventIterator.next() == nil)
    }

    // A command started in a process group of its own (as Codex starts each command,
    // FINDINGS §37) is out of reach of a signal to the child's group, and once the child
    // has gone it can't be found. `terminate()` must end it first.
    @Test(.timeLimit(.minutes(1)))
    func terminateEndsCommandsTheChildStartedInTheirOwnProcessGroups() async throws {
        // `set -m` turns on job control, which puts the background `sleep` in a group of
        // its own; the shell prints its pid, then waits.
        let shellProcess = try AgentProcess.launch(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "set -m; /bin/sleep 600 & echo $!; wait"],
            environment: [:],
            workingDirectoryURL: FileManager.default.temporaryDirectory,
            generation: 1,
            endsDescendantProcessGroupsWhenSignalled: true
        )
        var eventIterator = shellProcess.events.makeAsyncIterator()
        guard case .standardOutputLine(let sleepProcessIdentifierLine)? = await eventIterator.next(),
              let sleepProcessIdentifier = pid_t(sleepProcessIdentifierLine) else {
            Issue.record("The shell didn't print the command's pid")
            return
        }
        let sleepIdentity = try #require(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: sleepProcessIdentifier))
        #expect(sleepIdentity.processGroupID == sleepProcessIdentifier)
        #expect(sleepIdentity.processGroupID != shellProcess.processIdentifier)

        shellProcess.terminate()
        while let event = await eventIterator.next() {
            if case .exited = event { break }
        }
        // The command was killed, not left to launchd: it is gone or a zombie waiting
        // to be reaped.
        var isCommandStillRunning = SystemJobProcessLivenessChecker().isProcessRunning(sleepIdentity)
        for _ in 0..<50 where isCommandStillRunning {
            try await Task.sleep(for: .milliseconds(20))
            isCommandStillRunning = SystemJobProcessLivenessChecker().isProcessRunning(sleepIdentity)
        }
        #expect(!isCommandStillRunning)
    }
}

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

    // A sandboxed command can join a group led by a process outside the job's tree (the
    // chat's app-server, another job) with `setpgid`. `terminate()` must not signal that
    // group: only groups led by a descendant are the job's own.
    @Test(.timeLimit(.minutes(1)))
    func terminateLeavesAGroupADescendantJoinedButDoesNotLead() async throws {
        let outsideGroupLeader = try AgentProcess.launch(
            executableURL: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["600"],
            environment: [:],
            workingDirectoryURL: FileManager.default.temporaryDirectory,
            generation: 1
        )
        // Ends the leader and the descendant that joined its group.
        defer { outsideGroupLeader.terminate() }
        let outsideLeaderIdentity = try #require(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: outsideGroupLeader.processIdentifier))
        #expect(outsideLeaderIdentity.processGroupID == outsideGroupLeader.processIdentifier)

        // The descendant moves into the outside leader's group, prints its pid, lets go of
        // the shell's output pipes (which would keep the exit report waiting), then waits.
        let joiningScript = "setpgrp(0, $ARGV[0]) or die; $| = 1; print \"$$\\n\"; open(STDOUT, '>', '/dev/null'); open(STDERR, '>', '/dev/null'); sleep 600;"
        let shellProcess = try AgentProcess.launch(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "/usr/bin/perl -e \"$0\" \"$1\" & wait", joiningScript, String(outsideGroupLeader.processIdentifier)],
            environment: [:],
            workingDirectoryURL: FileManager.default.temporaryDirectory,
            generation: 2,
            endsDescendantProcessGroupsWhenSignalled: true
        )
        var eventIterator = shellProcess.events.makeAsyncIterator()
        guard case .standardOutputLine(let joinedProcessIdentifierLine)? = await eventIterator.next(),
              let joinedProcessIdentifier = pid_t(joinedProcessIdentifierLine) else {
            Issue.record("The descendant didn't join the outside group")
            return
        }
        let joinedIdentity = try #require(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: joinedProcessIdentifier))
        #expect(joinedIdentity.processGroupID == outsideGroupLeader.processIdentifier)

        shellProcess.terminate()
        while let event = await eventIterator.next() {
            if case .exited = event { break }
        }
        #expect(SystemJobProcessLivenessChecker().isProcessRunning(outsideLeaderIdentity))
        #expect(SystemJobProcessLivenessChecker().isProcessRunning(joinedIdentity))
    }
}

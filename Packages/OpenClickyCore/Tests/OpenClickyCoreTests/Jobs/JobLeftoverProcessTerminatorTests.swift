import Darwin
import Foundation
import os
import Testing
@testable import OpenClickyCore

// Real processes stand in for leftover job CLIs. Every signal goes through a guard that
// only lets signals reach the test's own throwaway process (or its group), so a bug can
// never signal the test runner or anything else.
struct JobLeftoverProcessTerminatorTests {
    // Short, so the "never exits" path finishes quickly; long enough for a process to
    // die after a signal on a loaded machine.
    private static let testGracePeriod: Duration = .milliseconds(500)

    // Records every signal; sends it only to `allowedProcessIdentifier` (or the group it
    // leads) and only while `deliversSignals`.
    private final class GuardedSignalSender: JobProcessSignalSending {
        let allowedProcessIdentifier: pid_t
        let deliversSignals: Bool
        private let sentSignals = OSAllocatedUnfairLock(initialState: [SentSignal]())

        struct SentSignal: Hashable {
            let signalNumber: Int32
            let signalTarget: JobProcessSignalTarget
        }

        init(allowedProcessIdentifier: pid_t, deliversSignals: Bool = true) {
            self.allowedProcessIdentifier = allowedProcessIdentifier
            self.deliversSignals = deliversSignals
        }

        var signals: [SentSignal] {
            sentSignals.withLock { $0 }
        }

        func send(_ signalNumber: Int32, to signalTarget: JobProcessSignalTarget) -> Int32? {
            sentSignals.withLock { $0.append(SentSignal(signalNumber: signalNumber, signalTarget: signalTarget)) }
            let isAllowed = signalTarget == .process(processIdentifier: allowedProcessIdentifier)
                || signalTarget == .processGroup(processGroupID: allowedProcessIdentifier)
            guard isAllowed else {
                Issue.record("Refused to send signal \(signalNumber) to \(signalTarget)")
                return EPERM
            }
            guard deliversSignals else { return nil }
            return SystemJobProcessSignalSender().send(signalNumber, to: signalTarget)
        }
    }

    private func spawnLeaderOfItsOwnGroup(shellCommand: String) throws -> SpawnedChildProcess {
        try SpawnedChildProcess.spawn(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", shellCommand],
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectoryURL: nil,
            standardInputSource: .nullDevice
        )
    }

    private func leftover(_ processIdentity: JobProcessIdentity) -> JobLeftoverProcess {
        JobLeftoverProcess(jobID: JobID(uuid: UUID()), processIdentity: processIdentity)
    }

    // The whole group goes: a CLI that ignores SIGTERM, and the tool it started, both
    // end with SIGKILL.
    @Test(.timeLimit(.minutes(1)))
    func endsTheGroupOfACLIThatIgnoresTermination() async throws {
        let leftoverCLI = try spawnLeaderOfItsOwnGroup(shellCommand: "trap '' TERM; /bin/sleep 600 & echo $!; wait")
        let toolProcessIdentifier = try #require(pid_t(String(decoding: leftoverCLI.standardOutputReader.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let toolExitWatch = ProcessExitWatch(processIdentifier: toolProcessIdentifier)
        defer { toolExitWatch.stopWatching() }
        await toolExitWatch.armAndWaitUntilWatching()
        let leftoverIdentity = try #require(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: leftoverCLI.processIdentifier))
        #expect(leftoverIdentity.processGroupID == leftoverCLI.processIdentifier)
        let signalSender = GuardedSignalSender(allowedProcessIdentifier: leftoverCLI.processIdentifier)

        let ending = await JobLeftoverProcessTerminator(gracePeriod: Self.testGracePeriod, signalSender: signalSender)
            .endLeftoverProcess(leftover(leftoverIdentity))

        #expect(ending == .exitedAfterKill)
        #expect(signalSender.signals == [
            .init(signalNumber: SIGTERM, signalTarget: .processGroup(processGroupID: leftoverCLI.processIdentifier)),
            .init(signalNumber: SIGKILL, signalTarget: .processGroup(processGroupID: leftoverCLI.processIdentifier)),
        ])
        #expect(await toolExitWatch.waitForExit(within: .seconds(5)))
        _ = await leftoverCLI.waitForExit()
    }

    // A process that exited before the watch was armed counts as exited: nothing is
    // signalled, and nothing waits.
    @Test(.timeLimit(.minutes(1)))
    func processThatExitedBeforeArmingIsNotSignalled() async throws {
        let leftoverCLI = try spawnLeaderOfItsOwnGroup(shellCommand: "exec /bin/sleep 600")
        let leftoverIdentity = try #require(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: leftoverCLI.processIdentifier))
        leftoverCLI.signalProcessGroup(SIGKILL)
        _ = await leftoverCLI.waitForExit()
        let signalSender = GuardedSignalSender(allowedProcessIdentifier: leftoverCLI.processIdentifier)

        let ending = await JobLeftoverProcessTerminator(gracePeriod: Self.testGracePeriod, signalSender: signalSender)
            .endLeftoverProcess(leftover(leftoverIdentity))

        #expect(ending == .alreadyExited)
        #expect(signalSender.signals.isEmpty)
    }

    // A pid now held by another process (a different start time) is never signalled.
    @Test(.timeLimit(.minutes(1)))
    func reusedProcessIdentifierIsNotSignalled() async throws {
        let unrelatedProcess = try spawnLeaderOfItsOwnGroup(shellCommand: "exec /bin/sleep 600")
        let currentIdentity = try #require(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: unrelatedProcess.processIdentifier))
        let recordedIdentity = JobProcessIdentity(
            processIdentifier: currentIdentity.processIdentifier,
            startTimeMicrosecondsSince1970: currentIdentity.startTimeMicrosecondsSince1970 - 1,
            processGroupID: currentIdentity.processGroupID
        )
        let signalSender = GuardedSignalSender(allowedProcessIdentifier: unrelatedProcess.processIdentifier)

        let ending = await JobLeftoverProcessTerminator(gracePeriod: Self.testGracePeriod, signalSender: signalSender)
            .endLeftoverProcess(leftover(recordedIdentity))

        #expect(ending == .alreadyExited)
        #expect(signalSender.signals.isEmpty)
        unrelatedProcess.signalProcessGroup(SIGKILL)
        _ = await unrelatedProcess.waitForExit()
    }

    // Starts `/bin/sleep` in the test runner's own process group (no new group, unlike
    // `SpawnedChildProcess` and Foundation's `Process`), with no inherited descriptors,
    // so a sleep left behind can't hold the test runner's output open.
    private func spawnSleepInOurOwnGroup() throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        for standardDescriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            posix_spawn_file_actions_addopen(&fileActions, standardDescriptor, "/dev/null", O_RDWR, 0)
        }
        var spawnAttributes: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttributes)
        defer { posix_spawnattr_destroy(&spawnAttributes) }
        // Default signal handling, as the test runner may ignore or block SIGTERM.
        posix_spawnattr_setflags(&spawnAttributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var everySignal = sigset_t()
        sigfillset(&everySignal)
        posix_spawnattr_setsigdefault(&spawnAttributes, &everySignal)
        var emptySignalMask = sigset_t()
        sigemptyset(&emptySignalMask)
        posix_spawnattr_setsigmask(&spawnAttributes, &emptySignalMask)
        var processIdentifier: pid_t = 0
        let argumentPointers: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("600"), nil]
        defer { argumentPointers.forEach { free($0) } }
        let spawnResult = posix_spawn(&processIdentifier, "/bin/sleep", &fileActions, &spawnAttributes, argumentPointers, nil)
        try #require(spawnResult == 0)
        return processIdentifier
    }

    // A process in OpenClicky's own group is signalled alone; the group, which holds the
    // app itself (here: the test runner), never is.
    @Test(.timeLimit(.minutes(1)))
    func processInOurOwnGroupIsSignalledAloneNeverItsGroup() async throws {
        let sleepProcessIdentifier = try spawnSleepInOurOwnGroup()
        // Our unreaped child, so its pid can't have been reused yet.
        defer {
            kill(sleepProcessIdentifier, SIGKILL)
            var waitStatus: Int32 = 0
            waitpid(sleepProcessIdentifier, &waitStatus, 0)
        }
        let leftoverIdentity = try #require(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: sleepProcessIdentifier))
        #expect(leftoverIdentity.processGroupID == getpgrp())
        let signalSender = GuardedSignalSender(allowedProcessIdentifier: sleepProcessIdentifier)

        let ending = await JobLeftoverProcessTerminator(gracePeriod: Self.testGracePeriod, signalSender: signalSender)
            .endLeftoverProcess(leftover(leftoverIdentity))

        #expect(ending == .exitedAfterTermination)
        #expect(signalSender.signals == [.init(signalNumber: SIGTERM, signalTarget: .process(processIdentifier: sleepProcessIdentifier))])
    }

    // A recorded group that isn't the one the process is in now is never signalled.
    @Test(.timeLimit(.minutes(1)))
    func mismatchedRecordedGroupIsNotSignalled() async throws {
        let leftoverCLI = try spawnLeaderOfItsOwnGroup(shellCommand: "exec /bin/sleep 600")
        let currentIdentity = try #require(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: leftoverCLI.processIdentifier))
        let recordedIdentity = JobProcessIdentity(
            processIdentifier: currentIdentity.processIdentifier,
            startTimeMicrosecondsSince1970: currentIdentity.startTimeMicrosecondsSince1970,
            processGroupID: getpgrp()
        )
        let signalSender = GuardedSignalSender(allowedProcessIdentifier: leftoverCLI.processIdentifier)

        let ending = await JobLeftoverProcessTerminator(gracePeriod: Self.testGracePeriod, signalSender: signalSender)
            .endLeftoverProcess(leftover(recordedIdentity))

        #expect(ending == .exitedAfterTermination)
        #expect(signalSender.signals == [.init(signalNumber: SIGTERM, signalTarget: .process(processIdentifier: leftoverCLI.processIdentifier))])
        _ = await leftoverCLI.waitForExit()
    }

    // A process that never exits (its signals are held back here) is given SIGTERM,
    // SIGKILL and two grace periods, then reported still running.
    @Test(.timeLimit(.minutes(1)))
    func processThatNeverExitsIsReportedAfterTheBound() async throws {
        let leftoverCLI = try spawnLeaderOfItsOwnGroup(shellCommand: "exec /bin/sleep 600")
        let leftoverIdentity = try #require(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: leftoverCLI.processIdentifier))
        let signalSender = GuardedSignalSender(allowedProcessIdentifier: leftoverCLI.processIdentifier, deliversSignals: false)

        let endingStart = ContinuousClock.now
        let ending = await JobLeftoverProcessTerminator(gracePeriod: Self.testGracePeriod, signalSender: signalSender)
            .endLeftoverProcess(leftover(leftoverIdentity))
        let endingDuration = ContinuousClock.now - endingStart

        #expect(ending == .stillRunning)
        #expect(signalSender.signals.map(\.signalNumber) == [SIGTERM, SIGKILL])
        #expect(endingDuration >= Self.testGracePeriod * 2)
        leftoverCLI.signalProcessGroup(SIGKILL)
        _ = await leftoverCLI.waitForExit()
    }
}

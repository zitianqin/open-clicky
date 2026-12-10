import Darwin
import Dispatch
import Foundation
import os

// How ending a leftover job process went.
public enum JobLeftoverProcessEnding: Hashable, Sendable {
    // Gone by the time it was checked: exited, a zombie, or its pid now belongs to
    // another process (a different kernel start time).
    case alreadyExited
    case exitedAfterTermination
    case exitedAfterKill
    // Still there after SIGKILL and one more grace period, or not safe to signal at all.
    // The job's record keeps the process (`JobStore.finishLaunchRecovery` sees it alive),
    // so the job can't be resumed into a second process on the same session.
    case stillRunning
}

// What a signal goes to.
enum JobProcessSignalTarget: Hashable, Sendable {
    case processGroup(processGroupID: pid_t)
    case process(processIdentifier: pid_t)
}

// Sends signals; injected so tests can guard against signalling anything but their own
// child.
protocol JobProcessSignalSending: Sendable {
    // Returns the `errno` of a failed send, nil on success.
    func send(_ signalNumber: Int32, to signalTarget: JobProcessSignalTarget) -> Int32?
}

struct SystemJobProcessSignalSender: JobProcessSignalSending {
    func send(_ signalNumber: Int32, to signalTarget: JobProcessSignalTarget) -> Int32? {
        let sendResult: Int32
        switch signalTarget {
        case .processGroup(let processGroupID):
            sendResult = killpg(processGroupID, signalNumber)
        case .process(let processIdentifier):
            sendResult = kill(processIdentifier, signalNumber)
        }
        return sendResult == 0 ? nil : errno
    }
}

// Ends a job's CLI process that an earlier OpenClicky left running (it crashed or was
// force-quit mid-job), at launch, before the job's record is recovered. Such a process
// isn't our child, so nothing reaps it here and its pid could be reused by an unrelated
// process at any moment; every step checks it is still the recorded process:
//
// 1. Watch for its exit (kqueue, which works for any process of this user) BEFORE
//    re-reading its identity: once the watch is armed, an exit can't be missed, and a
//    process that is gone (exited, a zombie, or its pid reused) counts as exited.
// 2. Choose what to signal from the re-read identity: its whole process group only when
//    the group is the one recorded, the process leads it (`SpawnedChildProcess` makes
//    every job CLI a group leader) and it isn't OpenClicky's own group. Otherwise the
//    process alone.
// 3. SIGTERM; if it hasn't exited within `gracePeriod`, SIGKILL, re-reading the identity
//    right before each signal; then wait one more `gracePeriod` and move on.
//
// The pid can still be reused in the instant between a re-read and its signal; macOS
// has no way to signal a non-child by a handle that pins it. Members of the group that
// outlive the CLI, or left it (a tool's subprocess such as ripgrep, if the CLI died
// without reaping it), aren't hunted down: only the group as it is when signalled is
// reached.
public struct JobLeftoverProcessTerminator: Sendable {
    // The interval `AgentProcess.shutDown()` escalates by, reused rather than adding
    // another timing constant: the same CLIs, the same expected wind-down.
    let gracePeriod: Duration
    let signalSender: any JobProcessSignalSending
    let ownProcessGroupID: pid_t
    let ownProcessIdentifier: pid_t

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "JobLeftoverProcessTerminator")

    public init() {
        self.init(gracePeriod: AgentProcess.gracefulExitPeriod, signalSender: SystemJobProcessSignalSender())
    }

    init(gracePeriod: Duration, signalSender: any JobProcessSignalSending) {
        self.gracePeriod = gracePeriod
        self.signalSender = signalSender
        ownProcessGroupID = getpgrp()
        ownProcessIdentifier = getpid()
    }

    // Returns once the process is gone, or after the last grace period.
    public func endLeftoverProcess(_ leftoverProcess: JobLeftoverProcess) async -> JobLeftoverProcessEnding {
        let recordedProcessIdentity = leftoverProcess.processIdentity
        let jobShortID = leftoverProcess.jobID.shortID.rawValue
        let exitWatch = ProcessExitWatch(processIdentifier: recordedProcessIdentity.processIdentifier)
        defer { exitWatch.stopWatching() }
        await exitWatch.armAndWaitUntilWatching()

        for (signalNumber, endingIfItExits) in [(SIGTERM, JobLeftoverProcessEnding.exitedAfterTermination), (SIGKILL, .exitedAfterKill)] {
            let signalTarget: JobProcessSignalTarget
            switch exitWatch.hasExited ? .gone : checkIsStillTheRecordedProcess(recordedProcessIdentity) {
            case .gone:
                return signalNumber == SIGTERM ? .alreadyExited : .exitedAfterTermination
            case .notSafeToSignal:
                Self.logger.error("Not signalling job \(jobShortID, privacy: .public)'s leftover process \(recordedProcessIdentity.processIdentifier): its pid can't be signalled safely")
                return .stillRunning
            case .stillRunning(let safeSignalTarget):
                signalTarget = safeSignalTarget
            }
            if let sendErrorNumber = signalSender.send(signalNumber, to: signalTarget) {
                Self.logger.error("Signal \(signalNumber) to job \(jobShortID, privacy: .public)'s leftover \(String(describing: signalTarget), privacy: .public) failed: \(String(cString: strerror(sendErrorNumber)), privacy: .public)")
            }
            if await exitWatch.waitForExit(within: gracePeriod) {
                return endingIfItExits
            }
        }
        Self.logger.error("Job \(jobShortID, privacy: .public)'s leftover process \(recordedProcessIdentity.processIdentifier) survived SIGKILL; its job keeps the session claim")
        return .stillRunning
    }

    private enum RecordedProcessCheck {
        // Exited, a zombie, or its pid now belongs to another process.
        case gone
        // A pid that addresses many processes (0, negatives), launchd, or OpenClicky
        // itself. Only an edited record could hold one.
        case notSafeToSignal
        case stillRunning(signalTarget: JobProcessSignalTarget)
    }

    // Re-reads the process from the kernel and decides what a signal may go to.
    private func checkIsStillTheRecordedProcess(_ recordedProcessIdentity: JobProcessIdentity) -> RecordedProcessCheck {
        let processIdentifier = recordedProcessIdentity.processIdentifier
        guard let currentProcessIdentity = SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: processIdentifier),
              currentProcessIdentity.startTimeMicrosecondsSince1970 == recordedProcessIdentity.startTimeMicrosecondsSince1970 else {
            return .gone
        }
        guard processIdentifier > 1, processIdentifier != ownProcessIdentifier else {
            return .notSafeToSignal
        }
        let processGroupID = recordedProcessIdentity.processGroupID
        let isSafeToSignalTheGroup = currentProcessIdentity.processGroupID == processGroupID
            && processGroupID == processIdentifier
            && processGroupID != ownProcessGroupID
        guard isSafeToSignalTheGroup else {
            Self.logger.error("Leftover process \(processIdentifier) is in group \(currentProcessIdentity.processGroupID) (recorded \(processGroupID), OpenClicky's \(self.ownProcessGroupID)); signalling it alone")
            return .stillRunning(signalTarget: .process(processIdentifier: processIdentifier))
        }
        return .stillRunning(signalTarget: .processGroup(processGroupID: processGroupID))
    }
}

// Watches one process, child or not, for its exit through a kqueue-backed dispatch
// source.
final class ProcessExitWatch: Sendable {
    private struct State {
        var hasExited = false
        var armingContinuation: CheckedContinuation<Void, Never>?
        var exitWaitContinuation: CheckedContinuation<Bool, Never>?
        // Tells a grace-period deadline apart from a later wait's.
        var exitWaitNumber = 0
        var exitEventSource: (any DispatchSourceProcess)?
    }

    private let processIdentifier: pid_t
    private let state = OSAllocatedUnfairLock(initialState: State())
    private static let watchQueue = DispatchQueue(label: "com.openclicky.core.process-exit-watch")

    init(processIdentifier: pid_t) {
        self.processIdentifier = processIdentifier
    }

    var hasExited: Bool {
        state.withLock { $0.hasExited }
    }

    // Returns once the kernel is watching the process, or has reported it gone (a
    // registration for a pid that no longer exists is delivered as its exit).
    func armAndWaitUntilWatching() async {
        await withCheckedContinuation { armingContinuation in
            let exitEventSource = DispatchSource.makeProcessSource(identifier: processIdentifier, eventMask: .exit, queue: Self.watchQueue)
            exitEventSource.setEventHandler { [weak self] in
                self?.recordExit()
            }
            exitEventSource.setRegistrationHandler { [weak self] in
                self?.recordWatching()
            }
            state.withLock { state in
                state.armingContinuation = armingContinuation
                state.exitEventSource = exitEventSource
            }
            exitEventSource.activate()
        }
    }

    // True if the process exits within `duration` (or already has).
    func waitForExit(within duration: Duration) async -> Bool {
        await withCheckedContinuation { exitWaitContinuation in
            let exitWaitNumber: Int? = state.withLock { state in
                guard !state.hasExited else { return nil }
                state.exitWaitNumber += 1
                state.exitWaitContinuation = exitWaitContinuation
                return state.exitWaitNumber
            }
            guard let exitWaitNumber else {
                exitWaitContinuation.resume(returning: true)
                return
            }
            Self.watchQueue.asyncAfter(deadline: .now() + Self.dispatchTimeInterval(duration)) { [weak self] in
                self?.endExitWait(numbered: exitWaitNumber)
            }
        }
    }

    // Cancels the kernel watch. A process source is only released once cancelled.
    func stopWatching() {
        let exitEventSource = state.withLock { state in
            defer { state.exitEventSource = nil }
            return state.exitEventSource
        }
        exitEventSource?.cancel()
    }

    private func recordWatching() {
        let armingContinuation = state.withLock { state in
            defer { state.armingContinuation = nil }
            return state.armingContinuation
        }
        armingContinuation?.resume()
    }

    private func recordExit() {
        let (armingContinuation, exitWaitContinuation) = state.withLock { state in
            state.hasExited = true
            defer {
                state.armingContinuation = nil
                state.exitWaitContinuation = nil
            }
            return (state.armingContinuation, state.exitWaitContinuation)
        }
        armingContinuation?.resume()
        exitWaitContinuation?.resume(returning: true)
        stopWatching()
    }

    private func endExitWait(numbered exitWaitNumber: Int) {
        let exitWaitContinuation = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard state.exitWaitNumber == exitWaitNumber else { return nil }
            defer { state.exitWaitContinuation = nil }
            return state.exitWaitContinuation
        }
        exitWaitContinuation?.resume(returning: false)
    }

    private static func dispatchTimeInterval(_ duration: Duration) -> DispatchTimeInterval {
        let (seconds, attoseconds) = duration.components
        let attosecondsPerNanosecond: Int64 = 1_000_000_000
        let nanosecondsPerSecond: Int64 = 1_000_000_000
        return .nanoseconds(Int(seconds * nanosecondsPerSecond + attoseconds / attosecondsPerNanosecond))
    }
}

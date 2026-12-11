import Darwin
import Dispatch
import Foundation
import os

// How a child process ended, decoded from the raw `waitpid` status.
public enum ChildProcessExitStatus: Sendable, Equatable, CustomStringConvertible {
    case exited(exitCode: Int32)
    case killedBySignal(signalNumber: Int32)

    // Decodes a `waitpid` status word. Swift can't call the C `WIFEXITED` family of
    // macros, so this spells out the same bit layout: the low 7 bits hold the signal
    // number (0 for a normal exit) and bits 8-15 hold the exit code.
    init(waitStatus: Int32) {
        let terminatingSignalNumber = waitStatus & 0x7f
        if terminatingSignalNumber == 0 {
            self = .exited(exitCode: (waitStatus >> 8) & 0xff)
        } else {
            self = .killedBySignal(signalNumber: terminatingSignalNumber)
        }
    }

    public var description: String {
        switch self {
        case .exited(let exitCode):
            return "exited with code \(exitCode)"
        case .killedBySignal(let signalNumber):
            return "killed by signal \(signalNumber)"
        }
    }
}

enum ChildProcessSpawnError: Error, Sendable, Equatable, CustomStringConvertible {
    case pipeCreationFailed(errorNumber: Int32)
    case spawnFailed(executablePath: String, errorNumber: Int32)

    var description: String {
        switch self {
        case .pipeCreationFailed(let errorNumber):
            return "Couldn't create a pipe: \(String(cString: strerror(errorNumber)))"
        case .spawnFailed(let executablePath, let errorNumber):
            return "Couldn't launch \(executablePath): \(String(cString: strerror(errorNumber)))"
        }
    }
}

// A descriptor of the parent's that the child gets as `childFileDescriptor` (beyond the
// three standard ones, which `POSIX_SPAWN_CLOEXEC_DEFAULT` would otherwise be all it gets).
struct ChildInheritedFileDescriptor: Sendable, Equatable {
    let parentFileDescriptor: Int32
    let childFileDescriptor: Int32
}

// What happens to the rest of the child's process group when the child exits.
enum ChildProcessGroupEnding: Sendable, Equatable {
    // Nothing: the group's other members are left alone.
    case leaveOtherMembers
    // Before the child is reaped, any other process still in its group gets SIGTERM, then
    // SIGKILL after `gracePeriod` if one is left. While the child is an unreaped zombie its
    // pid, and so its group id, can't be reused, so the signal reaches only that group.
    case endOtherMembersBeforeReaping(gracePeriod: Duration)
}

// Where the child's standard input comes from.
enum ChildStandardInputSource: Sendable {
    // A pipe the parent writes to. Closing it is how agent CLIs are told to exit.
    case pipeFromParent
    // `/dev/null`, so an interactive login shell can never block waiting for input.
    case nullDevice
}

// A child started with `posix_spawn` in its own process group.
//
// Every child we start gets a new process group so that `signalProcessGroup` reaches
// anything the child started too (login-shell rc files often spawn helpers). Foundation's
// `Process` can't create a process group, which is why this wraps `posix_spawn` directly.
//
// The child is reaped exactly once, through a kqueue-backed dispatch source, and signals
// are only sent while it is known to be unreaped, so a recycled pid is never signalled.
final class SpawnedChildProcess: Sendable {
    let processIdentifier: pid_t
    // Write end of the child's stdin, or nil when stdin is `/dev/null`.
    let standardInputWriter: FileHandle?
    let standardOutputReader: FileHandle
    let standardErrorReader: FileHandle

    private struct ReapState {
        var exitStatus: ChildProcessExitStatus?
        // Set once the exit has been seen and the group is being ended, so the exit event
        // and the registration check can't both start it.
        var isEndingProcessGroup = false
        var exitStatusWaiters: [CheckedContinuation<ChildProcessExitStatus, Never>] = []
        var exitEventSource: (any DispatchSourceProcess)?
    }

    private let reapState = OSAllocatedUnfairLock(initialState: ReapState())
    private let processGroupEnding: ChildProcessGroupEnding

    // One serial queue for every child's exit source; the handlers only reap (waiting
    // out the brief gap after an exit event) and resume continuations, so they never
    // contend meaningfully.
    private static let exitMonitoringQueue = DispatchQueue(label: "com.openclicky.core.child-exit-monitoring")

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "SpawnedChildProcess")

    private init(
        processIdentifier: pid_t,
        standardInputWriter: FileHandle?,
        standardOutputReader: FileHandle,
        standardErrorReader: FileHandle,
        processGroupEnding: ChildProcessGroupEnding
    ) {
        self.processIdentifier = processIdentifier
        self.processGroupEnding = processGroupEnding
        self.standardInputWriter = standardInputWriter
        self.standardOutputReader = standardOutputReader
        self.standardErrorReader = standardErrorReader
    }

    static func spawn(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectoryURL: URL?,
        standardInputSource: ChildStandardInputSource,
        inheritedFileDescriptors: [ChildInheritedFileDescriptor] = [],
        processGroupEnding: ChildProcessGroupEnding = .leaveOtherMembers
    ) throws -> SpawnedChildProcess {
        let standardOutputPipe = try makePipe()
        let standardErrorPipe = try makePipe()
        let standardInputPipe: (readEnd: Int32, writeEnd: Int32)?
        switch standardInputSource {
        case .pipeFromParent:
            standardInputPipe = try makePipe()
        case .nullDevice:
            standardInputPipe = nil
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        if let standardInputPipe {
            posix_spawn_file_actions_adddup2(&fileActions, standardInputPipe.readEnd, STDIN_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&fileActions, standardOutputPipe.writeEnd, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, standardErrorPipe.writeEnd, STDERR_FILENO)
        // `dup2` in the file actions also clears close-on-exec on the child's copy, so the
        // descriptor survives CLOEXEC_DEFAULT below.
        for inheritedFileDescriptor in inheritedFileDescriptors {
            posix_spawn_file_actions_adddup2(&fileActions, inheritedFileDescriptor.parentFileDescriptor, inheritedFileDescriptor.childFileDescriptor)
        }
        if let workingDirectoryURL {
            posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectoryURL.path)
        }

        var spawnAttributes: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttributes)
        defer { posix_spawnattr_destroy(&spawnAttributes) }

        // CLOEXEC_DEFAULT: the child inherits only the descriptors set up above.
        // SETSIGDEF + SETSIGMASK: undo our `SIGPIPE` ignore (and any other inherited
        // disposition or mask) so the child starts with default signal handling.
        // SETPGROUP with group 0: the child leads a new process group.
        let spawnFlags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP
        posix_spawnattr_setflags(&spawnAttributes, Int16(spawnFlags))
        posix_spawnattr_setpgroup(&spawnAttributes, 0)
        var everySignal = sigset_t()
        sigfillset(&everySignal)
        posix_spawnattr_setsigdefault(&spawnAttributes, &everySignal)
        var emptySignalMask = sigset_t()
        sigemptyset(&emptySignalMask)
        posix_spawnattr_setsigmask(&spawnAttributes, &emptySignalMask)

        let argumentVector = [executableURL.path] + arguments
        let environmentVector = environment.map { "\($0.key)=\($0.value)" }

        var processIdentifier: pid_t = 0
        let spawnResult = withNullTerminatedCStringArray(argumentVector) { argumentPointers in
            withNullTerminatedCStringArray(environmentVector) { environmentPointers in
                posix_spawn(&processIdentifier, executableURL.path, &fileActions, &spawnAttributes, argumentPointers, environmentPointers)
            }
        }

        // The child holds its own copies now; the parent keeps only its ends.
        close(standardOutputPipe.writeEnd)
        close(standardErrorPipe.writeEnd)
        if let standardInputPipe {
            close(standardInputPipe.readEnd)
        }

        guard spawnResult == 0 else {
            close(standardOutputPipe.readEnd)
            close(standardErrorPipe.readEnd)
            if let standardInputPipe {
                close(standardInputPipe.writeEnd)
            }
            throw ChildProcessSpawnError.spawnFailed(executablePath: executableURL.path, errorNumber: spawnResult)
        }

        let spawnedChildProcess = SpawnedChildProcess(
            processIdentifier: processIdentifier,
            standardInputWriter: standardInputPipe.map { FileHandle(fileDescriptor: $0.writeEnd, closeOnDealloc: true) },
            standardOutputReader: FileHandle(fileDescriptor: standardOutputPipe.readEnd, closeOnDealloc: true),
            standardErrorReader: FileHandle(fileDescriptor: standardErrorPipe.readEnd, closeOnDealloc: true),
            processGroupEnding: processGroupEnding
        )
        spawnedChildProcess.startMonitoringForExit()
        return spawnedChildProcess
    }

    // Suspends until the child has exited and been reaped. Any number of callers may wait.
    func waitForExit() async -> ChildProcessExitStatus {
        await withCheckedContinuation { continuation in
            let alreadyKnownExitStatus = reapState.withLock { state -> ChildProcessExitStatus? in
                if let exitStatus = state.exitStatus {
                    return exitStatus
                }
                state.exitStatusWaiters.append(continuation)
                return nil
            }
            if let alreadyKnownExitStatus {
                continuation.resume(returning: alreadyKnownExitStatus)
            }
        }
    }

    var hasExited: Bool {
        reapState.withLock { $0.exitStatus != nil }
    }

    // Sends `signalNumber` to the child's whole process group, unless the child has
    // already been reaped (its pid, and so its group id, could then belong to someone else).
    func signalProcessGroup(_ signalNumber: Int32) {
        reapState.withLock { state in
            guard state.exitStatus == nil else { return }
            // The child is its group's leader, so the group id equals its pid.
            kill(-processIdentifier, signalNumber)
        }
    }

    // Sends `signalNumber` to the process group of every live descendant of the child
    // that is in a group of its own: a command an agent starts in a new group (Codex
    // does, FINDINGS §37) is out of reach of `signalProcessGroup`. Call it before the
    // child itself is signalled: once the child has exited its descendants belong to
    // launchd and can't be found from it. Only a group led by a descendant is signalled
    // (its id is the pid of a process the walk visited): a sandboxed command can join any
    // group in OpenClicky's session with `setpgid` (FINDINGS §42), such as the chat's
    // app-server's or another job's, and must not get OpenClicky to signal it. Never
    // signals the child's group, OpenClicky's own group, or a group id of 1 or less. The
    // tree is read once, so a process started after the walk isn't reached.
    func signalDescendantProcessGroups(_ signalNumber: Int32) {
        reapState.withLock { state in
            guard state.exitStatus == nil else { return }
            let ownProcessGroupID = getpgrp()
            var descendantProcessGroupIDs = Set<pid_t>()
            var processIdentifiersToVisit = [processIdentifier]
            var visitedProcessIdentifiers = Set<pid_t>()
            while let parentProcessIdentifier = processIdentifiersToVisit.popLast() {
                guard visitedProcessIdentifiers.insert(parentProcessIdentifier).inserted else { continue }
                for childProcessIdentifier in Self.listedProcessIdentifiers(type: PROC_PPID_ONLY, typeInformation: parentProcessIdentifier) {
                    guard let childIdentity = SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: childProcessIdentifier) else { continue }
                    processIdentifiersToVisit.append(childProcessIdentifier)
                    let childProcessGroupID = childIdentity.processGroupID
                    if childProcessGroupID > 1, childProcessGroupID != processIdentifier, childProcessGroupID != ownProcessGroupID {
                        descendantProcessGroupIDs.insert(childProcessGroupID)
                    }
                }
            }
            for descendantProcessGroupID in descendantProcessGroupIDs where visitedProcessIdentifiers.contains(descendantProcessGroupID) {
                kill(-descendantProcessGroupID, signalNumber)
            }
        }
    }

    private func startMonitoringForExit() {
        let exitEventSource = DispatchSource.makeProcessSource(
            identifier: processIdentifier,
            eventMask: .exit,
            queue: Self.exitMonitoringQueue
        )
        exitEventSource.setEventHandler { [weak self] in
            self?.reapAfterExitEvent()
        }
        // A child that exits before the source is registered with the kernel never
        // delivers an exit event, so check once registration is complete.
        exitEventSource.setRegistrationHandler { [weak self] in
            self?.reapIfAlreadyExited()
        }
        reapState.withLock { $0.exitEventSource = exitEventSource }
        exitEventSource.activate()
    }

    // The kernel posts the exit event before it makes the child waitable, so a `WNOHANG`
    // reap straight after the event can find nothing (measured on macOS 27: up to 42 of
    // 4,000 exits with several processes spawning in parallel), and no second event
    // follows: the child stayed a zombie and every `waitForExit()` hung. Waiting with
    // `WNOWAIT` blocks this serial queue (never the cooperative pool) only for that gap,
    // since the child has already exited, and leaves the child unreaped, so the reap
    // itself still happens under the lock.
    private func reapAfterExitEvent() {
        // Already reaped by the registration check: the pid may belong to someone else now.
        guard !hasExited else { return }
        var exitInformation = siginfo_t()
        while waitid(P_PID, id_t(processIdentifier), &exitInformation, WEXITED | WNOWAIT) == -1 {
            let waitErrorNumber = errno
            guard waitErrorNumber == EINTR else {
                Self.logger.error("Waiting for child \(self.processIdentifier) after its exit event failed: \(String(cString: strerror(waitErrorNumber)), privacy: .public)")
                break
            }
        }
        endProcessGroupThenReap()
    }

    private func reapIfAlreadyExited() {
        var exitInformation = siginfo_t()
        // WNOWAIT: only looks, so the child stays unreaped (and its pid reserved) while its
        // group is ended. A child still running reports pid 0.
        guard waitid(P_PID, id_t(processIdentifier), &exitInformation, WEXITED | WNOHANG | WNOWAIT) == 0,
              exitInformation.si_pid == processIdentifier
        else { return }
        endProcessGroupThenReap()
    }

    // With `endOtherMembersBeforeReaping`, ends what the child left in its group (a CLI's
    // MCP server started through a wrapper outlives a normal exit, FINDINGS M2 §21), then
    // reaps. Only called once the child has exited and before it is reaped.
    private func endProcessGroupThenReap() {
        guard case .endOtherMembersBeforeReaping(let gracePeriod) = processGroupEnding else {
            reapIfExited()
            return
        }
        let isFirstToEndGroup = reapState.withLock { state -> Bool in
            guard state.exitStatus == nil, !state.isEndingProcessGroup else { return false }
            state.isEndingProcessGroup = true
            return true
        }
        guard isFirstToEndGroup else { return }
        let remainingMembers = otherLiveProcessGroupMembers()
        guard !remainingMembers.isEmpty else {
            reapIfExited()
            return
        }
        Self.logger.notice("Child \(self.processIdentifier) exited leaving processes in its group; ending them")
        kill(-processIdentifier, SIGTERM)
        // Waits for the members' own exits (kqueue, through dispatch process sources), so
        // a group that obeys SIGTERM is reaped as soon as it has gone, and only one that
        // outlives the grace period waits it out before SIGKILL.
        let groupEnding = ProcessGroupEndingRound()
        Self.exitMonitoringQueue.asyncAfter(deadline: .now() + Self.dispatchInterval(of: gracePeriod)) { [self] in
            guard groupEnding.finish() else { return }
            if !otherLiveProcessGroupMembers().isEmpty {
                Self.logger.error("Processes in child \(self.processIdentifier)'s group outlived SIGTERM; killing them")
                kill(-processIdentifier, SIGKILL)
            }
            reapIfExited()
        }
        Self.exitMonitoringQueue.async { [self] in
            watchUntilGroupHasGone(remainingMembers, in: groupEnding)
        }
    }

    // One group ending, touched only on `exitMonitoringQueue`: the exit watches still
    // armed, and whether the ending has finished (every member gone, or the grace
    // period over), so only the first of the two reaps.
    private final class ProcessGroupEndingRound: @unchecked Sendable {
        private var isFinished = false
        var exitWatches: [DispatchSourceProcess] = []

        // True for the one caller that finishes the ending.
        func finish() -> Bool {
            guard !isFinished else { return false }
            isFinished = true
            exitWatches.forEach { $0.cancel() }
            exitWatches = []
            return true
        }

        var hasFinished: Bool { isFinished }
    }

    // Arms an exit watch on each member; when the last has fired, looks again (a member
    // may have started another before it went) and finishes once nobody is left.
    private func watchUntilGroupHasGone(_ members: [pid_t], in groupEnding: ProcessGroupEndingRound) {
        guard !groupEnding.hasFinished else { return }
        var unexitedMemberCount = members.count
        let memberExited = { [self] in
            unexitedMemberCount -= 1
            guard unexitedMemberCount == 0, !groupEnding.hasFinished else { return }
            let remainingMembers = otherLiveProcessGroupMembers()
            if remainingMembers.isEmpty {
                if groupEnding.finish() {
                    reapIfExited()
                }
            } else {
                watchUntilGroupHasGone(remainingMembers, in: groupEnding)
            }
        }
        for member in members {
            let exitWatch = DispatchSource.makeProcessSource(identifier: member, eventMask: .exit, queue: Self.exitMonitoringQueue)
            var hasReportedExit = false
            let reportExitOnce = {
                guard !hasReportedExit else { return }
                hasReportedExit = true
                exitWatch.cancel()
                memberExited()
            }
            exitWatch.setEventHandler(handler: reportExitOnce)
            // A member that went before the watch was armed never fires it.
            exitWatch.setRegistrationHandler {
                if SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: member) == nil {
                    reportExitOnce()
                }
            }
            groupEnding.exitWatches.append(exitWatch)
            exitWatch.resume()
        }
    }

    private static func dispatchInterval(of duration: Duration) -> DispatchTimeInterval {
        let durationComponents = duration.components
        return .nanoseconds(Int(durationComponents.seconds * 1_000_000_000 + durationComponents.attoseconds / 1_000_000_000))
    }

    // The processes other than the (zombie) child still in its group, zombies left out.
    private func otherLiveProcessGroupMembers() -> [pid_t] {
        Self.listedProcessIdentifiers(type: PROC_PGRP_ONLY, typeInformation: processIdentifier).filter { memberProcessIdentifier in
            memberProcessIdentifier != processIdentifier
                && SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: memberProcessIdentifier) != nil
        }
    }

    // The processes `proc_listpids` lists for `type` (`PROC_PGRP_ONLY`: a group's members;
    // `PROC_PPID_ONLY`: a parent's children), zombies included.
    private static func listedProcessIdentifiers(type: Int32, typeInformation: pid_t) -> [pid_t] {
        let listedByteCount = proc_listpids(UInt32(type), UInt32(typeInformation), nil, 0)
        guard listedByteCount > 0 else { return [] }
        // Room for a few processes joining between the two calls.
        let roomForLateJoiners = 16
        var listedProcessIdentifiers = [pid_t](repeating: 0, count: Int(listedByteCount) / MemoryLayout<pid_t>.stride + roomForLateJoiners)
        let filledByteCount = listedProcessIdentifiers.withUnsafeMutableBytes { buffer in
            proc_listpids(UInt32(type), UInt32(typeInformation), buffer.baseAddress, Int32(buffer.count))
        }
        guard filledByteCount > 0 else { return [] }
        return listedProcessIdentifiers.prefix(Int(filledByteCount) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
    }

    private func reapIfExited() {
        let waitersToResume = reapState.withLock { state -> (ChildProcessExitStatus, [CheckedContinuation<ChildProcessExitStatus, Never>])? in
            guard state.exitStatus == nil else { return nil }
            var rawWaitStatus: Int32 = 0
            // Reaping happens under the same lock `signalProcessGroup` takes, so a
            // signal can never race with the pid being released for reuse.
            let reapedProcessIdentifier = waitpid(processIdentifier, &rawWaitStatus, WNOHANG)
            guard reapedProcessIdentifier == processIdentifier else { return nil }
            let exitStatus = ChildProcessExitStatus(waitStatus: rawWaitStatus)
            state.exitStatus = exitStatus
            state.exitEventSource?.cancel()
            state.exitEventSource = nil
            let waiters = state.exitStatusWaiters
            state.exitStatusWaiters = []
            return (exitStatus, waiters)
        }
        guard let (exitStatus, waiters) = waitersToResume else { return }
        for waiter in waiters {
            waiter.resume(returning: exitStatus)
        }
    }

    private static func makePipe() throws -> (readEnd: Int32, writeEnd: Int32) {
        var pipeDescriptors: [Int32] = [0, 0]
        guard pipe(&pipeDescriptors) == 0 else {
            throw ChildProcessSpawnError.pipeCreationFailed(errorNumber: errno)
        }
        // Close-on-exec on the parent's copies keeps them from leaking into children
        // that other code in the app spawns concurrently. `dup2` in the file actions
        // clears the flag on the child's own copies.
        for pipeDescriptor in pipeDescriptors where fcntl(pipeDescriptor, F_SETFD, FD_CLOEXEC) == -1 {
            let fcntlErrorNumber = errno
            close(pipeDescriptors[0])
            close(pipeDescriptors[1])
            throw ChildProcessSpawnError.pipeCreationFailed(errorNumber: fcntlErrorNumber)
        }
        return (readEnd: pipeDescriptors[0], writeEnd: pipeDescriptors[1])
    }
}

// Builds the NULL-terminated `char *[]` that `posix_spawn` expects, valid only inside `body`.
private func withNullTerminatedCStringArray<Result>(
    _ strings: [String],
    _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> Result
) -> Result {
    var cStringPointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    cStringPointers.append(nil)
    defer {
        for cStringPointer in cStringPointers {
            free(cStringPointer)
        }
    }
    return cStringPointers.withUnsafeBufferPointer { bufferPointer in
        body(bufferPointer.baseAddress!)
    }
}

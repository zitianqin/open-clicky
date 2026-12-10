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
        var exitStatusWaiters: [CheckedContinuation<ChildProcessExitStatus, Never>] = []
        var exitEventSource: (any DispatchSourceProcess)?
    }

    private let reapState = OSAllocatedUnfairLock(initialState: ReapState())

    // One serial queue for every child's exit source; the handlers only reap (waiting
    // out the brief gap after an exit event) and resume continuations, so they never
    // contend meaningfully.
    private static let exitMonitoringQueue = DispatchQueue(label: "com.openclicky.core.child-exit-monitoring")

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "SpawnedChildProcess")

    private init(
        processIdentifier: pid_t,
        standardInputWriter: FileHandle?,
        standardOutputReader: FileHandle,
        standardErrorReader: FileHandle
    ) {
        self.processIdentifier = processIdentifier
        self.standardInputWriter = standardInputWriter
        self.standardOutputReader = standardOutputReader
        self.standardErrorReader = standardErrorReader
    }

    static func spawn(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectoryURL: URL?,
        standardInputSource: ChildStandardInputSource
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
        if let workingDirectoryURL {
            posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectoryURL.path)
        }

        var spawnAttributes: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttributes)
        defer { posix_spawnattr_destroy(&spawnAttributes) }

        // CLOEXEC_DEFAULT: the child inherits only the three descriptors set up above.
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
            standardErrorReader: FileHandle(fileDescriptor: standardErrorPipe.readEnd, closeOnDealloc: true)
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
            self?.reapIfExited()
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
        reapIfExited()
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

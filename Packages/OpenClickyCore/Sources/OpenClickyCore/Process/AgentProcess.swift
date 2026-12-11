import Darwin
import Dispatch
import Foundation
import os

// What an agent CLI child process reports, in order. `exited` is always the last event
// and only arrives after every stdout line has been delivered and stderr has been read
// to its end, so a final `result` line can never be overtaken by the exit, and the
// report holds everything the child wrote to stderr.
enum AgentProcessEvent: Sendable, Equatable {
    case standardOutputLine(String)
    case exited(AgentProcessExitReport)
}

// Why an agent process stopped, with the end of its stderr for diagnosis.
public struct AgentProcessExitReport: Sendable, Equatable, CustomStringConvertible {
    let generation: Int
    let exitStatus: ChildProcessExitStatus
    let recentStandardError: String

    public var description: String {
        let trimmedStandardError = recentStandardError.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedStandardError.isEmpty {
            return "Agent process \(exitStatus)"
        }
        return "Agent process \(exitStatus): \(trimmedStandardError)"
    }
}

enum AgentProcessWriteError: Error, Sendable, Equatable {
    case standardInputAlreadyClosed
}

// A long-running agent CLI (`claude -p --input-format stream-json …`, later
// `codex app-server`) that we talk to with newline-delimited JSON over stdio.
//
// Each process carries the `generation` number its owner gave it. Owners bump their
// generation whenever they replace a process, and drop events tagged with an older
// one, so a dying process can never complete work that belongs to its successor.
//
// How children are kept from outliving the app: both agent CLIs exit when their stdin
// reaches end-of-file (measured for Claude Code 2.1.340: about 0.5s when idle; mid-turn
// it finishes the turn first, so owners interrupt before closing). If the app crashes,
// the kernel closes our end of the pipe, which has the same effect. `shutDown()`
// additionally escalates to SIGTERM and then SIGKILL on the process group if the
// child ignores end-of-file.
final class AgentProcess: Sendable {
    // How long a child gets to exit after stdin closes (and again after SIGTERM) before
    // the next, harsher step. Measured idle exit is about 0.5s; a turn that is still
    // winding down after an interrupt can take a little longer.
    static let gracefulExitPeriod: Duration = .seconds(3)

    // How much of the child's most recent stderr is kept for error reports. Enough for
    // a stack trace or a few lines of CLI diagnostics without growing without bound.
    static let standardErrorRetentionByteCount = 8 * 1024

    let generation: Int
    let events: AsyncStream<AgentProcessEvent>

    private let spawnedChildProcess: SpawnedChildProcess
    private let endsDescendantProcessGroupsWhenSignalled: Bool
    private let standardErrorRingBuffer: StandardErrorRingBuffer
    // Writes and the final close are serialised here: a line is never interleaved with
    // another, and `FileHandle.write(contentsOf:)` may block while the pipe is full,
    // which must not happen on the main actor or the cooperative thread pool.
    private let standardInputQueue: DispatchQueue
    private let isStandardInputClosed = OSAllocatedUnfairLock(initialState: false)

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "AgentProcess")

    var processIdentifier: pid_t {
        spawnedChildProcess.processIdentifier
    }

    var recentStandardError: String {
        standardErrorRingBuffer.contents
    }

    private init(generation: Int, spawnedChildProcess: SpawnedChildProcess, endsDescendantProcessGroupsWhenSignalled: Bool) {
        self.generation = generation
        self.spawnedChildProcess = spawnedChildProcess
        self.endsDescendantProcessGroupsWhenSignalled = endsDescendantProcessGroupsWhenSignalled
        self.standardErrorRingBuffer = StandardErrorRingBuffer(capacityInBytes: Self.standardErrorRetentionByteCount)
        self.standardInputQueue = DispatchQueue(label: "com.openclicky.core.agent-process-stdin.\(generation)")

        let (events, eventsContinuation) = AsyncStream.makeStream(of: AgentProcessEvent.self)
        self.events = events

        let standardErrorDraining = Self.startDrainingStandardError(
            from: spawnedChildProcess.standardErrorReader,
            into: standardErrorRingBuffer
        )
        Self.startDeliveringEvents(
            generation: generation,
            spawnedChildProcess: spawnedChildProcess,
            standardErrorRingBuffer: standardErrorRingBuffer,
            standardErrorDraining: standardErrorDraining,
            eventsContinuation: eventsContinuation
        )
    }

    // Data the child reads once from an extra descriptor, `childFileDescriptor`, which is
    // one end of a Unix socket pair: the CLI opens `/dev/fd/N` read-write, which a pipe
    // refuses with EACCES while a socket works (FINDINGS M2 §14). The parent writes the data
    // after the spawn, on a background queue (it may be more than the socket buffer holds
    // until the child reads), then shuts its side down so the child reads to end-of-file.
    struct ExtraInput: Sendable {
        let childFileDescriptor: Int32
        let contents: Data
    }

    enum ExtraInputError: Error, Sendable, Equatable, CustomStringConvertible {
        case socketPairCreationFailed(errorNumber: Int32)

        var description: String {
            switch self {
            case .socketPairCreationFailed(let errorNumber):
                return "Couldn't create a socket pair: \(String(cString: strerror(errorNumber)))"
            }
        }
    }

    // Starts the child. `events` must be consumed by exactly one reader.
    // `endsProcessGroupOnExit`: whatever the child leaves in its process group is ended
    // before it is reaped (`ChildProcessGroupEnding`), with `gracefulExitPeriod` between
    // SIGTERM and SIGKILL.
    // `endsDescendantProcessGroupsWhenSignalled`: before the child is signalled
    // (`terminate()`, `shutDown()`'s escalation), every process group its descendants
    // started is killed (`SpawnedChildProcess.signalDescendantProcessGroups`), for a CLI
    // that runs commands in groups of their own.
    static func launch(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectoryURL: URL,
        generation: Int,
        extraInput: ExtraInput? = nil,
        endsProcessGroupOnExit: Bool = false,
        endsDescendantProcessGroupsWhenSignalled: Bool = false
    ) throws -> AgentProcess {
        _ = ignoreBrokenPipeSignals
        let extraInputSockets = try extraInput.map { _ in try makeSocketPair() }
        // The parent's end is written below; the child's end is the child's alone once
        // spawned, so the parent's copy of it is closed whatever happens.
        defer {
            if let extraInputSockets {
                close(extraInputSockets.childEnd)
            }
        }
        var inheritedFileDescriptors: [ChildInheritedFileDescriptor] = []
        if let extraInput, let extraInputSockets {
            inheritedFileDescriptors.append(ChildInheritedFileDescriptor(parentFileDescriptor: extraInputSockets.childEnd, childFileDescriptor: extraInput.childFileDescriptor))
        }
        let spawnedChildProcess: SpawnedChildProcess
        do {
            spawnedChildProcess = try SpawnedChildProcess.spawn(
                executableURL: executableURL,
                arguments: arguments,
                environment: environment,
                workingDirectoryURL: workingDirectoryURL,
                standardInputSource: .pipeFromParent,
                inheritedFileDescriptors: inheritedFileDescriptors,
                processGroupEnding: endsProcessGroupOnExit ? .endOtherMembersBeforeReaping(gracePeriod: gracefulExitPeriod) : .leaveOtherMembers
            )
        } catch {
            if let extraInputSockets {
                close(extraInputSockets.parentEnd)
            }
            throw error
        }
        if let extraInput, let extraInputSockets {
            writeExtraInput(extraInput.contents, to: extraInputSockets.parentEnd)
        }
        return AgentProcess(generation: generation, spawnedChildProcess: spawnedChildProcess, endsDescendantProcessGroupsWhenSignalled: endsDescendantProcessGroupsWhenSignalled)
    }

    static let extraInputWritingQueueLabel = "com.openclicky.core.agent-process-extra-input"

    // Writes everything, then shuts the write side down and closes the parent's end. A
    // child that exits first makes the write fail (EPIPE: SIGPIPE is ignored and the socket
    // set not to raise it); that is logged, and the child's own exit reports the rest.
    // The write blocks until the child reads, so each gets a queue of its own: a child slow
    // to read its input never holds up another's.
    private static func writeExtraInput(_ contents: Data, to parentEnd: Int32) {
        DispatchQueue(label: extraInputWritingQueueLabel).async {
            defer { close(parentEnd) }
            if let writeErrorNumber = FileDescriptorWriting.writeFully(contents, to: parentEnd) {
                logger.error("Writing the agent's extra input failed: \(String(cString: strerror(writeErrorNumber)), privacy: .public)")
                return
            }
            if shutdown(parentEnd, SHUT_WR) != 0 {
                logger.error("Ending the agent's extra input failed: \(String(cString: strerror(errno)), privacy: .public)")
            }
        }
    }

    // Both ends close-on-exec (`dup2` clears it on the child's copy), so neither leaks into
    // another child spawned meanwhile; the parent's end never raises SIGPIPE.
    private static func makeSocketPair() throws(ExtraInputError) -> (parentEnd: Int32, childEnd: Int32) {
        var socketDescriptors: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &socketDescriptors) == 0 else {
            throw .socketPairCreationFailed(errorNumber: errno)
        }
        var noSignalOnBrokenPipe: Int32 = 1
        let didSetEveryOption = socketDescriptors.allSatisfy { fcntl($0, F_SETFD, FD_CLOEXEC) == 0 }
            && setsockopt(socketDescriptors[0], SOL_SOCKET, SO_NOSIGPIPE, &noSignalOnBrokenPipe, socklen_t(MemoryLayout<Int32>.size)) == 0
        guard didSetEveryOption else {
            let optionErrorNumber = errno
            close(socketDescriptors[0])
            close(socketDescriptors[1])
            throw .socketPairCreationFailed(errorNumber: optionErrorNumber)
        }
        return (parentEnd: socketDescriptors[0], childEnd: socketDescriptors[1])
    }

    // Writing to a pipe whose reader has exited raises SIGPIPE, whose default action
    // terminates the whole app. Ignoring it turns that into an EPIPE error from the
    // write, which fails the turn instead. The setting is process-wide and idempotent;
    // children get default signal handling back at spawn.
    private static let ignoreBrokenPipeSignals: Void = {
        signal(SIGPIPE, SIG_IGN)
    }()

    // Queues `line` plus a newline for stdin. Lines are written in the order this is
    // called, on a background queue. `onWriteFailure` runs (on that queue) if the write
    // fails, which in practice means the child has exited.
    func enqueueLineWrite(_ line: String, onWriteFailure: @escaping @Sendable (any Error) -> Void) {
        let lineData = Data((line + "\n").utf8)
        standardInputQueue.async { [spawnedChildProcess, isStandardInputClosed] in
            guard let standardInputWriter = spawnedChildProcess.standardInputWriter,
                  !isStandardInputClosed.withLock({ $0 })
            else {
                onWriteFailure(AgentProcessWriteError.standardInputAlreadyClosed)
                return
            }
            do {
                try standardInputWriter.write(contentsOf: lineData)
            } catch {
                onWriteFailure(error)
            }
        }
    }

    // Closes stdin after any writes already queued. Agent CLIs exit on end-of-file.
    func closeStandardInput() {
        standardInputQueue.async { [spawnedChildProcess, isStandardInputClosed] in
            let wasAlreadyClosed = isStandardInputClosed.withLock { isClosed in
                defer { isClosed = true }
                return isClosed
            }
            guard !wasAlreadyClosed, let standardInputWriter = spawnedChildProcess.standardInputWriter else { return }
            do {
                try standardInputWriter.close()
            } catch {
                Self.logger.error("Closing agent stdin failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // Asks the child to exit by closing stdin, then escalates to SIGTERM and SIGKILL on
    // its process group if it is still running after each `gracefulExitPeriod`.
    // Returns immediately; await `waitForExit()` to know when it is gone.
    func shutDown() {
        closeStandardInput()
        Task.detached { [spawnedChildProcess, endsDescendantProcessGroupsWhenSignalled] in
            for escalationSignal in [SIGTERM, SIGKILL] {
                do {
                    try await Task.sleep(for: Self.gracefulExitPeriod)
                } catch {
                    // Nothing cancels this task; if something ever does, escalate now
                    // rather than leave a child behind.
                }
                guard !spawnedChildProcess.hasExited else { return }
                if endsDescendantProcessGroupsWhenSignalled {
                    spawnedChildProcess.signalDescendantProcessGroups(SIGKILL)
                }
                spawnedChildProcess.signalProcessGroup(escalationSignal)
            }
        }
    }

    // Sends SIGINT to the child's process group. For `claude -p` this ends the running
    // turn (it still emits that turn's `result`) and then the process exits (measured
    // on 2.1.340, see claude-sigint-mid-stream.transcript).
    func sendInterruptSignal() {
        spawnedChildProcess.signalProcessGroup(SIGINT)
    }

    // Stops the child immediately (SIGTERM to its process group, after SIGKILL to its
    // descendants' groups when asked at launch), for when there is no time to wait for a
    // graceful exit. Descendants get SIGKILL because nothing follows up on them: once the
    // child has gone they can no longer be found.
    func terminate() {
        if endsDescendantProcessGroupsWhenSignalled {
            spawnedChildProcess.signalDescendantProcessGroups(SIGKILL)
        }
        spawnedChildProcess.signalProcessGroup(SIGTERM)
    }

    func waitForExit() async -> ChildProcessExitStatus {
        await spawnedChildProcess.waitForExit()
    }

    // Returns the reading task, which ends once the child's stderr is closed: awaiting it
    // means every line the child wrote is in the ring buffer.
    private static func startDrainingStandardError(
        from standardErrorReader: FileHandle,
        into standardErrorRingBuffer: StandardErrorRingBuffer
    ) -> Task<Void, Never> {
        Task.detached {
            do {
                for try await standardErrorLine in NewlineDelimitedLines(chunks: PipeChunks.chunks(from: standardErrorReader)) {
                    standardErrorRingBuffer.append(standardErrorLine + "\n")
                }
            } catch {
                logger.error("Reading agent stderr failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func startDeliveringEvents(
        generation: Int,
        spawnedChildProcess: SpawnedChildProcess,
        standardErrorRingBuffer: StandardErrorRingBuffer,
        standardErrorDraining: Task<Void, Never>,
        eventsContinuation: AsyncStream<AgentProcessEvent>.Continuation
    ) {
        Task.detached {
            do {
                for try await standardOutputLine in NewlineDelimitedLines(chunks: PipeChunks.chunks(from: spawnedChildProcess.standardOutputReader)) {
                    eventsContinuation.yield(.standardOutputLine(standardOutputLine))
                }
            } catch {
                // The exit below still arrives once the child has exited, so the failure
                // is recorded alongside it rather than raised separately.
                standardErrorRingBuffer.append("OpenClicky couldn't read agent stdout: \(error.localizedDescription)\n")
            }
            let exitStatus = await spawnedChildProcess.waitForExit()
            // stderr is a separate pipe, read by its own task: without waiting for it, the
            // report could miss the child's last words (the reason it crashed).
            await standardErrorDraining.value
            eventsContinuation.yield(.exited(AgentProcessExitReport(
                generation: generation,
                exitStatus: exitStatus,
                recentStandardError: standardErrorRingBuffer.contents
            )))
            eventsContinuation.finish()
        }
    }
}

// Keeps only the most recent `capacityInBytes` of a child's stderr.
final class StandardErrorRingBuffer: Sendable {
    private let capacityInBytes: Int
    private let retainedBytes = OSAllocatedUnfairLock(initialState: [UInt8]())

    init(capacityInBytes: Int) {
        self.capacityInBytes = capacityInBytes
    }

    func append(_ text: String) {
        retainedBytes.withLock { retainedBytes in
            retainedBytes.append(contentsOf: Array(text.utf8))
            let overflowByteCount = retainedBytes.count - capacityInBytes
            if overflowByteCount > 0 {
                retainedBytes.removeFirst(overflowByteCount)
            }
        }
    }

    // Decoded leniently: trimming can cut a multi-byte character in half at the start.
    var contents: String {
        retainedBytes.withLock { String(decoding: $0, as: UTF8.self) }
    }
}

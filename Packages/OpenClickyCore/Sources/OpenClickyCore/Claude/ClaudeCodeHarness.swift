import Foundation
import os

// What the panel needs to show about the Claude Code harness.
public struct ClaudeCodeHarnessStatus: Sendable, Equatable {
    public let state: AgentHarnessState
    // The models the installed CLI offers, from its handshake. Empty until the first
    // launch completes; kept while a replacement process starts.
    public let availableModels: [ClaudeCodeModelOption]
}

// Talks to one long-running `claude -p` process over stream-json, so turns skip the
// CLI's start-up cost and the session remembers earlier turns.
//
// - Turns run one at a time (see `AgentTurnScheduler`); a newer turn replaces one that
//   is still waiting, and a cancelled turn is interrupted rather than killed.
// - The process is replaced only when it crashes, after `maximumTurnsPerSession`
//   turns (every screenshot stays in its context), or when the model changes. The new
//   session is told the recent conversation through its system prompt.
// - A turn that produces no output for `turnInactivityStallTimeout` is interrupted; if
//   the agent ignores the interrupt for `interruptGracePeriod`, its process is replaced.
//
// Handshake and interrupt. `control_request` (`initialize`, `interrupt`) is how the
// official SDKs drive the CLI, but it isn't publicly documented, so both are used only
// when the process proves it speaks it: a successful `initialize` answer. That answer
// also lists the models; without it `availableModels` stays empty and the CLI runs the
// configured model, or its own default when none is configured. An answer that arrives
// after `handshakeTimeout` is still used. The documented alternative, SIGINT, was
// measured on 2.1.340 (claude-sigint-mid-stream.transcript): it ends the turn with one `result`
// (`error_during_execution`) but then the whole process exits, losing the session. So
// SIGINT is only the fallback, followed by a fresh process. The `capabilities` in
// `system/init` can't make this choice because that event first arrives once a turn
// has already started.
public actor ClaudeCodeHarness {
    public struct Configuration: Sendable {
        public var executableURL: URL
        public var environment: [String: String]
        // An empty directory: the agent has no tools, but this keeps it from picking up
        // any project context from wherever the app happened to start.
        public var workingDirectoryURL: URL
        // A `value` from `ClaudeCodeModelOption`, passed to `--model`; nil passes no
        // `--model`, so the CLI uses its own default.
        public var modelValue: String?
        public var baseSystemPrompt: String

        public init(executableURL: URL, environment: [String: String], workingDirectoryURL: URL, modelValue: String?, baseSystemPrompt: String) {
            self.executableURL = executableURL
            self.environment = environment
            self.workingDirectoryURL = workingDirectoryURL
            self.modelValue = modelValue
            self.baseSystemPrompt = baseSystemPrompt
        }
    }

    // Every turn's screenshots stay in the session's context, so cost and latency grow
    // with each turn. Ten turns keeps a typical back-and-forth in one session while
    // bounding that growth.
    static let maximumTurnsPerSession = 10
    // How many recent exchanges a replacement session is told about.
    static let maximumRememberedExchanges = 10
    // Measured first-token latency is under 3s for a cold turn with a screenshot; 45s of
    // silence means the request is stuck, not slow.
    static let turnInactivityStallTimeout: Duration = .seconds(45)
    // Measured: an interrupt produces the turn's `result` within milliseconds. Five
    // seconds without one means the process isn't listening any more.
    static let interruptGracePeriod: Duration = .seconds(5)
    // Measured: the `initialize` answer arrives within about a second of spawning. A
    // CLI that hasn't answered by then doesn't support the handshake (older versions
    // ignore unknown input types), so the session starts without it.
    static let handshakeTimeout: Duration = .seconds(10)

    private enum ProcessPhase {
        case notRunning
        case launching
        case ready
        case failed(AgentHarnessFailure)
    }

    private struct WaitingTurn {
        let turnInput: AgentTurnInput
        let continuation: CheckedContinuation<String, any Error>
        let onTextDelta: @Sendable (String) -> Void
        var streamedText = ""
    }

    public nonisolated let statusUpdates: AsyncStream<ClaudeCodeHarnessStatus>
    private let statusContinuation: AsyncStream<ClaudeCodeHarnessStatus>.Continuation

    private var configuration: Configuration
    private var processPhase = ProcessPhase.notRunning
    private var currentProcess: AgentProcess?
    // Bumped for every process; events from older processes are ignored.
    private var currentGeneration = 0
    private var turnScheduler = AgentTurnScheduler()
    private var waitingTurns: [AgentTurnID: WaitingTurn] = [:]
    private var lastIssuedTurnSequenceNumber: UInt64 = 0
    private var turnsSentToCurrentProcess = 0
    // Set when the process should be replaced (model change) but a turn is running.
    private var isProcessReplacementRequested = false
    private var recentExchanges: [AgentConversationExchange] = []
    private var availableModels: [ClaudeCodeModelOption] = []
    private var lastAgentOutputInstant = ContinuousClock.now
    private var stallWatchdogTask: Task<Void, Never>?
    private var interruptGraceTask: Task<Void, Never>?
    private var handshakeTimeoutTask: Task<Void, Never>?
    // Whether the current process answered `initialize`, and so accepts `control_request`.
    private var doesCurrentProcessAcceptControlRequests = false
    // The id of the `initialize` request sent to the current process, until its answer
    // arrives. Kept past the handshake timeout: a slow answer still turns on control
    // requests and fills in the models, it just no longer gates the first turn.
    private var unansweredInitializeRequestID: String?
    private var isShutDown = false
    private var lastPublishedStatus: ClaudeCodeHarnessStatus?

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "ClaudeCodeHarness")

    // `statusUpdates` delivers the latest status to a single consumer.
    public init(configuration: Configuration) {
        self.configuration = configuration
        (statusUpdates, statusContinuation) = AsyncStream.makeStream(of: ClaudeCodeHarnessStatus.self, bufferingPolicy: .bufferingNewest(1))
        statusContinuation.yield(ClaudeCodeHarnessStatus(state: .idle, availableModels: []))
    }

    deinit {
        currentProcess?.shutDown()
        statusContinuation.finish()
    }

    // The pid of the running agent process, for tests that check it exits.
    var currentProcessIdentifier: pid_t? {
        currentProcess?.processIdentifier
    }

    // Starts the agent process ahead of the first turn so that turn doesn't wait for it.
    // Also retries after a failed launch.
    public func start() {
        guard !isShutDown else { return }
        switch processPhase {
        case .notRunning, .failed:
            launchNewProcess()
        case .launching, .ready:
            break
        }
        publishStatus()
    }

    // Sends one turn and returns the full answer, streaming text through `onTextDelta`
    // as it arrives. Throws `AgentTurnError`, or `CancellationError` if the calling
    // task is cancelled (the agent is then interrupted).
    public func respond(
        to turnInput: AgentTurnInput,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        guard !isShutDown else { throw AgentTurnError.harnessShutDown }
        start()
        if case .failed(let failure) = processPhase {
            throw AgentTurnError.harnessUnavailable(failure)
        }

        lastIssuedTurnSequenceNumber += 1
        let turnID = AgentTurnID(rawValue: lastIssuedTurnSequenceNumber)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waitingTurns[turnID] = WaitingTurn(turnInput: turnInput, continuation: continuation, onTextDelta: onTextDelta)
                // The cancellation handler may already have run before the turn was registered.
                if Task.isCancelled {
                    perform(turnScheduler.cancel(turnID))
                } else {
                    perform(turnScheduler.submit(turnID))
                }
                publishStatus()
            }
        } onCancel: {
            Task { await self.cancelTurn(turnID) }
        }
    }

    // Uses `modelValue` (nil: the CLI's default) from now on. The process is replaced
    // straight away when idle, or after the running turn otherwise; the conversation
    // carries over.
    public func changeModel(to modelValue: String?) {
        guard modelValue != configuration.modelValue else { return }
        configuration.modelValue = modelValue
        switch processPhase {
        case .notRunning, .failed:
            // The next launch picks the new model up.
            break
        case .launching:
            replaceProcess()
        case .ready:
            if turnScheduler.runningTurn == nil {
                replaceProcess()
            } else {
                isProcessReplacementRequested = true
            }
        }
        publishStatus()
    }

    // Fails every turn, interrupts the running one, and waits for the agent process to
    // exit. Closing stdin makes Claude Code exit, but only after finishing a running
    // turn, hence the interrupt first.
    public func shutDown() async {
        guard !isShutDown else { return }
        isShutDown = true
        stopAllTimers()
        let isTurnRunning = turnScheduler.runningTurn != nil
        perform(turnScheduler.failAllTurns(with: .harnessShutDown))
        processPhase = .notRunning
        let processToStop = currentProcess
        currentProcess = nil
        publishStatus()
        statusContinuation.finish()

        guard let processToStop else { return }
        if isTurnRunning {
            if doesCurrentProcessAcceptControlRequests {
                send(ClaudeStreamInputLine.controlRequest(requestID: "openclicky-shutdown-interrupt", subtype: .interrupt), to: processToStop)
            } else {
                processToStop.sendInterruptSignal()
            }
        }
        processToStop.shutDown()
        let exitStatus = await processToStop.waitForExit()
        Self.logger.info("Claude Code \(exitStatus.description, privacy: .public) after shutdown")
    }

    // MARK: - Process lifecycle

    private func launchNewProcess() {
        currentGeneration += 1
        let generation = currentGeneration
        turnsSentToCurrentProcess = 0
        isProcessReplacementRequested = false
        turnScheduler.suspendTurnStarts()

        let process: AgentProcess
        do {
            try FileManager.default.createDirectory(at: configuration.workingDirectoryURL, withIntermediateDirectories: true)
            process = try AgentProcess.launch(
                executableURL: configuration.executableURL,
                arguments: try commandLineArguments(),
                environment: configuration.environment,
                workingDirectoryURL: configuration.workingDirectoryURL,
                generation: generation
            )
        } catch {
            // The error names the executable's path, which contains the user's account
            // name, so it goes in the private detail.
            enterFailedState(AgentHarnessFailure(reason: .startupFailed, summary: "Couldn't start Claude Code", privateDetail: String(describing: error)))
            return
        }

        currentProcess = process
        doesCurrentProcessAcceptControlRequests = false
        let initializeRequestID = "openclicky-initialize-\(generation)"
        unansweredInitializeRequestID = initializeRequestID
        processPhase = .launching
        startHandshakeTimeout(generation: generation)
        Task { [weak self] in
            for await processEvent in process.events {
                await self?.handleProcessEvent(processEvent, generation: generation)
            }
        }
        // The handshake's answer both confirms the CLI is up and lists its models.
        send(ClaudeStreamInputLine.controlRequest(requestID: initializeRequestID, subtype: .initialize), to: process)
    }

    private func commandLineArguments() throws -> [String] {
        let modelArguments = configuration.modelValue.map { modelValue in ["--model", modelValue] } ?? []
        return [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            // Print mode only emits stream-json output with --verbose.
            "--verbose",
            // Token-by-token text deltas, so speech can start before the answer ends.
            "--include-partial-messages",
            // None of the user's hooks, plugins, CLAUDE.md or other customisation.
            "--safe-mode",
            // No tools at all: the agent can look at screenshots and talk, nothing else.
            "--tools", "",
            // Nothing about the conversation (or the screenshots) is written to disk.
            "--no-session-persistence",
            "--system-prompt", try AgentSessionSystemPrompt.compose(
                baseSystemPrompt: configuration.baseSystemPrompt,
                recentExchanges: recentExchanges
            ),
        ] + modelArguments
    }

    // Retires the current process (it finishes exiting in the background) and starts
    // a fresh one. Turns waiting to start run on the new process.
    private func replaceProcess() {
        currentProcess?.shutDown()
        currentProcess = nil
        stopAllTimers()
        launchNewProcess()
    }

    private func enterFailedState(_ failure: AgentHarnessFailure) {
        Self.logger.error("Claude Code harness failed: \(failure.summary, privacy: .public); detail: \(failure.privateDetail, privacy: .private)")
        processPhase = .failed(failure)
        stopAllTimers()
        currentProcess?.shutDown()
        currentProcess = nil
        perform(turnScheduler.failAllTurns(with: .harnessUnavailable(failure)))
    }

    private func send(_ line: String, to process: AgentProcess) {
        let generation = process.generation
        process.enqueueLineWrite(line) { [weak self] writeError in
            Task { await self?.handleWriteFailure(writeError, generation: generation) }
        }
    }

    // A failed write means the process's stdin is gone. Stopping it turns that into the
    // regular exit path, which fails the running turn with the process's stderr attached.
    private func handleWriteFailure(_ writeError: any Error, generation: Int) {
        guard generation == currentGeneration, let currentProcess else { return }
        Self.logger.error("Writing to Claude Code failed: \(writeError.localizedDescription, privacy: .public)")
        currentProcess.terminate()
    }

    // MARK: - Events from the agent

    private func handleProcessEvent(_ processEvent: AgentProcessEvent, generation: Int) {
        guard generation == currentGeneration, !isShutDown else { return }
        switch processEvent {
        case .standardOutputLine(let line):
            lastAgentOutputInstant = .now
            let streamEvent: ClaudeStreamEvent
            do {
                streamEvent = try ClaudeStreamEvent.decode(line: line)
            } catch {
                // The line may contain the user's words, and Foundation's decoding
                // errors can quote characters from it, so the error is private too.
                Self.logger.error("Skipping unreadable Claude Code output: \(String(describing: error), privacy: .private)")
                return
            }
            handleStreamEvent(streamEvent)
        case .exited(let exitReport):
            handleProcessExit(exitReport)
        }
        publishStatus()
    }

    private func handleStreamEvent(_ streamEvent: ClaudeStreamEvent) {
        switch streamEvent {
        case .controlResponse(let controlResponse):
            handleControlResponse(controlResponse)
        case .textDelta(let textDelta):
            deliverTextDeltaToRunningTurn(textDelta)
        case .result(let turnResult):
            handleTurnResult(turnResult)
        case .systemInitialization, .unknown:
            break
        }
    }

    // Handles the `initialize` answer, whether it arrives during launch or after the
    // handshake timeout already let turns start; only the former finishes launching.
    private func handleControlResponse(_ controlResponse: ClaudeControlResponse) {
        guard let initializeRequestID = unansweredInitializeRequestID, controlResponse.requestID == initializeRequestID else {
            // Interrupt acknowledgements need no action; the turn's `result` follows.
            if case .failure(let message) = controlResponse.outcome {
                Self.logger.error("Claude Code rejected control request \(controlResponse.requestID, privacy: .public): \(message, privacy: .public)")
            }
            return
        }
        unansweredInitializeRequestID = nil
        switch controlResponse.outcome {
        case .success(let payload):
            doesCurrentProcessAcceptControlRequests = true
            if let models = payload.models {
                availableModels = models
            } else {
                Self.logger.error("Claude Code's handshake listed no models")
            }
        case .failure(let message):
            Self.logger.error("Claude Code rejected the handshake, continuing without control requests: \(message, privacy: .public)")
        }
        if case .launching = processPhase {
            finishLaunching()
        }
    }

    private func finishLaunching() {
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
        processPhase = .ready
        perform(turnScheduler.resumeTurnStarts())
    }

    private func startHandshakeTimeout(generation: Int) {
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.handshakeTimeout)
            } catch {
                // Cancelled: the handshake was answered or the process went away.
                return
            }
            await self?.finishLaunchingWithoutHandshake(generation: generation)
        }
    }

    private func finishLaunchingWithoutHandshake(generation: Int) {
        guard generation == currentGeneration, case .launching = processPhase else { return }
        Self.logger.error("Claude Code didn't answer the handshake within \(Self.handshakeTimeout, privacy: .public); continuing without control requests")
        finishLaunching()
        publishStatus()
    }

    private func deliverTextDeltaToRunningTurn(_ textDelta: String) {
        guard let runningTurn = turnScheduler.runningTurn,
              runningTurn.isCallerWaitingForTerminalEvent,
              waitingTurns[runningTurn.turnID] != nil
        else { return }
        waitingTurns[runningTurn.turnID]?.streamedText.append(textDelta)
        waitingTurns[runningTurn.turnID]?.onTextDelta(textDelta)
    }

    private func handleTurnResult(_ turnResult: ClaudeTurnResult) {
        stopAllTimers()
        let shouldReplaceProcess = isProcessReplacementRequested || turnsSentToCurrentProcess >= Self.maximumTurnsPerSession
        if shouldReplaceProcess {
            // Hold the next turn back for the replacement process.
            turnScheduler.suspendTurnStarts()
        }

        let terminalEventRouting = turnScheduler.receiveTerminalEvent()
        if let turnIDToComplete = terminalEventRouting.turnIDToComplete,
           let completedTurn = waitingTurns.removeValue(forKey: turnIDToComplete) {
            complete(completedTurn, with: turnResult)
        }
        perform(terminalEventRouting.followUpActions)

        if shouldReplaceProcess {
            replaceProcess()
        }
    }

    private func complete(_ completedTurn: WaitingTurn, with turnResult: ClaudeTurnResult) {
        guard !turnResult.isError else {
            let errorMessage = turnResult.resultText
                ?? turnResult.errorMessages.first
                ?? "Claude Code ended the turn with \(turnResult.subtype)"
            completedTurn.continuation.resume(throwing: AgentTurnError.agentReportedError(message: errorMessage))
            return
        }
        let answerText = turnResult.resultText ?? completedTurn.streamedText
        rememberExchange(AgentConversationExchange(userText: completedTurn.turnInput.userText, assistantText: answerText))
        completedTurn.continuation.resume(returning: answerText)
    }

    private func rememberExchange(_ exchange: AgentConversationExchange) {
        recentExchanges.append(exchange)
        let excessExchangeCount = recentExchanges.count - Self.maximumRememberedExchanges
        if excessExchangeCount > 0 {
            recentExchanges.removeFirst(excessExchangeCount)
        }
    }

    private func handleProcessExit(_ exitReport: AgentProcessExitReport) {
        currentProcess = nil
        stopAllTimers()
        let wasLaunching: Bool
        if case .launching = processPhase {
            wasLaunching = true
        } else {
            wasLaunching = false
        }
        perform(turnScheduler.processStopped(failingRunningTurnWith: .processExited(exitReport)))

        if wasLaunching {
            // Exiting before the handshake means the CLI can't run as configured (bad
            // flags, broken install); retrying straight away would only repeat that.
            enterFailedState(AgentHarnessFailure(
                reason: .startupFailed,
                summary: "Claude Code \(exitReport.exitStatus) while starting",
                privateDetail: exitReport.recentStandardError
            ))
        } else {
            Self.logger.error("Claude Code \(exitReport.exitStatus.description, privacy: .public) unexpectedly, restarting it; stderr: \(exitReport.recentStandardError, privacy: .private)")
            processPhase = .notRunning
            launchNewProcess()
        }
    }

    // MARK: - Turns

    private func cancelTurn(_ turnID: AgentTurnID) {
        perform(turnScheduler.cancel(turnID))
        publishStatus()
    }

    private func perform(_ actions: [AgentTurnScheduler.Action]) {
        for action in actions {
            switch action {
            case .startTurn(let turnID):
                startTurn(turnID)
            case .interruptRunningTurn(let turnID):
                interruptRunningTurn(turnID)
            case .resolveTurnWithoutResult(let turnID, let resolution):
                guard let resolvedTurn = waitingTurns.removeValue(forKey: turnID) else { continue }
                switch resolution {
                case .cancelled:
                    resolvedTurn.continuation.resume(throwing: CancellationError())
                case .failed(let turnError):
                    resolvedTurn.continuation.resume(throwing: turnError)
                }
            }
        }
    }

    private func startTurn(_ turnID: AgentTurnID) {
        guard let process = currentProcess, let turnToStart = waitingTurns[turnID] else {
            // The scheduler only starts a turn that is still waiting, and only while a
            // process is ready.
            preconditionFailure("\(turnID) was started without a waiting caller or a ready process")
        }
        send(ClaudeStreamInputLine.userMessage(for: turnToStart.turnInput), to: process)
        turnsSentToCurrentProcess += 1
        lastAgentOutputInstant = .now
        startStallWatchdog(for: turnID)
    }

    private func interruptRunningTurn(_ turnID: AgentTurnID) {
        guard let process = currentProcess else { return }
        if doesCurrentProcessAcceptControlRequests {
            send(ClaudeStreamInputLine.controlRequest(requestID: "openclicky-interrupt-\(turnID.rawValue)", subtype: .interrupt), to: process)
        } else {
            // SIGINT still ends the turn with its `result`, but the process exits right
            // after, so the next turn has to wait for a replacement.
            process.sendInterruptSignal()
            isProcessReplacementRequested = true
        }
        startInterruptGraceTimer(for: turnID)
    }

    private func stopAllTimers() {
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        interruptGraceTask?.cancel()
        interruptGraceTask = nil
    }

    // Sleeps until the turn has been silent for `turnInactivityStallTimeout`, pushing
    // the deadline back whenever output arrived in the meantime.
    private func startStallWatchdog(for turnID: AgentTurnID) {
        stallWatchdogTask?.cancel()
        let generation = currentGeneration
        stallWatchdogTask = Task { [weak self] in
            while true {
                guard let stallDeadline = await self?.nextStallDeadline(for: turnID, generation: generation) else { return }
                do {
                    try await Task.sleep(until: stallDeadline, clock: .continuous)
                } catch {
                    // Cancelled: the turn ended.
                    return
                }
            }
        }
    }

    // Returns when the turn would count as stalled, or nil when there is nothing left
    // to watch (the turn ended, or it has just been declared stalled).
    private func nextStallDeadline(for turnID: AgentTurnID, generation: Int) -> ContinuousClock.Instant? {
        guard generation == currentGeneration,
              let runningTurn = turnScheduler.runningTurn,
              runningTurn.turnID == turnID,
              runningTurn.isCallerWaitingForTerminalEvent
        else { return nil }
        let stallDeadline = lastAgentOutputInstant + Self.turnInactivityStallTimeout
        if stallDeadline > .now {
            return stallDeadline
        }
        Self.logger.error("Claude Code produced no output for \(Self.turnInactivityStallTimeout, privacy: .public); interrupting \(turnID, privacy: .public)")
        perform(turnScheduler.abandonRunningTurn(failingWith: .stalled))
        publishStatus()
        return nil
    }

    private func startInterruptGraceTimer(for turnID: AgentTurnID) {
        interruptGraceTask?.cancel()
        let generation = currentGeneration
        interruptGraceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.interruptGracePeriod)
            } catch {
                // Cancelled: the interrupted turn's result arrived.
                return
            }
            await self?.replaceProcessIfInterruptWasIgnored(turnID: turnID, generation: generation)
        }
    }

    private func replaceProcessIfInterruptWasIgnored(turnID: AgentTurnID, generation: Int) {
        guard generation == currentGeneration, turnScheduler.runningTurn?.turnID == turnID else { return }
        Self.logger.error("Claude Code ignored the interrupt for \(turnID, privacy: .public); restarting it")
        perform(turnScheduler.processStopped(failingRunningTurnWith: .stalled))
        replaceProcess()
        publishStatus()
    }

    // MARK: - Status

    private func publishStatus() {
        let state: AgentHarnessState
        switch processPhase {
        case .notRunning:
            state = .idle
        case .launching:
            state = .launching
        case .ready:
            state = turnScheduler.runningTurn == nil ? .ready : .busy
        case .failed(let failure):
            state = .failed(failure)
        }
        let status = ClaudeCodeHarnessStatus(state: state, availableModels: availableModels)
        guard status != lastPublishedStatus else { return }
        lastPublishedStatus = status
        statusContinuation.yield(status)
    }
}

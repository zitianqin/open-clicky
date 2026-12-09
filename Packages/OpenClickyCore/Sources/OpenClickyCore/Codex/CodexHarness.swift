import Foundation
import os

// What the panel needs to show about the Codex harness.
public struct CodexHarnessStatus: Sendable, Equatable {
    public let state: AgentHarnessState
    // The models the installed CLI offers, from `model/list`. Empty until the first
    // launch lists them; kept while a replacement process starts.
    public let availableModels: [CodexModelOption]
    // The model the current thread runs, as Codex resolved it (its default when none
    // was chosen). Nil until a thread has started.
    public let activeModel: String?
    // Instruction files Codex adds to every thread on its own, such as the user's
    // ~/.codex/AGENTS.md, which can contradict OpenClicky's instructions. There is no
    // flag to leave them out short of a separate CODEX_HOME (and a second login).
    public let instructionSourcePaths: [String]
}

// Talks to one long-running `codex app-server` process over newline-delimited
// JSON-RPC, so turns skip the CLI's start-up cost and the thread remembers earlier turns.
//
// - Start-up: `initialize`, `initialized`, then `thread/start` (read-only sandbox, no
//   approvals, ephemeral, OpenClicky's instructions plus recent history) and
//   `model/list`.
// - Turns run one at a time (see `CodexTurnTracker`): `turn/start`, streamed
//   `item/agentMessage/delta`, then `turn/completed`. A newer turn replaces one that is
//   still waiting, and a cancelled turn is interrupted with `turn/interrupt`, never killed.
// - The process is replaced only when it crashes, ignores an interrupt, has run
//   `maximumTurnsPerSession` turns (every screenshot stays in the thread's context), or
//   the model changes. The new thread is told the recent conversation.
// - Codex only ever runs with the lockdown flags (see `CodexLockdownArguments`). If they
//   can't be built, or Codex exits before answering `initialize` (how it reacts to a
//   config value it no longer accepts), the harness fails instead of starting Codex
//   without them: measured on 0.167.0 without the flags, a command finished before the
//   turn tracker's interrupt landed. The app asks the user to update Codex.
public actor CodexHarness {
    public struct Configuration: Sendable {
        public var executableURL: URL
        // Must put `node` on PATH: `codex` is a Node script.
        public var environment: [String: String]
        // An empty directory: the agent has no tools, but this keeps it from picking up
        // any project context from wherever the app happened to start.
        public var workingDirectoryURL: URL
        // A `model` from `CodexModelOption`, or nil for Codex's default.
        public var model: String?
        public var baseSystemPrompt: String
        // The app's version, sent in `initialize`.
        public var clientVersion: String

        public init(executableURL: URL, environment: [String: String], workingDirectoryURL: URL, model: String?, baseSystemPrompt: String, clientVersion: String) {
            self.executableURL = executableURL
            self.environment = environment
            self.workingDirectoryURL = workingDirectoryURL
            self.model = model
            self.baseSystemPrompt = baseSystemPrompt
            self.clientVersion = clientVersion
        }
    }

    // Every turn's screenshots stay in the thread's context, so cost and latency grow
    // with each turn. Ten turns keeps a typical back-and-forth in one thread while
    // bounding that growth (the same bound as the Claude Code harness).
    static let maximumTurnsPerSession = 10
    // How many recent exchanges a replacement thread is told about.
    static let maximumRememberedExchanges = 10
    // Measured on 0.167.0: a cold first turn with a screenshot answers within about 5s,
    // and Codex emits status notifications throughout. 45s of silence means stuck.
    static let turnInactivityStallTimeout: Duration = .seconds(45)
    // Measured: `turn/interrupt` produces the turn's `turn/completed` within about
    // 10ms. Five seconds without one means the process isn't listening any more.
    static let interruptGracePeriod: Duration = .seconds(5)
    // Measured: `initialize` and `thread/start` are each answered within a fraction of
    // a second; a Node cold start on a busy machine adds a few seconds. 30s without
    // a thread means start-up is stuck.
    static let startupTimeout: Duration = .seconds(30)
    // Short spoken answers need little reasoning, and lower effort answers sooner.
    // Every model `model/list` reported on 0.167.0 supports it.
    static let reasoningEffort = "low"

    private enum ProcessPhase {
        case notRunning
        // Listing MCP servers for the lockdown flags, or waiting for `initialize` and
        // `thread/start` to be answered.
        case launching
        case ready(threadID: String)
        case failed(AgentHarnessFailure)
    }

    // Which of our requests an `id` belongs to, so its answer can be read.
    private enum RequestPurpose {
        case initialize
        case threadStart
        case modelList(modelsFromEarlierPages: [CodexModelOption])
        case turnStart(AgentTurnID)
        case turnInterrupt
    }

    private struct WaitingTurn {
        let turnInput: AgentTurnInput
        let continuation: CheckedContinuation<String, any Error>
        let onTextDelta: @Sendable (String) -> Void
    }

    public nonisolated let statusUpdates: AsyncStream<CodexHarnessStatus>
    private let statusContinuation: AsyncStream<CodexHarnessStatus>.Continuation

    private var configuration: Configuration
    private var processPhase = ProcessPhase.notRunning
    private var currentProcess: AgentProcess?
    // Bumped for every process; events from older processes are ignored.
    private var currentGeneration = 0
    private var hasCurrentProcessAnsweredInitialize = false
    private var lastIssuedRequestNumber = 0
    private var outstandingRequestPurposes: [CodexRequestID: RequestPurpose] = [:]
    private var turnTracker = CodexTurnTracker()
    private var waitingTurns: [AgentTurnID: WaitingTurn] = [:]
    private var lastIssuedTurnSequenceNumber: UInt64 = 0
    private var turnsSentToCurrentProcess = 0
    // Set when the process should be replaced (model change) but a turn is running.
    private var isProcessReplacementRequested = false
    private var recentExchanges: [AgentConversationExchange] = []
    private var availableModels: [CodexModelOption] = []
    private var activeModel: String?
    private var instructionSourcePaths: [String] = []
    private var lastAgentOutputInstant = ContinuousClock.now
    private var stallWatchdogTask: Task<Void, Never>?
    private var interruptGraceTask: Task<Void, Never>?
    private var startupTimeoutTask: Task<Void, Never>?
    private var isShutDown = false
    private var lastPublishedStatus: CodexHarnessStatus?

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "CodexHarness")

    // `statusUpdates` delivers the latest status to a single consumer.
    public init(configuration: Configuration) {
        self.configuration = configuration
        (statusUpdates, statusContinuation) = AsyncStream.makeStream(of: CodexHarnessStatus.self, bufferingPolicy: .bufferingNewest(1))
        statusContinuation.yield(CodexHarnessStatus(
            state: .idle,
            availableModels: [],
            activeModel: nil,
            instructionSourcePaths: []
        ))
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
    // task is cancelled (the turn is then interrupted).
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
        let agentTurnID = AgentTurnID(rawValue: lastIssuedTurnSequenceNumber)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waitingTurns[agentTurnID] = WaitingTurn(turnInput: turnInput, continuation: continuation, onTextDelta: onTextDelta)
                // The cancellation handler may already have run before the turn was registered.
                if Task.isCancelled {
                    perform(turnTracker.cancel(agentTurnID))
                } else {
                    perform(turnTracker.submit(agentTurnID))
                }
                publishStatus()
            }
        } onCancel: {
            Task { await self.cancelTurn(agentTurnID) }
        }
    }

    // Uses `model` (nil: Codex's default) from now on. The process is replaced straight
    // away when idle, or after the running turn otherwise; the conversation carries over.
    public func changeModel(to model: String?) {
        guard model != configuration.model else { return }
        configuration.model = model
        switch processPhase {
        case .notRunning, .failed:
            // The next launch picks the new model up.
            break
        case .launching:
            replaceProcess()
        case .ready:
            if turnTracker.runningAgentTurnID == nil {
                replaceProcess()
            } else {
                requestProcessReplacementAfterRunningTurn()
            }
        }
        publishStatus()
    }

    // Fails every turn, interrupts the running one, and waits for the agent process to
    // exit. Codex exits when its stdin closes (measured on 0.167.0).
    public func shutDown() async {
        guard !isShutDown else { return }
        isShutDown = true
        // Interrupt first so Codex doesn't finish the running turn (and spend tokens)
        // on its way out.
        perform(turnTracker.abandonRunningTurn(failingWith: .harnessShutDown))
        perform(turnTracker.failAllTurns(with: .harnessShutDown))
        stopTurnTimers()
        stopStartupTimeout()
        processPhase = .notRunning
        let processToStop = currentProcess
        currentProcess = nil
        publishStatus()
        statusContinuation.finish()

        guard let processToStop else { return }
        processToStop.shutDown()
        let exitStatus = await processToStop.waitForExit()
        Self.logger.info("Codex \(exitStatus.description, privacy: .public) after shutdown")
    }

    // MARK: - Process lifecycle

    private func launchNewProcess() {
        currentGeneration += 1
        let generation = currentGeneration
        turnsSentToCurrentProcess = 0
        isProcessReplacementRequested = false
        hasCurrentProcessAnsweredInitialize = false
        outstandingRequestPurposes = [:]
        turnTracker.suspendTurnStarts()
        processPhase = .launching
        startStartupTimeout(generation: generation)

        Task { [weak self, configuration] in
            let lockdownArgumentsResult: Result<[String], any Error>
            do {
                lockdownArgumentsResult = .success(try await CodexLockdownArguments.query(
                    executableURL: configuration.executableURL,
                    environment: configuration.environment
                ))
            } catch {
                lockdownArgumentsResult = .failure(error)
            }
            await self?.finishPreparingLaunch(generation: generation, lockdownArgumentsResult: lockdownArgumentsResult)
        }
    }

    private func finishPreparingLaunch(generation: Int, lockdownArgumentsResult: Result<[String], any Error>) {
        guard generation == currentGeneration, !isShutDown, case .launching = processPhase else { return }
        switch lockdownArgumentsResult {
        case .success(let lockdownArguments):
            spawnProcess(generation: generation, lockdownArguments: lockdownArguments)
        case .failure(let error):
            // Without the server list the user's MCP servers can't be turned off, and
            // Codex never runs without the full lockdown flag set.
            // The error can quote Codex's stderr, which can hold the user's paths.
            enterFailedState(AgentHarnessFailure(
                reason: .startupFailed,
                summary: "Couldn't list Codex's MCP servers to turn them off, so Codex wasn't started",
                privateDetail: String(describing: error)
            ))
        }
        publishStatus()
    }

    private func spawnProcess(generation: Int, lockdownArguments: [String]) {
        let process: AgentProcess
        do {
            try FileManager.default.createDirectory(at: configuration.workingDirectoryURL, withIntermediateDirectories: true)
            process = try AgentProcess.launch(
                executableURL: configuration.executableURL,
                arguments: ["app-server"] + lockdownArguments,
                environment: configuration.environment,
                workingDirectoryURL: configuration.workingDirectoryURL,
                generation: generation
            )
        } catch {
            // The error names the executable's path, which contains the user's account
            // name, so it goes in the private detail.
            enterFailedState(AgentHarnessFailure(reason: .startupFailed, summary: "Couldn't start Codex", privateDetail: String(describing: error)))
            return
        }

        currentProcess = process
        Task { [weak self] in
            for await processEvent in process.events {
                await self?.handleProcessEvent(processEvent, generation: generation)
            }
        }
        sendRequest(.initialize) { requestID in
            CodexClientLine.initializeRequest(requestID: requestID, clientIdentity: CodexClientIdentity(version: configuration.clientVersion))
        }
    }

    // Retires the current process (it finishes exiting in the background) and starts
    // a fresh one. Turns waiting to start run on the new process.
    private func replaceProcess() {
        currentProcess?.shutDown()
        currentProcess = nil
        stopTurnTimers()
        stopStartupTimeout()
        launchNewProcess()
    }

    private func requestProcessReplacementAfterRunningTurn() {
        isProcessReplacementRequested = true
        // Hold the pending turn back for the replacement process.
        turnTracker.suspendTurnStarts()
    }

    private func enterFailedState(_ failure: AgentHarnessFailure) {
        Self.logger.error("Codex harness failed: \(failure.summary, privacy: .public); detail: \(failure.privateDetail, privacy: .private)")
        processPhase = .failed(failure)
        stopTurnTimers()
        stopStartupTimeout()
        currentProcess?.shutDown()
        currentProcess = nil
        perform(turnTracker.failAllTurns(with: .harnessUnavailable(failure)))
    }

    private func finishLaunching(threadStartResult: CodexThreadStartResult) {
        stopStartupTimeout()
        processPhase = .ready(threadID: threadStartResult.thread.id)
        activeModel = threadStartResult.model
        instructionSourcePaths = threadStartResult.instructionSources
        perform(turnTracker.resumeTurnStarts())
    }

    private func startStartupTimeout(generation: Int) {
        stopStartupTimeout()
        startupTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.startupTimeout)
            } catch {
                // Cancelled: the thread started or the process went away.
                return
            }
            await self?.failLaunchThatTimedOut(generation: generation)
        }
    }

    private func stopStartupTimeout() {
        startupTimeoutTask?.cancel()
        startupTimeoutTask = nil
    }

    private func failLaunchThatTimedOut(generation: Int) {
        guard generation == currentGeneration, case .launching = processPhase else { return }
        enterFailedState(AgentHarnessFailure(
            reason: .startupFailed,
            summary: "Codex didn't start a thread within \(Self.startupTimeout)",
            privateDetail: currentProcess?.recentStandardError ?? ""
        ))
        publishStatus()
    }

    // MARK: - Writing to Codex

    // Allocates the next request id, remembers what it is for, and writes the line
    // `makeLine` builds for it.
    private func sendRequest(_ requestPurpose: RequestPurpose, makeLine: (CodexRequestID) -> String) {
        guard let process = currentProcess else { return }
        lastIssuedRequestNumber += 1
        let requestID = CodexRequestID.number(lastIssuedRequestNumber)
        outstandingRequestPurposes[requestID] = requestPurpose
        send(makeLine(requestID), to: process)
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
        Self.logger.error("Writing to Codex failed: \(writeError.localizedDescription, privacy: .public)")
        currentProcess.terminate()
    }

    // MARK: - Events from the agent

    private func handleProcessEvent(_ processEvent: AgentProcessEvent, generation: Int) {
        guard generation == currentGeneration, !isShutDown else { return }
        switch processEvent {
        case .standardOutputLine(let line):
            lastAgentOutputInstant = .now
            let incomingMessage: CodexIncomingMessage
            do {
                incomingMessage = try CodexIncomingMessage.decode(line: line)
            } catch {
                // Not JSON-RPC at all, so it can't be a request or an item event. The line
                // may contain the user's words, and Foundation's decoding errors can quote
                // characters from it, so the error is private too.
                Self.logger.error("Skipping unreadable Codex output: \(String(describing: error), privacy: .private)")
                return
            }
            handleIncomingMessage(incomingMessage)
        case .exited(let exitReport):
            handleProcessExit(exitReport)
        }
        publishStatus()
    }

    private func handleIncomingMessage(_ incomingMessage: CodexIncomingMessage) {
        switch incomingMessage {
        case .response(let response):
            handleResponse(response)
        case .serverRequest(let requestID, let method, let codexTurnID):
            Self.logger.error("Codex asked to \(method, privacy: .public); declining and stopping the turn")
            perform(turnTracker.receiveServerRequest(id: requestID, method: method, codexTurnID: codexTurnID))
        case .notification(let notification):
            logNotableNotification(notification)
            perform(turnTracker.receive(notification))
        }
    }

    private func logNotableNotification(_ notification: CodexServerNotification) {
        switch notification {
        case .error(let errorNotification):
            // The message can quote the request, so it is private.
            Self.logger.error("Codex reported an error (will retry: \(errorNotification.willRetry, privacy: .public)): \(errorNotification.error.message, privacy: .private)")
        case .itemLifecycle(_, let itemType) where !itemType.isAllowedInOpenClickyTurns:
            Self.logger.error("Codex started a forbidden \(itemType, privacy: .public) item; stopping the turn")
        case .itemActivity(_, let itemType) where !itemType.isAllowedInOpenClickyTurns:
            Self.logger.error("Codex reported forbidden \(itemType, privacy: .public) activity; stopping the turn")
        case .unreadableItemNotification(let method):
            Self.logger.error("Couldn't read Codex's \(method, privacy: .public); stopping the turn to be safe")
        case .unreadableNotification(let method):
            Self.logger.error("Couldn't read Codex's \(method, privacy: .public) notification")
        case .agentMessageDelta, .itemLifecycle, .itemActivity, .turnCompleted, .rateLimitsUpdated, .unknown:
            break
        }
    }

    private func handleResponse(_ response: CodexResponse) {
        guard let requestPurpose = outstandingRequestPurposes.removeValue(forKey: response.id) else {
            Self.logger.error("Codex answered request \(response.id, privacy: .public), which OpenClicky didn't send")
            return
        }
        switch (requestPurpose, response.outcome) {
        case (.initialize, .success):
            hasCurrentProcessAnsweredInitialize = true
            guard let process = currentProcess else { return }
            send(CodexClientLine.initializedNotification(), to: process)
            let baseInstructions: String
            do {
                baseInstructions = try AgentSessionSystemPrompt.compose(baseSystemPrompt: configuration.baseSystemPrompt, recentExchanges: recentExchanges)
            } catch {
                enterFailedState(AgentHarnessFailure(reason: .startupFailed, summary: "Couldn't write the earlier conversation into Codex's instructions", privateDetail: String(describing: error)))
                return
            }
            let threadConfiguration = CodexThreadConfiguration(
                workingDirectoryPath: configuration.workingDirectoryURL.path,
                baseInstructions: baseInstructions,
                model: configuration.model,
                reasoningEffort: Self.reasoningEffort
            )
            sendRequest(.threadStart) { requestID in
                CodexClientLine.threadStartRequest(requestID: requestID, threadConfiguration: threadConfiguration)
            }
            sendRequest(.modelList(modelsFromEarlierPages: [])) { requestID in
                CodexClientLine.modelListRequest(requestID: requestID, cursor: nil)
            }
        case (.initialize, .failure(let error)):
            enterFailedState(AgentHarnessFailure(reason: .startupFailed, summary: "Codex rejected initialize", privateDetail: "\(error.message)\n\(currentProcess?.recentStandardError ?? "")"))

        case (.threadStart, .success(let resultLine)):
            do {
                finishLaunching(threadStartResult: try CodexResponse.decodeResult(CodexThreadStartResult.self, fromResultLine: resultLine))
            } catch {
                // Decoding errors can quote the answer, which holds the user's paths.
                enterFailedState(AgentHarnessFailure(reason: .startupFailed, summary: "Codex's thread/start answer was unreadable", privateDetail: String(describing: error)))
            }
        case (.threadStart, .failure(let error)):
            enterFailedState(AgentHarnessFailure(reason: .startupFailed, summary: "Codex couldn't start a thread", privateDetail: "\(error.message)\n\(currentProcess?.recentStandardError ?? "")"))

        case (.modelList(let modelsFromEarlierPages), .success(let resultLine)):
            handleModelListPage(resultLine: resultLine, modelsFromEarlierPages: modelsFromEarlierPages)
        case (.modelList, .failure(let error)):
            Self.logger.error("Codex couldn't list its models: \(error.message, privacy: .public)")

        case (.turnStart(let agentTurnID), .success(let resultLine)):
            do {
                let turnStartResult = try CodexResponse.decodeResult(CodexTurnStartResult.self, fromResultLine: resultLine)
                perform(turnTracker.turnStartAccepted(agentTurnID: agentTurnID, codexTurnID: turnStartResult.turn.id))
            } catch {
                // Without the turn's id its events can't be matched; the turn can't be
                // interrupted either, so the process goes with it.
                Self.logger.error("Codex's turn/start answer was unreadable: \(String(describing: error), privacy: .private)")
                perform(turnTracker.processStopped(failingRunningTurnWith: .agentReportedError(message: "Codex's answer to the request was unreadable")))
                replaceProcess()
            }
        case (.turnStart(let agentTurnID), .failure(let error)):
            perform(turnTracker.turnStartRejected(agentTurnID: agentTurnID, message: error.message))

        case (.turnInterrupt, .success):
            break
        case (.turnInterrupt, .failure(let error)):
            // Measured: interrupting a turn that has just completed answers "no active
            // turn to interrupt"; its `turn/completed` has already arrived.
            Self.logger.info("Codex declined turn/interrupt: \(error.message, privacy: .public)")
        }
    }

    private func handleModelListPage(resultLine: Data, modelsFromEarlierPages: [CodexModelOption]) {
        let modelListPage: CodexModelListResult
        do {
            modelListPage = try CodexResponse.decodeResult(CodexModelListResult.self, fromResultLine: resultLine)
        } catch {
            Self.logger.error("Codex's model list was unreadable: \(String(describing: error), privacy: .private)")
            return
        }
        let modelsSoFar = modelsFromEarlierPages + modelListPage.data
        guard let nextCursor = modelListPage.nextCursor else {
            availableModels = modelsSoFar
            return
        }
        sendRequest(.modelList(modelsFromEarlierPages: modelsSoFar)) { requestID in
            CodexClientLine.modelListRequest(requestID: requestID, cursor: nextCursor)
        }
    }

    private func handleProcessExit(_ exitReport: AgentProcessExitReport) {
        currentProcess = nil
        stopTurnTimers()
        stopStartupTimeout()
        let wasLaunching: Bool
        if case .launching = processPhase {
            wasLaunching = true
        } else {
            wasLaunching = false
        }
        perform(turnTracker.processStopped(failingRunningTurnWith: .processExited(exitReport)))

        if wasLaunching && !hasCurrentProcessAnsweredInitialize {
            // Codex refuses to start on a config value it can't parse, so a version that
            // renamed or retyped one of the lockdown flags exits here. Starting it without
            // them would let it act before the turn tracker can stop it, so this fails
            // closed; `start()` and the next turn try again with the flags.
            enterFailedState(AgentHarnessFailure(
                reason: .lockdownFlagsRejected,
                summary: "Codex \(exitReport.exitStatus) on start-up with the settings OpenClicky needs to keep it from running commands. Update Codex (OpenClicky is tested with \(CodexVersion.minimumTestedVersion) or later) and try again",
                privateDetail: exitReport.recentStandardError
            ))
        } else if wasLaunching {
            // Retrying straight away would only repeat this.
            enterFailedState(AgentHarnessFailure(
                reason: .startupFailed,
                summary: "Codex \(exitReport.exitStatus) while starting",
                privateDetail: exitReport.recentStandardError
            ))
        } else {
            Self.logger.error("Codex \(exitReport.exitStatus.description, privacy: .public) unexpectedly, restarting it; stderr: \(exitReport.recentStandardError, privacy: .private)")
            processPhase = .notRunning
            launchNewProcess()
        }
    }

    // MARK: - Turns

    private func cancelTurn(_ agentTurnID: AgentTurnID) {
        perform(turnTracker.cancel(agentTurnID))
        publishStatus()
    }

    private func perform(_ actions: [CodexTurnTracker.Action]) {
        for action in actions {
            switch action {
            case .startTurn(let agentTurnID):
                startTurn(agentTurnID)
            case .interruptRunningTurn(let agentTurnID, let codexTurnID):
                if let codexTurnID {
                    sendInterrupt(codexTurnID: codexTurnID)
                }
                startInterruptGraceTimer(for: agentTurnID)
            case .interruptUnrecognizedCodexTurn(let codexTurnID):
                sendInterrupt(codexTurnID: codexTurnID)
            case .declineServerRequest(let requestID):
                guard let process = currentProcess else { continue }
                send(CodexClientLine.declineServerRequest(requestID: requestID), to: process)
            case .deliverTextDelta(let agentTurnID, let textDelta):
                waitingTurns[agentTurnID]?.onTextDelta(textDelta)
            case .completeTurn(let agentTurnID, let answerText):
                guard let completedTurn = waitingTurns.removeValue(forKey: agentTurnID) else { continue }
                rememberExchange(AgentConversationExchange(userText: completedTurn.turnInput.userText, assistantText: answerText))
                completedTurn.continuation.resume(returning: answerText)
            case .resolveTurnWithoutResult(let agentTurnID, let resolution):
                guard let resolvedTurn = waitingTurns.removeValue(forKey: agentTurnID) else { continue }
                switch resolution {
                case .cancelled:
                    resolvedTurn.continuation.resume(throwing: CancellationError())
                case .failed(let turnError):
                    resolvedTurn.continuation.resume(throwing: turnError)
                }
            case .runningTurnEnded:
                stopTurnTimers()
                if isProcessReplacementRequested || turnsSentToCurrentProcess >= Self.maximumTurnsPerSession {
                    replaceProcess()
                }
            }
        }
    }

    private func startTurn(_ agentTurnID: AgentTurnID) {
        guard case .ready(let threadID) = processPhase, let turnToStart = waitingTurns[agentTurnID] else {
            // The tracker only starts a turn that is still waiting, and only while a
            // thread is ready.
            preconditionFailure("\(agentTurnID) was started without a waiting caller or a ready thread")
        }
        sendRequest(.turnStart(agentTurnID)) { requestID in
            CodexClientLine.turnStartRequest(requestID: requestID, threadID: threadID, turnInput: turnToStart.turnInput)
        }
        turnsSentToCurrentProcess += 1
        if turnsSentToCurrentProcess >= Self.maximumTurnsPerSession {
            // This thread is full: the next turn waits for the replacement process.
            turnTracker.suspendTurnStarts()
        }
        lastAgentOutputInstant = .now
        startStallWatchdog(for: agentTurnID)
    }

    private func sendInterrupt(codexTurnID: String) {
        guard case .ready(let threadID) = processPhase else { return }
        sendRequest(.turnInterrupt) { requestID in
            CodexClientLine.turnInterruptRequest(requestID: requestID, threadID: threadID, codexTurnID: codexTurnID)
        }
    }

    private func rememberExchange(_ exchange: AgentConversationExchange) {
        recentExchanges.append(exchange)
        let excessExchangeCount = recentExchanges.count - Self.maximumRememberedExchanges
        if excessExchangeCount > 0 {
            recentExchanges.removeFirst(excessExchangeCount)
        }
    }

    private func stopTurnTimers() {
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        interruptGraceTask?.cancel()
        interruptGraceTask = nil
    }

    // Sleeps until the turn has been silent for `turnInactivityStallTimeout`, pushing
    // the deadline back whenever output arrived in the meantime.
    private func startStallWatchdog(for agentTurnID: AgentTurnID) {
        stallWatchdogTask?.cancel()
        let generation = currentGeneration
        stallWatchdogTask = Task { [weak self] in
            while true {
                guard let stallDeadline = await self?.nextStallDeadline(for: agentTurnID, generation: generation) else { return }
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
    private func nextStallDeadline(for agentTurnID: AgentTurnID, generation: Int) -> ContinuousClock.Instant? {
        guard generation == currentGeneration,
              turnTracker.runningAgentTurnID == agentTurnID,
              turnTracker.isRunningTurnCallerWaiting
        else { return nil }
        let stallDeadline = lastAgentOutputInstant + Self.turnInactivityStallTimeout
        if stallDeadline > .now {
            return stallDeadline
        }
        Self.logger.error("Codex produced no output for \(Self.turnInactivityStallTimeout, privacy: .public); interrupting \(agentTurnID, privacy: .public)")
        perform(turnTracker.abandonRunningTurn(failingWith: .stalled))
        publishStatus()
        return nil
    }

    private func startInterruptGraceTimer(for agentTurnID: AgentTurnID) {
        interruptGraceTask?.cancel()
        let generation = currentGeneration
        interruptGraceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.interruptGracePeriod)
            } catch {
                // Cancelled: the interrupted turn's `turn/completed` arrived.
                return
            }
            await self?.replaceProcessIfInterruptWasIgnored(agentTurnID: agentTurnID, generation: generation)
        }
    }

    private func replaceProcessIfInterruptWasIgnored(agentTurnID: AgentTurnID, generation: Int) {
        guard generation == currentGeneration, turnTracker.runningAgentTurnID == agentTurnID else { return }
        Self.logger.error("Codex ignored the interrupt for \(agentTurnID, privacy: .public); restarting it")
        perform(turnTracker.processStopped(failingRunningTurnWith: .stalled))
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
            state = turnTracker.runningAgentTurnID == nil ? .ready : .busy
        case .failed(let failure):
            state = .failed(failure)
        }
        let status = CodexHarnessStatus(
            state: state,
            availableModels: availableModels,
            activeModel: activeModel,
            instructionSourcePaths: instructionSourcePaths
        )
        guard status != lastPublishedStatus else { return }
        lastPublishedStatus = status
        statusContinuation.yield(status)
    }
}

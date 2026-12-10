import Foundation
import os

// Talks to one long-running `codex app-server` process over newline-delimited
// JSON-RPC, so turns skip the CLI's start-up cost and the thread remembers earlier turns.
//
// - Start-up: `initialize`, `initialized`, then `thread/start` (read-only sandbox, no
//   approvals, ephemeral, OpenClicky's instructions plus recent history) with
//   `model/list` alongside it, so the list never delays the thread.
// - Turns run one at a time (see `CodexTurnTracker`): `turn/start`, streamed
//   `item/agentMessage/delta`, then `turn/completed`. A newer turn replaces one that
//   is still waiting, and a cancelled turn is interrupted with `turn/interrupt`, never
//   killed. Each `turn/start` asks for low reasoning effort when the model the thread
//   runs (named in the `thread/start` answer) lists it in `model/list`; otherwise
//   Codex keeps its own setting.
// - The process is replaced only when it crashes after being sent a turn, ignores an
//   interrupt, has run `AgentHarnessLimits.maximumTurnsPerSession` turns (every
//   screenshot stays in the thread's context), the model changes, or it did something
//   forbidden after being sent a turn (its thread may hold a tool's output or a
//   running sub-agent). The new thread is told the recent conversation. A process
//   that exits or acts before it was sent a turn leaves the harness failed instead,
//   so it can't loop.
// - Codex only ever runs with the lockdown flags (see `CodexLockdownArguments`). If they
//   can't be built, or Codex exits before answering `initialize` (a config value it
//   rejects, an error in the user's own config, a crash), the harness fails instead of
//   starting Codex without them: measured on 0.167.0 without the flags, a command
//   finished before the turn tracker's interrupt landed.
actor CodexHarness: AgentHarness {
    struct Configuration: Sendable {
        var executableURL: URL
        // Must put `node` on PATH: `codex` is a Node script.
        var environment: [String: String]
        // An empty directory: the agent has no tools, but this keeps it from picking up
        // any project context from wherever the app happened to start.
        var workingDirectoryURL: URL
        // A `model` from `CodexModelOption`, or nil for Codex's default.
        var model: String?
        var baseSystemPrompt: String
        // The app's version, sent in `initialize`.
        var clientVersion: String

        init(executableURL: URL, environment: [String: String], workingDirectoryURL: URL, model: String?, baseSystemPrompt: String, clientVersion: String) {
            self.executableURL = executableURL
            self.environment = environment
            self.workingDirectoryURL = workingDirectoryURL
            self.model = model
            self.baseSystemPrompt = baseSystemPrompt
            self.clientVersion = clientVersion
        }
    }

    // Measured: `initialize` and `thread/start` are each answered within a fraction of
    // a second; a Node cold start on a busy machine adds a few seconds. 30s without
    // a thread means start-up is stuck.
    static let startupTimeout: Duration = .seconds(30)

    private enum ProcessPhase {
        case notRunning
        // Listing MCP servers for the lockdown flags, or waiting for `initialize` and
        // `thread/start` to be answered.
        case launching
        // `threadModel` is the model the thread runs, from the `thread/start` answer.
        case ready(threadID: String, threadModel: String)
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
        // `AgentConversationMemory.conversationNumber` when the turn was sent; nil until then.
        var sentInConversationNumber: Int?
    }

    nonisolated let statusUpdates: AsyncStream<AgentHarnessStatus>
    private let statusContinuation: AsyncStream<AgentHarnessStatus>.Continuation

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
    // Set when the process should be replaced (model change, new chat, forbidden
    // activity) but a turn is running.
    private var isProcessReplacementRequested = false
    private var conversationMemory = AgentConversationMemory()
    private var availableModels: [CodexModelOption] = []
    // The model Codex resolved for the last thread started without a chosen model.
    // It is the real default: the user's own Codex config can name a different model
    // than the one `model/list` marks as default.
    private var modelRunWithoutChoice: String?
    private var turnWatchdog = AgentTurnWatchdog()
    private var startupTimeoutTask: Task<Void, Never>?
    private var isShutDown = false
    private var lastPublishedStatus: AgentHarnessStatus?

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "CodexHarness")

    // `statusUpdates` delivers the latest status to a single consumer.
    init(configuration: Configuration) {
        self.configuration = configuration
        (statusUpdates, statusContinuation) = AsyncStream.makeStream(of: AgentHarnessStatus.self, bufferingPolicy: .bufferingNewest(1))
        statusContinuation.yield(AgentHarnessStatus(state: .idle, availableModels: []))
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
    func start() {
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
    func respond(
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
                // This closure runs on the actor without suspending, so cancellation
                // either landed before this check (answered here, and the cancellation
                // handler's `cancelTurn` then finds no such turn) or lands after the
                // submit (and `cancelTurn` interrupts it).
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waitingTurns[agentTurnID] = WaitingTurn(turnInput: turnInput, continuation: continuation, onTextDelta: onTextDelta)
                perform(turnTracker.submit(agentTurnID))
                publishStatus()
            }
        } onCancel: {
            Task { await self.cancelTurn(agentTurnID) }
        }
    }

    // Uses `model` (nil: Codex's default) from now on. The process is replaced straight
    // away when idle, or after the running turn otherwise; the conversation carries over.
    func changeModel(to model: String?) {
        guard model != configuration.model else { return }
        configuration.model = model
        replaceProcessWhenIdle()
    }

    // Forgets the conversation and replaces the process like a model change does, so the
    // next thread starts with no earlier exchanges in its instructions.
    func startNewConversation() {
        conversationMemory.startNewConversation()
        replaceProcessWhenIdle()
    }

    // Replaces the process straight away when no turn is running, or after the running
    // turn otherwise; a process that isn't running picks the change up at its next launch.
    private func replaceProcessWhenIdle() {
        switch processPhase {
        case .notRunning, .failed:
            // The next launch picks the change up.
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
    func shutDown() async {
        guard !isShutDown else { return }
        isShutDown = true
        // Interrupt first so Codex doesn't finish the running turn (and spend tokens)
        // on its way out.
        perform(turnTracker.abandonRunningTurn(failingWith: .harnessShutDown))
        perform(turnTracker.failAllTurns(with: .harnessShutDown))
        turnWatchdog.stop()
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
        turnTracker.threadDiscarded()
        processPhase = .launching
        // `codex mcp list` and `app-server` both run in the working directory, so it
        // has to exist before either.
        do {
            try FileManager.default.createDirectory(at: configuration.workingDirectoryURL, withIntermediateDirectories: true)
        } catch {
            // The error names the directory's path, which contains the user's account
            // name, so it goes in the private detail.
            enterFailedState(AgentHarnessFailure(summary: "Couldn't create Codex's working directory", privateDetail: String(describing: error)))
            return
        }
        startStartupTimeout(generation: generation)

        Task { [weak self, configuration] in
            let lockdownArgumentsResult: Result<[String], any Error>
            do {
                lockdownArgumentsResult = .success(try await CodexLockdownArguments.query(
                    executableURL: configuration.executableURL,
                    environment: configuration.environment,
                    workingDirectoryURL: configuration.workingDirectoryURL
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
        case .failure(CodexLockdownArgumentsError.mcpServersCannotBeTurnedOff(let mcpServerNames)):
            // The names come from the user's config, so they go in the private detail,
            // which the panel shows right after the summary's colon, followed by what
            // to do about them.
            enterFailedState(AgentHarnessFailure(
                summary: "Codex wasn't started because OpenClicky can't turn off these MCP servers",
                privateDetail: "\(mcpServerNames.joined(separator: ", ")). Rename them in ~/.codex/config.toml to use only letters, digits, - and _, or remove them"
            ))
        case .failure(let error):
            // Without the server list the user's MCP servers can't be turned off, and
            // Codex never runs without the full lockdown flag set.
            // The error can quote Codex's stderr, which can hold the user's paths.
            enterFailedState(AgentHarnessFailure(
                summary: "Couldn't list Codex's MCP servers to turn them off, so Codex wasn't started",
                privateDetail: String(describing: error)
            ))
        }
        publishStatus()
    }

    private func spawnProcess(generation: Int, lockdownArguments: [String]) {
        let process: AgentProcess
        do {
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
            enterFailedState(AgentHarnessFailure(summary: "Couldn't start Codex", privateDetail: String(describing: error)))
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
        turnWatchdog.stop()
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
        // Retires the failed process's events: its exit must not relaunch Codex, which
        // would fail the same way, forever. `start()` and the next turn try again.
        currentGeneration += 1
        processPhase = .failed(failure)
        turnWatchdog.stop()
        stopStartupTimeout()
        currentProcess?.shutDown()
        currentProcess = nil
        perform(turnTracker.failAllTurns(with: .harnessUnavailable(failure)))
    }

    private func finishLaunching(threadStartResult: CodexThreadStartResult) {
        stopStartupTimeout()
        processPhase = .ready(threadID: threadStartResult.thread.id, threadModel: threadStartResult.model)
        turnTracker.threadStarted(codexThreadID: threadStartResult.thread.id)
        if configuration.model == nil {
            modelRunWithoutChoice = threadStartResult.model
        }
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
            turnWatchdog.recordAgentOutput()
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
        case .serverRequest(let requestID, let method, let scope):
            Self.logger.error("Codex asked to \(method, privacy: .public); declining")
            perform(turnTracker.receiveServerRequest(id: requestID, method: method, scope: scope))
        case .notification(let notification, let scope):
            logNotableNotification(notification)
            perform(turnTracker.receive(notification, scope: scope))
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
        case .forbiddenActivity(let method):
            Self.logger.error("Codex reported forbidden \(method, privacy: .public) activity; stopping the turn")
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
            startThread()
            // The list only fills the model picker and decides each turn's reasoning
            // effort, so the thread doesn't wait for it.
            sendRequest(.modelList(modelsFromEarlierPages: [])) { requestID in
                CodexClientLine.modelListRequest(requestID: requestID, cursor: nil)
            }
        case (.initialize, .failure(let error)):
            enterFailedState(AgentHarnessFailure(summary: "Codex rejected initialize", privateDetail: "\(error.message)\n\(currentProcess?.recentStandardError ?? "")"))

        case (.threadStart, .success(let resultLine)):
            do {
                finishLaunching(threadStartResult: try CodexResponse.decodeResult(CodexThreadStartResult.self, fromResultLine: resultLine))
            } catch {
                // Decoding errors can quote the answer, which holds the user's paths.
                enterFailedState(AgentHarnessFailure(summary: "Codex's thread/start answer was unreadable", privateDetail: String(describing: error)))
            }
        case (.threadStart, .failure(let error)):
            enterFailedState(AgentHarnessFailure(summary: "Codex couldn't start a thread", privateDetail: "\(error.message)\n\(currentProcess?.recentStandardError ?? "")"))

        case (.modelList(let modelsFromEarlierPages), .success(let resultLine)):
            handleModelListPage(resultLine: resultLine, modelsFromEarlierPages: modelsFromEarlierPages)
        case (.modelList, .failure(let error)):
            // Turns still run; their reasoning effort is left to Codex.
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

    private func startThread() {
        let baseInstructions: String
        do {
            baseInstructions = try AgentSessionSystemPrompt.compose(baseSystemPrompt: configuration.baseSystemPrompt, recentExchanges: conversationMemory.recentExchanges)
        } catch {
            enterFailedState(AgentHarnessFailure(summary: "Couldn't write the earlier conversation into Codex's instructions", privateDetail: String(describing: error)))
            return
        }
        let threadConfiguration = CodexThreadConfiguration(
            workingDirectoryPath: configuration.workingDirectoryURL.path,
            baseInstructions: baseInstructions,
            model: configuration.model
        )
        sendRequest(.threadStart) { requestID in
            CodexClientLine.threadStartRequest(requestID: requestID, threadConfiguration: threadConfiguration)
        }
    }

    private func handleProcessExit(_ exitReport: AgentProcessExitReport) {
        currentProcess = nil
        turnWatchdog.stop()
        stopStartupTimeout()
        let wasLaunching: Bool
        if case .launching = processPhase {
            wasLaunching = true
        } else {
            wasLaunching = false
        }
        perform(turnTracker.processStopped(failingRunningTurnWith: .processExited(exitReport)))

        if wasLaunching {
            // Exiting before a thread started means Codex can't run as configured, and
            // retrying straight away would only repeat that. Before `initialize` is
            // answered that may be a lockdown flag this version rejects, an error in
            // the user's own Codex config, or a crash; its stderr (shown in the panel)
            // says which. Starting Codex without the flags would let it act before the
            // turn tracker can stop it, so this fails closed; `start()` and the next
            // turn try again with the flags.
            let summary = hasCurrentProcessAnsweredInitialize
                ? "Codex \(exitReport.exitStatus) while starting"
                : "Codex \(exitReport.exitStatus) while starting (it may have rejected OpenClicky's safety settings, or your Codex config has an error)"
            enterFailedState(AgentHarnessFailure(summary: summary, privateDetail: exitReport.recentStandardError))
        } else if turnsSentToCurrentProcess == 0 {
            // A fresh process that dies with nothing asked of it would most likely die
            // the same way after a relaunch, in a loop. `start()` and the next turn
            // try again.
            enterFailedState(AgentHarnessFailure(
                summary: "Codex \(exitReport.exitStatus) while idle, before OpenClicky asked it anything",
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
                if let codexTurnID, case .ready(let threadID, _) = processPhase {
                    sendInterrupt(codexThreadID: threadID, codexTurnID: codexTurnID)
                }
                startInterruptGraceTimer(for: agentTurnID)
            case .interruptOtherCodexTurn(let codexThreadID, let codexTurnID):
                sendInterrupt(codexThreadID: codexThreadID, codexTurnID: codexTurnID)
            case .discardThread:
                if turnTracker.runningAgentTurnID != nil {
                    Self.logger.error("Codex did something forbidden; discarding its thread after the running turn")
                    requestProcessReplacementAfterRunningTurn()
                } else if turnsSentToCurrentProcess == 0 {
                    // A fresh process acting before it was asked anything would most
                    // likely do it again after a relaunch, in a loop (a hook the user's
                    // admin-managed config keeps on, for example). `start()` and the
                    // next turn try again.
                    enterFailedState(AgentHarnessFailure(
                        summary: "Codex did something OpenClicky doesn't allow before it was asked anything, so it was stopped",
                        privateDetail: ""
                    ))
                } else {
                    Self.logger.error("Codex did something forbidden; discarding its thread for a fresh one")
                    replaceProcess()
                }
            case .declineServerRequest(let requestID):
                guard let process = currentProcess else { continue }
                send(CodexClientLine.declineServerRequest(requestID: requestID), to: process)
            case .deliverTextDelta(let agentTurnID, let textDelta):
                waitingTurns[agentTurnID]?.onTextDelta(textDelta)
            case .completeTurn(let agentTurnID, let answerText):
                guard let completedTurn = waitingTurns.removeValue(forKey: agentTurnID) else { continue }
                // The conversation number is recorded when the turn is sent, and only a
                // sent turn can complete, so a missing one is a harness bug. The answer is
                // still returned, but not remembered: it can't be told which conversation
                // it belongs to.
                if let sentInConversationNumber = completedTurn.sentInConversationNumber {
                    conversationMemory.rememberExchange(
                        AgentConversationExchange(userText: completedTurn.turnInput.userText, assistantText: answerText),
                        sentInConversationNumber: sentInConversationNumber
                    )
                } else {
                    Self.logger.fault("A Codex turn completed without having been sent; its answer is not remembered")
                }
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
                turnWatchdog.stop()
                if isProcessReplacementRequested || turnsSentToCurrentProcess >= AgentHarnessLimits.maximumTurnsPerSession {
                    replaceProcess()
                }
            }
        }
    }

    private func startTurn(_ agentTurnID: AgentTurnID) {
        guard case .ready(let threadID, let threadModel) = processPhase, let turnToStart = waitingTurns[agentTurnID] else {
            // The tracker only starts a turn that is still waiting, and only while a
            // thread is ready.
            preconditionFailure("\(agentTurnID) was started without a waiting caller or a ready thread")
        }
        let reasoningEffort = CodexModelOption.reasoningEffortToRequest(forThreadModel: threadModel, availableModels: availableModels)
        sendRequest(.turnStart(agentTurnID)) { requestID in
            CodexClientLine.turnStartRequest(requestID: requestID, threadID: threadID, turnInput: turnToStart.turnInput, reasoningEffort: reasoningEffort)
        }
        waitingTurns[agentTurnID]?.sentInConversationNumber = conversationMemory.conversationNumber
        turnsSentToCurrentProcess += 1
        if turnsSentToCurrentProcess >= AgentHarnessLimits.maximumTurnsPerSession {
            // This thread is full: the next turn waits for the replacement process.
            turnTracker.suspendTurnStarts()
        }
        startStallWatchdog(for: agentTurnID)
    }

    // `turn/interrupt` names the thread as well as the turn: a sub-agent's turn lives
    // in its own thread.
    private func sendInterrupt(codexThreadID: String, codexTurnID: String) {
        sendRequest(.turnInterrupt) { requestID in
            CodexClientLine.turnInterruptRequest(requestID: requestID, threadID: codexThreadID, codexTurnID: codexTurnID)
        }
    }

    private func startStallWatchdog(for agentTurnID: AgentTurnID) {
        let generation = currentGeneration
        turnWatchdog.startStallWatchdog { [weak self] in
            await self?.nextStallDeadline(for: agentTurnID, generation: generation)
        }
    }

    // Returns when the turn would count as stalled, or nil when there is nothing left
    // to watch (the turn ended, or it has just been declared stalled).
    private func nextStallDeadline(for agentTurnID: AgentTurnID, generation: Int) -> ContinuousClock.Instant? {
        guard generation == currentGeneration,
              turnTracker.runningAgentTurnID == agentTurnID,
              turnTracker.isRunningTurnCallerWaiting
        else { return nil }
        if let upcomingStallDeadline = turnWatchdog.upcomingStallDeadline {
            return upcomingStallDeadline
        }
        Self.logger.error("Codex produced no output for \(AgentHarnessLimits.turnInactivityStallTimeout, privacy: .public); interrupting \(agentTurnID, privacy: .public)")
        perform(turnTracker.abandonRunningTurn(failingWith: .stalled))
        publishStatus()
        return nil
    }

    private func startInterruptGraceTimer(for agentTurnID: AgentTurnID) {
        let generation = currentGeneration
        turnWatchdog.startInterruptGraceTimer { [weak self] in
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
        let status = AgentHarnessStatus(
            state: state,
            availableModels: CodexModelOption.agentModelOptions(
                offeredFrom: availableModels,
                modelRunWithoutChoice: modelRunWithoutChoice
            )
        )
        guard status != lastPublishedStatus else { return }
        lastPublishedStatus = status
        statusContinuation.yield(status)
    }
}

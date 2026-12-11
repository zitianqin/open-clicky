import Foundation
import os

// Runs one turn of a background job on the user's Codex CLI: the record's
// `pendingTurn`, in a new ephemeral thread on a `codex app-server` started for the turn
// with the job lockdown (`CodexLockdownProfile.job`). The thread knows the job only from
// the turn text, rebuilt from the record each time (`CodexJobLaunch.turnText`). Every
// state change goes through `JobStore`, by way of `JobSessionRecordKeeper`:
//
//   run(): slotGranted → starting → claimSession → `codex mcp list` → spawn app-server →
//          recordSessionProcess → sessionStarted (running) → initialize →
//          thread/start (checked) → turn/start → events… → turn/completed →
//          stdin closed → exit → releaseSession → turnFinished
//
// Calling `run()` is the slot grant, as for `ClaudeJobSession`.
//
// Fail closed: the thread must be the one asked for (`CodexJobLaunch.threadStartProblem`)
// before the turn is sent; every message goes through the job's `CodexActivityCheck`
// (sub-agents, tools jobs don't have, hooks, MCP servers, settings that don't keep to
// the sandbox); a command or file change before Codex has reported the thread's
// settings, or a turn that ends without exactly one passing report, fails the turn.
// Codex never asks a job anything (approval policy `never`): any request it makes is
// declined, and all but a sign-in refresh fail the turn. A failed turn's process is
// shut down, which ends its commands (FINDINGS §37, §42); the next turn starts a new
// thread, so nothing of the stopped one is kept.
//
// The turn stays the record's `unansweredTurn` until it completes with its final
// message, so a turn that failed or stopped is sent again after the next Resume.
public actor CodexJobSession: JobSessionRecording {
    public struct Configuration: Sendable {
        public var executableURL: URL
        // The environment the CLI was found with. Only what `JobProcessEnvironment`
        // passes on for Codex reaches app-server, and its commands see only that
        // (`CodexLockdownArguments.jobShellEnvironmentPolicyOverrides`).
        public var resolvedEnvironment: [String: String]
        // OpenClicky's version, sent in `initialize`.
        public var clientVersion: String

        public init(executableURL: URL, resolvedEnvironment: [String: String], clientVersion: String) {
            self.executableURL = executableURL
            self.resolvedEnvironment = resolvedEnvironment
            self.clientVersion = clientVersion
        }
    }

    // A session runs exactly one process.
    private static let processGeneration = 1

    private enum RequestPurpose: Sendable {
        case threadStart
        case turnStart
        case turnInterrupt
    }

    public nonisolated let updates: AsyncStream<JobSessionUpdate>
    private let updatesContinuation: AsyncStream<JobSessionUpdate>.Continuation

    private let jobID: JobID
    private let configuration: Configuration
    let recordKeeper: JobSessionRecordKeeper

    private var hasRun = false
    // Set from the spawn until the process exits.
    private var connection: CodexAppServerConnection<RequestPurpose>?
    // Known once the launch is prepared.
    private var jobRecordAtStart: JobRecord?
    private var turn: JobTurn?
    private var jobFolderPath = ""
    private var activityCheck = CodexActivityCheck(policy: .chat)
    // Codex's own folder, from `initialize`, where its global AGENTS.md may be read from.
    private var codexHome: String?
    private var codexThreadID: String?
    private var codexTurnID: String?
    // `thread/settings/updated` reports that kept to the job's sandbox; Codex sends one per
    // thread, before the turn acts (measured on 0.167.0).
    private var passingSettingsUpdateCount = 0
    private var latestTokenUsage: CodexThreadTokenUsageUpdate.TokenUsage?
    // Set once the turn's usage is on the record: at its completion, else at the exit, so
    // a stopped turn's usage counts too.
    private var hasRecordedTurnUsage = false
    // The turn's outcome once it is known; applied after the process has exited.
    var decidedTurnOutcome: JobOutcome?
    // Set once the turn has completed (stdin is then closed), or the process is being
    // ended (its output no longer counts).
    private var hasTurnCompleted = false
    private var isProcessBeingStopped = false
    private var hasSentInterrupt = false
    private(set) var isQuitRequested = false

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "CodexJobSession")

    // `updates` has a single consumer.
    public init(jobID: JobID, store: JobStore, configuration: Configuration) {
        self.jobID = jobID
        self.configuration = configuration
        (updates, updatesContinuation) = AsyncStream.makeStream(of: JobSessionUpdate.self)
        recordKeeper = JobSessionRecordKeeper(jobID: jobID, store: store, updatesContinuation: updatesContinuation)
    }

    // Runs the record's pending turn to its end: returns once the process has exited and
    // the record holds the outcome. Throws only for misuse (a job that isn't a queued
    // Codex job with a turn waiting, run twice); a job that fails is reported through
    // its record.
    public func run() async throws(JobSessionError) {
        guard !hasRun else { throw .alreadyRun }
        hasRun = true
        defer { updatesContinuation.finish() }

        guard try await recordKeeper.queuedRecordToRun(expectedAgentKind: .codex) != nil else { return }
        // A quit before the slot grant leaves the job queued with its turn.
        guard !isQuitRequested else { return }
        guard case .granted(let startingJobRecord, let grantedTurn) = try await recordKeeper.grantSlot() else { return }
        jobRecordAtStart = startingJobRecord
        turn = grantedTurn

        guard let appServerLaunch = await prepareLaunch() else { return }
        let lockdownArgumentsResult = await CodexAppServerConnection<RequestPurpose>.lockdownArguments(for: appServerLaunch)
        let lockdownArguments: [String]
        switch lockdownArgumentsResult {
        case .success(let arguments):
            lockdownArguments = arguments
        case .failure(let failure):
            await finishTurn(with: .failed(reason: .couldNotStart(detail: "\(failure.summary): \(failure.privateDetail)")))
            return
        }
        // Nothing suspends from here to the spawn, so a later quit or cancel finds the
        // process.
        guard await claimSessionForSpawn() else { return }

        let connectionResult = CodexAppServerConnection<RequestPurpose>.start(
            appServerLaunch,
            lockdownArguments: lockdownArguments,
            generation: Self.processGeneration,
            clientVersion: configuration.clientVersion,
            onWriteFailure: { [weak self] writeError in
                Task { await self?.handleWriteFailure(writeError) }
            }
        )
        let process: AgentProcess
        switch connectionResult {
        case .success(let startedConnection):
            connection = startedConnection
            process = startedConnection.process
        case .failure(let failure):
            await releaseSessionAndFinishTurn(defaultOutcome: .failed(reason: .couldNotStart(detail: "\(failure.summary): \(failure.privateDetail)")))
            return
        }
        await recordSessionProcess(process)
        await markSessionStarted()

        for await processEvent in process.events {
            switch processEvent {
            case .standardOutputLine(let line):
                await handleOutputLine(line)
            case .exited(let exitReport):
                let hadAnsweredInitialize = connection?.hasAnsweredInitialize ?? false
                connection = nil
                await recordTurnUsageIfNotYetRecorded()
                let defaultOutcome: JobOutcome = hadAnsweredInitialize
                    ? .failed(reason: .processExitedUnexpectedly(detail: exitReport.description))
                    : .failed(reason: .couldNotStart(detail: Self.exitedWhileStartingDetail(exitReport)))
                await releaseSessionAndFinishTurn(defaultOutcome: defaultOutcome)
            }
        }
    }

    // Stops the job. The turn is interrupted and app-server shut down: stdin closed,
    // which ends it and the commands it started (FINDINGS §37); if it doesn't go,
    // `AgentProcess.shutDown()` sends SIGTERM, then SIGKILL, each after SIGKILL to the
    // process groups of its commands, which a signal to app-server alone would leave
    // running (§42). The job finishes as cancelled when the process exits. A job that
    // hasn't started yet is cancelled at once.
    public func cancel() async throws(JobSessionError) {
        guard let cancellingJobRecord = try await applyLifecycleEventFailingJobIfUnsaved(.cancelRequested),
              case .cancelling = cancellingJobRecord.lifecycleState else { return }
        stopProcess()
    }

    // The user's Force stop while cancelling: SIGKILL to the process groups of
    // app-server's commands, then SIGTERM to app-server. Pressing it again signals again.
    public func forceStop() async throws(JobSessionError) {
        guard try await requestForceStopFailingJobIfUnsaved() else { return }
        connection?.process.terminate()
    }

    // OpenClicky is quitting: the turn ends as interrupted (resumable later) and
    // app-server is shut down with `AgentProcess.shutDown()`'s bounded escalation. A
    // session still starting spawns nothing; one whose `run()` hasn't reached the slot
    // grant leaves the job queued with its turn. Await `run()` to know the process is
    // gone and the record holds the outcome.
    public func stopForAppQuit() {
        isQuitRequested = true
        // A turn that has completed keeps its outcome, decided once its record is saved.
        if !hasTurnCompleted {
            decideTurnOutcome(.interrupted(reason: .appStoppedWhileAgentWasWorking))
        }
        stopProcess()
    }

    // MARK: - Launch

    // Everything the spawn needs, checked. Fails the job (and returns nil) when the job
    // folder is gone, unsafe or holds a `.codex` folder, or the environment lacks what
    // Codex needs.
    private func prepareLaunch() async -> CodexAppServerLaunch? {
        guard let workspace = await workspaceForTurn() else { return nil }
        if let jobFolderProblem = CodexJobLaunch.jobFolderProblem(workspace) {
            await finishTurn(with: .failed(reason: .couldNotStart(detail: jobFolderProblem)))
            return nil
        }
        let environment: [String: String]
        do {
            environment = try JobProcessEnvironment.environment(inheritingFrom: configuration.resolvedEnvironment, workspace: workspace, agentKind: .codex)
        } catch {
            await finishTurn(with: .failed(reason: .couldNotStart(detail: error.description)))
            return nil
        }
        jobFolderPath = workspace.folderURL.path
        activityCheck = CodexActivityCheck(policy: .job(expectedSettings: CodexJobThreadSettings(jobFolderPath: jobFolderPath)))
        return CodexAppServerLaunch(
            executableURL: configuration.executableURL,
            environment: environment,
            workingDirectoryURL: workspace.folderURL,
            lockdownProfile: .job
        )
    }

    private static func exitedWhileStartingDetail(_ exitReport: AgentProcessExitReport) -> String {
        let failure = CodexAppServerConnection<RequestPurpose>.exitedWhileStartingFailure(exitReport, hadAnsweredInitialize: false)
        return "\(failure.summary): \(failure.privateDetail)"
    }

    func stopTurnCancelledBeforeSessionStarted() {
        stopProcess()
    }

    // MARK: - Messages

    private func handleOutputLine(_ line: String) async {
        // A process being ended may still flush output; none of it counts.
        guard !isProcessBeingStopped, !hasTurnCompleted else { return }
        let incomingMessage: CodexIncomingMessage
        do {
            incomingMessage = try CodexIncomingMessage.decode(line: line)
        } catch {
            stop(becauseOf: CodexForbiddenActivity(
                description: "Codex sent a line OpenClicky couldn't read, so the job was stopped to be safe",
                scope: CodexMessageScope(codexThreadID: nil, codexTurnID: nil)
            ))
            return
        }
        switch incomingMessage {
        case .response(let response):
            await handleResponse(response)
        case .serverRequest(let requestID, let method, let scope):
            connection?.send(CodexClientLine.declineServerRequest(requestID: requestID, message: activityCheck.policy.declinedServerRequestMessage))
            if case .declineAndStop(let forbiddenActivity) = activityCheck.verdict(onServerRequestMethod: method, scope: scope) {
                stop(becauseOf: forbiddenActivity)
            }
        case .notification(let notification, let scope):
            await handleNotification(notification, scope: scope)
        }
    }

    private func handleResponse(_ response: CodexResponse) async {
        guard var routingConnection = connection else { return }
        let routing = routingConnection.route(response)
        connection = routingConnection
        switch routing {
        case .initializeAnswered(.success(let initializeResult)):
            codexHome = initializeResult.codexHome
            startThread()
        case .initializeAnswered(.failure(let failure)):
            stopProcess(decidingOutcome: .failed(reason: .couldNotStart(detail: "\(failure.summary): \(failure.privateDetail)")))
        case .answer(to: .threadStart, let outcome):
            handleThreadStartAnswer(outcome)
        case .answer(to: .turnStart, .success(let resultLine)):
            do {
                codexTurnID = try CodexResponse.decodeResult(CodexTurnStartResult.self, fromResultLine: resultLine).turn.id
            } catch {
                stopProcess(decidingOutcome: .failed(reason: .agentReportedError(message: "Couldn't read Codex's answer to starting the turn")))
            }
        case .answer(to: .turnStart, .failure(let error)):
            stopProcess(decidingOutcome: .failed(reason: .agentReportedError(message: error.message)))
        case .answer(to: .turnInterrupt, _):
            break
        case .unknownRequest:
            Self.logger.error("Codex answered a request job \(self.jobID.shortID.rawValue, privacy: .public) never sent")
        }
    }

    private func startThread() {
        guard let jobRecordAtStart else { return }
        let jobThreadConfiguration = CodexJobThreadConfiguration(
            jobFolderPath: jobFolderPath,
            developerInstructions: CodexJobLaunch.developerInstructions(for: jobRecordAtStart),
            // An empty choice leaves the model to Codex's own default.
            model: jobRecordAtStart.modelIdentifier.isEmpty ? nil : jobRecordAtStart.modelIdentifier
        )
        connection?.sendRequest(.threadStart) { requestID in
            CodexClientLine.jobThreadStartRequest(requestID: requestID, jobThreadConfiguration: jobThreadConfiguration)
        }
    }

    // Checks the thread Codex started, then sends the turn.
    private func handleThreadStartAnswer(_ outcome: CodexResponse.Outcome) {
        let threadStartResult: CodexJobThreadStartResult
        switch outcome {
        case .success(let resultLine):
            do {
                threadStartResult = try CodexResponse.decodeResult(CodexJobThreadStartResult.self, fromResultLine: resultLine)
            } catch {
                stopProcess(decidingOutcome: .failed(reason: .couldNotStart(detail: "Couldn't read the thread Codex started, so the job wasn't sent to it")))
                return
            }
        case .failure(let error):
            stopProcess(decidingOutcome: .failed(reason: .couldNotStart(detail: "Codex couldn't start the job's thread: \(error.message)")))
            return
        }
        if let threadStartProblem = CodexJobLaunch.threadStartProblem(threadStartResult, codexHome: codexHome, jobFolderPath: jobFolderPath) {
            stopProcess(decidingOutcome: .failed(reason: .couldNotStart(detail: "\(threadStartProblem), so the job wasn't sent to it")))
            return
        }
        codexThreadID = threadStartResult.thread.id
        activityCheck.threadStarted(codexThreadID: threadStartResult.thread.id)
        guard let jobRecordAtStart, let turn else { return }
        let jobTurnConfiguration = CodexJobTurnConfiguration(
            codexThreadID: threadStartResult.thread.id,
            jobFolderPath: jobFolderPath,
            text: CodexJobLaunch.turnText(of: turn, jobRecord: jobRecordAtStart)
        )
        connection?.sendRequest(.turnStart) { requestID in
            CodexClientLine.jobTurnStartRequest(requestID: requestID, jobTurnConfiguration: jobTurnConfiguration)
        }
    }

    private func handleNotification(_ notification: CodexServerNotification, scope: CodexMessageScope) async {
        if let forbiddenActivity = activityCheck.forbiddenActivity(in: notification, scope: scope) {
            stop(becauseOf: forbiddenActivity)
            return
        }
        switch notification {
        case .threadSettingsUpdated:
            // It passed the check above.
            passingSettingsUpdateCount += 1
        case .itemLifecycle(_, let item, let isStarting):
            guard isActing(item.type) == false || passingSettingsUpdateCount > 0 else {
                stop(becauseOf: Self.actedBeforeSettingsWereChecked(scope: scope))
                return
            }
            if isStarting, let activityLine = CodexJobTurnResults.activityLine(forStartedItem: item, jobFolderPath: jobFolderPath) {
                updatesContinuation.yield(.activityChanged(activityLine))
            }
        case .itemActivity(_, let itemType):
            guard isActing(itemType) == false || passingSettingsUpdateCount > 0 else {
                stop(becauseOf: Self.actedBeforeSettingsWereChecked(scope: scope))
                return
            }
        case .turnPlanUpdated(let planUpdate):
            let planSteps = CodexJobTurnResults.planSteps(from: planUpdate)
            await updateRecord { jobRecord in jobRecord.planSteps = planSteps }
        case .threadTokenUsageUpdated(let tokenUsageUpdate):
            latestTokenUsage = tokenUsageUpdate.tokenUsage
        case .turnCompleted(let completedTurn):
            await handleTurnCompleted(completedTurn, scope: scope)
        case .error(let errorNotification):
            // The message can quote the job, so it is private. A final error is followed
            // by `turn/completed` with status failed, which ends the turn.
            Self.logger.error("Codex reported an error in job \(self.jobID.shortID.rawValue, privacy: .public) (will retry: \(errorNotification.willRetry, privacy: .public)): \(errorNotification.error.message, privacy: .private)")
        case .agentMessageDelta, .unreadableItemNotification, .unreadableNotification, .hookActivity,
             .turnDiffUpdated, .rateLimitsUpdated, .unknown:
            break
        }
    }

    // Items that change something: a command, or files written through the patch tool.
    private func isActing(_ itemType: CodexThreadItemType) -> Bool {
        switch itemType {
        case .commandExecution, .fileChange:
            return true
        case .userMessage, .agentMessage, .reasoning, .contextCompaction, .other:
            return false
        }
    }

    private static func actedBeforeSettingsWereChecked(scope: CodexMessageScope) -> CodexForbiddenActivity {
        CodexForbiddenActivity(
            description: "Codex started work before reporting the job's sandbox settings, so the job was stopped to be safe",
            scope: scope
        )
    }

    // Keeps the turn's usage and final message, decides its outcome and closes stdin,
    // which ends app-server. The turn counts as completed before the record is saved,
    // so a quit during the save can't turn a finished, paid-for turn into an
    // interruption; a save that fails still fails it.
    private func handleTurnCompleted(_ completedTurn: CodexTurn, scope: CodexMessageScope) async {
        if let forbiddenItemType = activityCheck.firstForbiddenItemType(in: completedTurn) {
            stop(becauseOf: CodexForbiddenActivity(
                description: "Codex's turn held a \(forbiddenItemType) item, which OpenClicky doesn't allow, so the job was stopped",
                scope: scope
            ))
            return
        }
        // One thread, one turn: Codex reports the thread's settings exactly once
        // (measured). None means the sandbox was never checked; more means the settings
        // changed during the turn, even if each report passed.
        guard passingSettingsUpdateCount == 1 else {
            stop(becauseOf: CodexForbiddenActivity(
                description: passingSettingsUpdateCount == 0
                    ? "Codex didn't report the job's sandbox settings, so OpenClicky couldn't check them and stopped the job"
                    : "Codex reported the job's sandbox settings more than once, so the job was stopped to be safe",
                scope: scope
            ))
            return
        }
        let finalMessage: JobFinalMessage?
        let turnOutcome: JobOutcome
        switch completedTurn.status {
        case .completed:
            do {
                finalMessage = try CodexJobTurnResults.finalMessage(in: completedTurn.items)
                turnOutcome = finalMessage == nil
                    ? .failed(reason: .agentReportedError(message: "Codex finished the turn without its final message"))
                    : .completed
            } catch {
                finalMessage = nil
                turnOutcome = .failed(reason: .agentReportedError(message: "The agent's final message didn't match the schema: \(error)"))
            }
        case .failed:
            finalMessage = nil
            turnOutcome = .failed(reason: .agentReportedError(message: completedTurn.error?.message ?? "Codex ended the turn with an error"))
        case .interrupted:
            // A cancel or quit interrupted it (the lifecycle and the decided outcome say
            // which); otherwise Codex stopped on its own.
            finalMessage = nil
            turnOutcome = .failed(reason: .agentReportedError(message: "Codex stopped the turn"))
        case .inProgress, .unrecognized:
            finalMessage = nil
            turnOutcome = .failed(reason: .agentReportedError(message: "Codex ended the turn in an unexpected state"))
        }
        hasTurnCompleted = true
        let turnUsage = latestTokenUsage.map(CodexJobTurnResults.usage(from:))
        hasRecordedTurnUsage = true
        let answeredTurn = turn
        await updateRecord { jobRecord in
            if let turnUsage {
                jobRecord.usage = jobRecord.usage?.adding(turnUsage) ?? turnUsage
            }
            if let finalMessage {
                jobRecord.latestFinalMessage = finalMessage
                if let answeredTurn {
                    jobRecord.recordAnsweredTurn(answeredTurn, finalMessage: finalMessage)
                }
                jobRecord.unansweredTurn = nil
            }
        }
        decideTurnOutcome(turnOutcome)
        connection?.process.closeStandardInput()
    }

    // A turn stopped before it completed (cancel, Force stop, quit, a forbidden item)
    // still used tokens: they go on the record when the process exits.
    private func recordTurnUsageIfNotYetRecorded() async {
        guard !hasRecordedTurnUsage, let latestTokenUsage else { return }
        hasRecordedTurnUsage = true
        let turnUsage = CodexJobTurnResults.usage(from: latestTokenUsage)
        await updateRecord { jobRecord in
            jobRecord.usage = jobRecord.usage?.adding(turnUsage) ?? turnUsage
        }
    }

    // MARK: - Stopping

    // Something the job's lockdown doesn't allow: the turn fails and the process, with
    // its thread and commands, is shut down.
    private func stop(becauseOf forbiddenActivity: CodexForbiddenActivity) {
        Self.logger.error("Job \(self.jobID.shortID.rawValue, privacy: .public): \(forbiddenActivity.description, privacy: .public)")
        stopProcess(decidingOutcome: .failed(reason: .forbiddenAgentActivity(description: forbiddenActivity.description)))
    }

    func stopProcess(decidingOutcome turnOutcome: JobOutcome) {
        decideTurnOutcome(turnOutcome)
        stopProcess()
    }

    // Interrupts the turn if one is running, then shuts app-server down; the exit then
    // finishes the turn, and nothing the process prints until then counts.
    private func stopProcess() {
        guard let connection, !isProcessBeingStopped else { return }
        isProcessBeingStopped = true
        if let codexThreadID, let codexTurnID, !hasTurnCompleted, !hasSentInterrupt {
            hasSentInterrupt = true
            self.connection?.sendRequest(.turnInterrupt) { requestID in
                CodexClientLine.turnInterruptRequest(requestID: requestID, threadID: codexThreadID, codexTurnID: codexTurnID)
            }
        }
        connection.process.shutDown()
    }

    // A failed write means app-server's stdin is gone; ending it (its commands' groups
    // first) turns that into the exit path.
    private func handleWriteFailure(_ writeError: any Error) {
        Self.logger.error("Writing to job \(self.jobID.shortID.rawValue, privacy: .public)'s Codex failed: \(writeError.localizedDescription, privacy: .private)")
        connection?.process.terminate()
    }

    // MARK: - Finishing

    func releaseSessionAndFinishTurn(defaultOutcome: JobOutcome) async {
        await recordKeeper.releaseSessionAndFinishTurn(with: decidedTurnOutcome ?? defaultOutcome)
    }

    func finishTurn(with turnOutcome: JobOutcome) async {
        await recordKeeper.finishTurn(with: turnOutcome)
    }
}

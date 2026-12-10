import Foundation
import os

// What a running job tells the app, in order. The stream ends when the turn's process
// has exited and the record holds the turn's outcome.
public enum JobSessionUpdate: Sendable, Equatable {
    // The record after a change: lifecycle state, plan, usage or final message.
    case recordChanged(JobRecord)
    // One line about what the agent is doing now.
    case activityChanged(String)
    // Stream-only, like the activity line: not kept in the record, so the app shows it
    // for this turn and it is gone after a relaunch.
    // Tools the job asked for that this CLI doesn't have (it drops unknown names
    // silently); the job runs without them.
    case requestedToolsUnavailable(toolNames: [String])
}

// Misuse of a session, as opposed to a job failing (which the record reports).
public enum ClaudeJobSessionError: Error, Hashable, Sendable, CustomStringConvertible {
    case alreadyRun
    case notAClaudeCodeJob(JobID)
    // The queued job has no `pendingTurn` to run.
    case noPendingTurn(JobID)
    // No pending request has this id (already answered, or never asked).
    case unknownApprovalRequest(requestID: String)
    case store(JobStoreError)

    public var description: String {
        switch self {
        case .alreadyRun:
            return "This job session has already run its turn"
        case .notAClaudeCodeJob(let jobID):
            return "Job \(jobID.shortID) isn't a Claude Code job"
        case .noPendingTurn(let jobID):
            return "Job \(jobID.shortID) has no turn waiting to run"
        case .unknownApprovalRequest(let requestID):
            return "The job isn't waiting on approval request \(requestID)"
        case .store(let storeError):
            return storeError.description
        }
    }
}

// Runs one turn of a background job on the user's Claude Code CLI: the record's
// `pendingTurn`, the brief in a new session or a follow-up in the existing one. One
// process per turn: it is spawned for the turn and exits once the turn's `result` has
// arrived, so a job that isn't working has no process. Every state change goes through
// `JobStore`:
//
//   run(): slotGranted → starting → claimSession → spawn → recordSessionProcess →
//          sessionStarted (running) → events… → result → stdin closed → exit →
//          releaseSession → turnFinished
//
// Calling `run()` is the slot grant: the app's job center calls it once a running-job
// slot is free, on a queued job. Under `askEachTime`, approvals put the job in awaitingApproval
// until the app calls `answerApproval`; under `denyAndCarryOn` and `searchWithoutAsking`
// the CLI has no approval surface and refuses them itself (WebSearch, pre-allowed under
// `searchWithoutAsking`, never asks), and a request that arrives anyway is denied at once.
// Either way, what the turn was refused goes on the record (`latestTurnRefusals`). Cancel denies what is pending and interrupts the turn, then waits
// for the turn's own terminal `result` (closing stdin would only let the turn finish).
// Nothing here is timed: if the CLI ignores the interrupt, the user's Force stop ends
// its process group. Only quitting the app (`stopForAppQuit`) escalates on its own.
//
// Sessions: a turn resumes `JobRecord.establishedClaudeSessionID` when there is one;
// otherwise it starts a new session under a fresh id, which the record keeps only once
// the model has answered (its first `assistant` event after a verified init). A resume
// that finds the conversation gone clears it, so the next turn starts afresh. The turn
// stays the record's `unansweredTurn` until that first answer, so a turn the CLI never
// got is sent again after the next Resume.
//
// Fail closed: nothing the session does (a tool call, its result, an approval request,
// a finished turn) is accepted before `system/init` has shown the locked-down session
// that was asked for: the permission mode, the tools, the session id and the folder.
public actor ClaudeJobSession {
    public struct Configuration: Sendable {
        public var executableURL: URL
        // The environment the CLI was found with (`AgentExecutableResolution.found`). Only
        // PATH, HOME, USER and LANG are passed on (`ClaudeJobLaunchArguments`).
        public var resolvedEnvironment: [String: String]
        // Where a turn of a job with connectors finds their current definitions and reads
        // their secrets as it starts.
        public var connectorLookup: any JobConnectorLookup
        public var connectorSecretReader: any JobConnectorSecretReading

        public init(executableURL: URL, resolvedEnvironment: [String: String], connectorLookup: any JobConnectorLookup, connectorSecretReader: any JobConnectorSecretReading) {
            self.executableURL = executableURL
            self.resolvedEnvironment = resolvedEnvironment
            self.connectorLookup = connectorLookup
            self.connectorSecretReader = connectorSecretReader
        }
    }

    // The message a pending approval is denied with when the user cancels the job.
    static let cancelledApprovalDenialMessage = "The user cancelled this job."
    // The message a pending approval is denied with when OpenClicky quits.
    static let quittingApprovalDenialMessage = "OpenClicky is quitting; the job will continue later."
    // The message a request is denied with under the levels without an approval surface
    // (`denyAndCarryOn`, `searchWithoutAsking`); like the CLI's own denial, it tells the
    // agent to carry on without it.
    static let autonomousApprovalDenialMessage = "OpenClicky denies anything that needs approval in this job. It was not done; don't retry it, and carry on with the parts of the job that don't need it."
    // The answer to a request for a tool of an MCP server the job wasn't given.
    static let unattachedConnectorToolDenialMessage = "This tool isn't one of the job's connectors."
    // The reply to a control request jobs don't model, `elicitation` from a connector
    // included (FINDINGS M2 §23: the server sees it as cancelled and the turn goes on).
    // Never `initialize` or `mcp_status` either: their answers echo server configuration.
    static let unsupportedControlRequestMessage = "OpenClicky doesn't support this request in background jobs."
    // A session runs exactly one process, so its events never need telling apart from a
    // predecessor's.
    private static let processGeneration = 1

    public nonisolated let updates: AsyncStream<JobSessionUpdate>
    private let updatesContinuation: AsyncStream<JobSessionUpdate>.Continuation

    private let jobID: JobID
    private let store: JobStore
    private let configuration: Configuration

    private var hasRun = false
    // Set from the spawn until the process exits; the turn's message is sent right after
    // the spawn, so a process here has its turn.
    private var agentProcess: AgentProcess?
    // What `system/init` must report, known once the launch is prepared.
    private var expectedSessionStart: ExpectedSessionStart?
    // Whether `system/init` has shown the session asked for. Until then the session may
    // not act (see `ClaudeJobStreamEvent.showsTheSessionActing`).
    private var isLockdownVerified = false
    // The new session's id until the record has saved it as established, on the model's
    // first answer. Nil when resuming.
    private var newSessionIDAwaitingFirstAnswer: String?
    // Whether the model's first answer this turn has been recorded (`recordFirstAnswer`).
    private var hasRecordedFirstAnswer = false
    // The job's autonomy snapshot, read with the record when the turn starts. Until then
    // no process exists, so no request can arrive.
    private var autonomyLevel = JobAutonomyLevel.askEachTime
    // The connectors this turn starts (the record's, less those removed or switched off),
    // known once the launch is prepared: what init may list, and how the card names a
    // connector's tool.
    private var turnConnectors: [JobTurnConnector] = []
    // The approvals waiting on the user, kept to echo their input in an allow.
    private var pendingApprovalRequestsByID: [String: JobApprovalRequest] = [:]
    // The turn's outcome once it is known (its `result`, a lockdown violation, a record
    // that couldn't be saved, a quit); applied after the process has exited.
    private var decidedTurnOutcome: JobOutcome?
    // Set once the turn's `result` has arrived (stdin is then closed: nothing more can
    // be sent), or the process is being ended for a failure (its output no longer counts).
    private var hasTurnResultArrived = false
    private var isProcessBeingStopped = false
    private var hasSentInterrupt = false
    private var isQuitRequested = false
    // Why the last unreadable output line couldn't be decoded, for the failure detail if
    // the turn then ends without a result.
    private var lastOutputDecodingFailure: String?
    private var progressTracker = ClaudeJobProgressTracker(planSteps: [])

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "ClaudeJobSession")

    // `updates` has a single consumer.
    public init(jobID: JobID, store: JobStore, configuration: Configuration) {
        self.jobID = jobID
        self.store = store
        self.configuration = configuration
        (updates, updatesContinuation) = AsyncStream.makeStream(of: JobSessionUpdate.self)
    }

    // Runs the record's pending turn to its end: returns once the process has exited and
    // the record holds the outcome. Throws only for misuse (a job that isn't a queued
    // Claude job with a turn waiting, run twice); a job that fails is reported through
    // its record.
    public func run() async throws(ClaudeJobSessionError) {
        guard !hasRun else { throw .alreadyRun }
        hasRun = true
        defer { updatesContinuation.finish() }

        guard let queuedJobRecord = await store.record(for: jobID) else {
            throw .store(.unknownJob(jobID))
        }
        guard queuedJobRecord.agentKind == .claudeCode else {
            throw .notAClaudeCodeJob(jobID)
        }
        // A cancel that landed before `run()` read the record finished the queued job;
        // there is nothing to run, and the caller did nothing wrong.
        guard queuedJobRecord.lifecycleState != .finished(outcome: .cancelled) else { return }
        guard queuedJobRecord.pendingTurn != nil else {
            throw .noPendingTurn(jobID)
        }
        // A quit that landed before the slot grant (before `run()`, or while the record
        // was read) leaves the job queued with its turn, untouched, for the next launch.
        guard !isQuitRequested else { return }
        let startingJobRecord: JobRecord
        do {
            // Also moves the pending turn to `unansweredTurn`: it is this session's now.
            startingJobRecord = try await store.applyLifecycleEvent(.slotGranted, to: jobID, at: .now)
            publish(startingJobRecord)
        } catch {
            // A cancel landed while the record was read, finishing the queued job.
            if case .illegalTransition(.illegalTransition(from: .finished(outcome: .cancelled), event: .slotGranted)) = error {
                return
            }
            guard case .saveFailed(_, let detail) = error else { throw .store(error) }
            await finishTurn(with: .failed(reason: .recordSaveFailed(detail: detail)))
            return
        }
        // The turn the slot grant took off the queue, not the one read above: a follow-up
        // queued while the record was read was added to it, and must be what's sent. The
        // grant always moves a pending turn here (`JobRecord.setLifecycleState`), and the
        // job was queued with one, so this can only fail if that rule is broken.
        guard let turn = startingJobRecord.unansweredTurn else {
            await finishTurn(with: .failed(reason: .couldNotStart(detail: "No turn was waiting when the job started")))
            return
        }
        progressTracker = ClaudeJobProgressTracker(planSteps: startingJobRecord.planSteps)
        autonomyLevel = startingJobRecord.autonomyLevel

        guard let launch = await prepareLaunch(of: startingJobRecord, turn: turn) else { return }
        turnConnectors = launch.turnConnectors
        do {
            try await store.claimSession(for: jobID)
        } catch {
            await finishTurn(with: .failed(reason: Self.failureReason(forStoreError: error)))
            return
        }
        // A quit or a cancel may have landed while the claim was being saved. Nothing
        // suspends from this check to the spawn, so a later one finds the process.
        let isCancelling: Bool
        if case .cancelling? = await store.record(for: jobID)?.lifecycleState {
            isCancelling = true
        } else {
            isCancelling = false
        }
        guard !isQuitRequested else {
            await releaseSessionAndFinishTurn(defaultOutcome: .interrupted(reason: .appStoppedWhileAgentWasWorking))
            return
        }
        guard !isCancelling else {
            await releaseSessionAndFinishTurn(defaultOutcome: .cancelled)
            return
        }

        let launchedProcess: AgentProcess
        do {
            launchedProcess = try AgentProcess.launch(
                executableURL: configuration.executableURL,
                arguments: launch.arguments,
                environment: launch.environment,
                workingDirectoryURL: launch.workspace.folderURL,
                generation: Self.processGeneration,
                extraInput: launch.mcpConfigurationData.map { mcpConfigurationData in
                    AgentProcess.ExtraInput(childFileDescriptor: ClaudeJobMCPConfiguration.configurationFileDescriptor, contents: mcpConfigurationData)
                },
                // A connector's server can outlive the CLI's normal exit (FINDINGS M2 §21),
                // so after every turn that started one whatever is left in the group is ended.
                endsProcessGroupOnExit: launch.mcpConfigurationData != nil
            )
        } catch {
            await releaseSessionAndFinishTurn(defaultOutcome: .failed(reason: .couldNotStart(detail: String(describing: error))))
            return
        }
        agentProcess = launchedProcess
        expectedSessionStart = launch.expectedSessionStart
        if case .startNewSession(let newSessionID) = launch.expectedSessionStart.sessionChoice {
            newSessionIDAwaitingFirstAnswer = newSessionID
        }
        send(ClaudeStreamInputLine.userMessage(for: AgentTurnInput(userText: launch.turnText, images: [])))
        await recordSessionProcess(launchedProcess)
        await markSessionStarted()

        for await processEvent in launchedProcess.events {
            switch processEvent {
            case .standardOutputLine(let line):
                await handleOutputLine(line)
            case .exited(let exitReport):
                agentProcess = nil
                pendingApprovalRequestsByID = [:]
                removeConnectorLogs(of: launch)
                await releaseSessionAndFinishTurn(defaultOutcome: .failed(reason: .processExitedUnexpectedly(detail: unexpectedExitDetail(exitReport))))
            }
        }
    }

    // The user's answer to a pending approval. Cancel cancels the whole job: Claude has no
    // answer that refuses and stops the turn at once.
    public func answerApproval(requestID: String, decision: JobApprovalDecision) async throws(ClaudeJobSessionError) {
        guard let approvalRequest = pendingApprovalRequestsByID[requestID] else {
            throw .unknownApprovalRequest(requestID: requestID)
        }
        let answerLine: String
        switch decision {
        case .allowOnce:
            answerLine = ClaudeJobControlResponseLine.allow(requestID: requestID, toolInput: approvalRequest.toolInput)
        case .deny(let message):
            answerLine = ClaudeJobControlResponseLine.deny(requestID: requestID, message: message)
        case .cancel:
            try await cancel()
            return
        }
        guard try await applyLifecycleEventFailingJobIfUnsaved(.approvalAnswered(requestID: requestID)) else { return }
        pendingApprovalRequestsByID[requestID] = nil
        send(answerLine)
    }

    // Stops the job: pending approvals are denied, then the turn is interrupted. The job
    // finishes as cancelled when the turn's `result` (or the process's exit) arrives. A
    // job that hasn't started yet is cancelled at once.
    public func cancel() async throws(ClaudeJobSessionError) {
        let cancellingJobRecord: JobRecord
        do {
            cancellingJobRecord = try await store.applyLifecycleEvent(.cancelRequested, to: jobID, at: .now)
        } catch {
            guard case .saveFailed(_, let detail) = error else { throw .store(error) }
            await failBecauseRecordCouldNotBeSaved(detail: detail)
            return
        }
        publish(cancellingJobRecord)
        guard case .cancelling(let pendingApprovalRequestIDs, _) = cancellingJobRecord.lifecycleState else { return }
        denyPendingApprovals(withIDs: pendingApprovalRequestIDs, message: Self.cancelledApprovalDenialMessage)
        // Before the spawn there is nothing to interrupt: `run()` sees the cancel and
        // spawns nothing, or `markSessionStarted` sees it and interrupts. Once spawned,
        // the interrupt works at any point, even sent before `system/init`: the CLI
        // acknowledges it, reports init, then ends the turn with no tool use (FINDINGS
        // §12). So a session not yet established needs no harsher stop.
        interruptTurn()
    }

    // The user's Force stop while cancelling: ends the CLI's process group. Pressing it
    // again signals the group again.
    public func forceStop() async throws(ClaudeJobSessionError) {
        if case .cancelling(_, forceStopRequested: true)? = await store.record(for: jobID)?.lifecycleState {
            // Already requested: the group is signalled again below.
        } else {
            // The lifecycle refuses Force stop outside cancelling, and says why.
            guard try await applyLifecycleEventFailingJobIfUnsaved(.forceStopRequested) else { return }
        }
        agentProcess?.terminate()
    }

    // OpenClicky is quitting: the turn ends as interrupted (resumable later). Pending
    // approvals are denied, the turn is interrupted, and the process is shut down with
    // `AgentProcess.shutDown()`'s bounded escalation (stdin closed, then SIGTERM, then
    // SIGKILL), so a CLI that ignores all of it can't hold up the quit. A session still
    // starting spawns nothing, and one whose `run()` hasn't begun leaves the job queued
    // with its turn. Await `run()` to know the process is gone and the record holds the
    // outcome.
    public func stopForAppQuit() {
        isQuitRequested = true
        decideTurnOutcome(.interrupted(reason: .appStoppedWhileAgentWasWorking))
        denyPendingApprovals(withIDs: pendingApprovalRequestsByID.keys.sorted(), message: Self.quittingApprovalDenialMessage)
        interruptTurn()
        agentProcess?.shutDown()
    }

    // MARK: - Launch

    // What `system/init` must report for the session to be the one asked for.
    private struct ExpectedSessionStart {
        let sessionChoice: ClaudeJobSessionChoice
        // The job folder with links resolved, as the CLI reports its cwd.
        let workingDirectoryPath: String
    }

    private struct Launch {
        let workspace: JobWorkspace
        let arguments: [String]
        let environment: [String: String]
        let turnText: String
        let expectedSessionStart: ExpectedSessionStart
        // The connectors this turn starts, and their `--mcp-config`, secrets included, for
        // fd 3; nil when the turn starts none.
        let turnConnectors: [JobTurnConnector]
        let mcpConfigurationData: Data?
    }

    // Everything the spawn needs, checked. Fails the job (and returns nil) when the job
    // folder is gone or unsafe (`JobStore.workspace(for:)` also refuses one holding the
    // store), or the environment lacks what the CLI needs.
    private func prepareLaunch(of startingJobRecord: JobRecord, turn: JobTurn) async -> Launch? {
        let workspace: JobWorkspace
        do {
            workspace = try await store.workspace(for: jobID)
        } catch {
            await finishTurn(with: .failed(reason: .couldNotStart(detail: error.description)))
            return nil
        }
        guard workspace.isFolderPresent else {
            await finishTurn(with: .failed(reason: .workspaceFolderMissing(path: workspace.folderURL.path)))
            return nil
        }
        // Each connector is looked up again: one removed or switched off in Settings is left
        // out of this turn and the card says so; with none left the turn runs as a plain
        // job (`--safe-mode`, no MCP configuration).
        var turnConnectors: [JobTurnConnector] = []
        if !startingJobRecord.attachedConnectors.isEmpty {
            // The record's decoding refuses this too; checked again before anything is read.
            guard startingJobRecord.autonomyLevel.canHaveConnectors else {
                await finishTurn(with: .failed(reason: .couldNotStart(detail: "Connectors only work in jobs that ask before each step")))
                return nil
            }
            var leftOutNotices: [JobConnectorTurnNotice] = []
            for attachedConnector in startingJobRecord.attachedConnectors {
                if let currentDefinition = await configuration.connectorLookup.currentDefinition(of: attachedConnector.id), currentDefinition.id == attachedConnector.id,
                   let turnDefinition = Self.turnDefinition(of: currentDefinition, requestedMacAppGroups: startingJobRecord.requestedMacAppGroups) {
                    turnConnectors.append(JobTurnConnector(attachment: attachedConnector, definition: turnDefinition))
                } else {
                    Self.logger.notice("Job \(self.jobID.shortID.rawValue, privacy: .public) runs this turn without a connector that was removed or switched off")
                    leftOutNotices.append(.leftOut(connectorName: attachedConnector.displayName))
                }
            }
            if !leftOutNotices.isEmpty {
                let noticesToAdd = leftOutNotices
                await updateRecord { jobRecord in jobRecord.latestTurnConnectorNotices.append(contentsOf: noticesToAdd) }
            }
        }
        let environment: [String: String]
        do {
            environment = try ClaudeJobLaunchArguments.environment(inheritingFrom: configuration.resolvedEnvironment, workspace: workspace, hasConnectors: !turnConnectors.isEmpty)
        } catch {
            await finishTurn(with: .failed(reason: .couldNotStart(detail: error.description)))
            return nil
        }
        // Secrets are read now, for this turn only, and never kept anywhere but in the
        // configuration written to the CLI. A connector or secret that can't be used fails
        // the turn resumably: its card says what to fix in Settings, and Resume reads it
        // all again.
        var mcpConfigurationData: Data?
        if !turnConnectors.isEmpty {
            do throws(ClaudeJobMCPConfigurationError) {
                mcpConfigurationData = try await ClaudeJobMCPConfiguration.configurationData(for: turnConnectors, jobFolderPath: workspace.folderURL.path, secretReader: configuration.connectorSecretReader)
            } catch {
                await finishTurn(with: .failed(reason: .couldNotStart(detail: error.description)))
                return nil
            }
        }
        let sessionChoice = ClaudeJobSessionChoice.forNextTurn(of: startingJobRecord)
        return Launch(
            workspace: workspace,
            arguments: ClaudeJobLaunchArguments.arguments(for: startingJobRecord, sessionChoice: sessionChoice, turnConnectors: turnConnectors.map(\.attachment)),
            environment: environment,
            turnText: ClaudeJobLaunchArguments.turnText(for: turn, of: startingJobRecord, sessionChoice: sessionChoice),
            expectedSessionStart: ExpectedSessionStart(
                sessionChoice: sessionChoice,
                workingDirectoryPath: Self.comparablePath(of: workspace.folderURL)
            ),
            turnConnectors: turnConnectors,
            mcpConfigurationData: mcpConfigurationData
        )
    }

    // After a turn that started connectors: deletes what their servers wrote to stderr,
    // which the CLI keeps under the job folder's cache folder and could hold a token
    // (`ClaudeJobMCPLogCleanup`). Failures are logged; the turn's outcome stands, and
    // launch recovery and deleting the job clean up again.
    private func removeConnectorLogs(of launch: Launch) {
        guard launch.mcpConfigurationData != nil else { return }
        guard let homeFolderPath = launch.environment["HOME"] else {
            Self.logger.error("Removing the connector logs of job \(self.jobID.shortID.rawValue, privacy: .public) failed: the job had no HOME")
            return
        }
        ClaudeJobMCPLogCleanup.removeLogFoldersAndLog(ofJobFolderAt: launch.workspace.folderURL, homeFolderPath: homeFolderPath, jobID: jobID, expectsCacheFolder: true)
    }

    private static func comparablePath(of fileURL: URL) -> String {
        fileURL.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func failureReason(forStoreError storeError: JobStoreError) -> JobFailureReason {
        if case .saveFailed(_, let detail) = storeError {
            return .recordSaveFailed(detail: detail)
        }
        return .couldNotStart(detail: storeError.description)
    }

    // Saves the process so a crash from here on leaves it findable. A process that has
    // already exited needs no record; its exit event follows.
    private func recordSessionProcess(_ launchedProcess: AgentProcess) async {
        guard let processIdentity = SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: launchedProcess.processIdentifier) else { return }
        do {
            try await store.recordSessionProcess(processIdentity, for: jobID)
        } catch {
            await handleStoreFailure(error)
        }
    }

    private func markSessionStarted() async {
        do {
            publish(try await store.applyLifecycleEvent(.sessionStarted, to: jobID, at: .now))
        } catch {
            // Cancel landed after `run()` last looked: the job is already cancelling, and
            // `cancel()` may have run before there was a process to interrupt.
            if case .illegalTransition(.illegalTransition(from: .cancelling, event: .sessionStarted)) = error {
                interruptTurn()
                return
            }
            await handleStoreFailure(error)
        }
    }

    // MARK: - Events

    private func handleOutputLine(_ line: String) async {
        // A process being ended for a failure may still flush output; none of it counts.
        guard !isProcessBeingStopped else { return }
        let streamEvent: ClaudeJobStreamEvent
        do {
            streamEvent = try ClaudeJobStreamEvent.decode(line: line)
        } catch {
            handleUnreadableOutputLine(line, decodingError: error)
            return
        }
        guard isLockdownVerified || !streamEvent.showsTheSessionActing else {
            stopProcess(decidingOutcome: .failed(reason: .couldNotStart(detail: "Claude Code acted before reporting how its session started, so its lockdown couldn't be checked")))
            return
        }

        for progressChange in progressTracker.changes(for: streamEvent) {
            switch progressChange {
            case .activityChanged(let activityLine):
                updatesContinuation.yield(.activityChanged(activityLine))
            case .planChanged(let planSteps):
                await updateRecord { jobRecord in jobRecord.planSteps = planSteps }
            }
        }

        switch streamEvent {
        case .systemInitialization(let systemInitialization):
            await checkLockdown(systemInitialization)
        case .assistantMessage:
            await recordFirstAnswer()
        case .controlRequest(.canUseTool(let canUseToolRequest)):
            await requestApproval(canUseToolRequest)
        case .controlRequest(.unsupported(let requestID, let subtype)):
            Self.logger.error("Refusing Claude Code control request \(subtype, privacy: .public) in a job")
            send(ClaudeJobControlResponseLine.refuse(requestID: requestID, errorMessage: Self.unsupportedControlRequestMessage))
        case .controlResponse(let controlResponse):
            // Interrupt acknowledgements need no action; the turn's `result` follows.
            if case .failure(let message) = controlResponse.outcome {
                Self.logger.error("Claude Code rejected job control request \(controlResponse.requestID, privacy: .public): \(message, privacy: .private)")
            }
        case .result(let turnResult):
            await handleTurnResult(turnResult)
        case .toolResults, .unknown:
            break
        }
    }

    // A line that isn't a readable event is skipped, unless it is the one telling the
    // job how the session started (the lockdown can't be checked without it) or how the
    // turn ended (its outcome can't be known): either fails the job.
    private func handleUnreadableOutputLine(_ line: String, decodingError: any Error) {
        // Decoding errors can quote the line, which may hold the user's words.
        Self.logger.error("Unreadable Claude Code job output: \(String(describing: decodingError), privacy: .private)")
        let lineKind = ClaudeJobStreamLineKind.of(line: line)
        if lineKind?.isSystemInitialization == true {
            stopProcess(decidingOutcome: .failed(reason: .couldNotStart(detail: "Claude Code's report of how its session started couldn't be read, so its lockdown couldn't be checked: \(decodingError)")))
        } else if lineKind?.isTurnResult == true {
            decideTurnOutcome(.failed(reason: .agentReportedError(message: "Claude Code's turn result couldn't be read: \(decodingError)")))
            endTurnInput()
        } else {
            lastOutputDecodingFailure = String(describing: decodingError)
        }
    }

    // Fails closed when the session isn't the one asked for: a weaker permission mode or a
    // tool nobody vetted (managed settings can change both), another session, or another
    // folder; or anything the lockdown flags keep out: MCP servers other than the turn's
    // own connectors (`ClaudeJobConnectorInitializationCheck`; a connector of the turn that
    // didn't start only goes on the card), MCP resource tools, skills Claude Code
    // loaded itself (a loaded skill's `allowed-tools` pre-approves tools, FINDINGS M2 §20),
    // slash commands, or folders beyond the job's. Missing tools are only reported, since
    // the job can still work without them, except a pre-allowed one
    // (`ClaudeJobToolName.preAllowedTools(for:)`): the grant was vetted for the tool
    // `--tools` named, so a session without it isn't that session, and a routine run whose
    // search is gone would only report stale or made-up results.
    // Plugins aren't checked in plain jobs (connector jobs, which run without
    // `--safe-mode`, allow builtin ones only): admin-managed plugins load even under `--safe-mode` (see
    // the lockdown notes in AGENTS.md), and their path isn't "builtin", so refusing any that isn't built in would fail every job on a
    // managed Mac. What a plugin could add that matters here (MCP servers, skills, slash
    // commands) shows in the fields that are checked; the `plugins` field must still be
    // present, like every field the check reads (`ClaudeJobSystemInitialization`).
    // Every autonomy level expects the same mode, and each its own tool set, so none may
    // start weaker: a `denyAndCarryOn` session that reports a web tool, or a
    // `searchWithoutAsking` one that reports WebFetch, fails here. Init doesn't report how
    // approvals are answered, so both levels without an approval surface are also held at
    // run time: any approval request is denied unasked (`requestApproval`).
    private func checkLockdown(_ systemInitialization: ClaudeJobSystemInitialization) async {
        let expectedToolNames = ClaudeJobToolName.toolsExpectedAtInitialization(for: autonomyLevel).map(\.rawValue)
        let connectorCheck = ClaudeJobConnectorInitializationCheck(systemInitialization: systemInitialization, turnConnectors: turnConnectors)
        // Connector tools are allowed by server name; the resource tools are reported by the
        // connector check, so they aren't listed twice.
        let unexpectedToolNames = systemInitialization.toolNames.filter { toolName in
            !expectedToolNames.contains(toolName)
                && !ClaudeJobConnectorInitializationCheck.isAttachedConnectorTool(toolName, attachedConnectors: turnConnectors.map(\.attachment))
                && !ClaudeJobMCPConfiguration.resourceToolNames.contains(toolName)
        }
        let missingToolNames = expectedToolNames.filter { !systemInitialization.toolNames.contains($0) }
        if !missingToolNames.isEmpty {
            updatesContinuation.yield(.requestedToolsUnavailable(toolNames: missingToolNames))
        }
        var lockdownViolations: [String] = []
        if systemInitialization.permissionMode != ClaudeJobLaunchArguments.permissionMode {
            lockdownViolations.append("permission mode \(systemInitialization.permissionMode) instead of \(ClaudeJobLaunchArguments.permissionMode)")
        }
        if !unexpectedToolNames.isEmpty {
            lockdownViolations.append("tools that weren't asked for: \(unexpectedToolNames.joined(separator: ", "))")
        }
        lockdownViolations.append(contentsOf: connectorCheck.lockdownViolations)
        if !systemInitialization.skillNames.isEmpty {
            lockdownViolations.append("skills: \(systemInitialization.skillNames.joined(separator: ", "))")
        }
        if !systemInitialization.slashCommands.isEmpty {
            lockdownViolations.append("slash commands: \(systemInitialization.slashCommands.joined(separator: ", "))")
        }
        if !systemInitialization.additionalDirectories.isEmpty {
            lockdownViolations.append("folders beyond the job's: \(systemInitialization.additionalDirectories.joined(separator: ", "))")
        }
        let missingPreAllowedToolNames = ClaudeJobToolName.preAllowedTools(for: autonomyLevel).map(\.rawValue).filter(missingToolNames.contains)
        if !missingPreAllowedToolNames.isEmpty {
            lockdownViolations.append("without the tools allowed to run unasked: \(missingPreAllowedToolNames.joined(separator: ", "))")
        }
        if let expectedSessionStart {
            let expectedSessionID = expectedSessionStart.sessionChoice.sessionID
            if systemInitialization.sessionID != expectedSessionID {
                lockdownViolations.append("session \(systemInitialization.sessionID) instead of \(expectedSessionID)")
            }
            let reportedWorkingDirectoryPath = Self.comparablePath(of: URL(fileURLWithPath: systemInitialization.workingDirectoryPath, isDirectory: true))
            if reportedWorkingDirectoryPath != expectedSessionStart.workingDirectoryPath {
                lockdownViolations.append("working folder \(systemInitialization.workingDirectoryPath) instead of the job folder")
            }
        }
        guard lockdownViolations.isEmpty else {
            stopProcess(decidingOutcome: .failed(reason: .couldNotStart(detail: "Claude Code started the job with \(lockdownViolations.joined(separator: "; "))")))
            return
        }
        isLockdownVerified = true
        // The lockdown held, but a connector of the turn isn't there: it only has no tools,
        // so the turn goes on without it, and the card says which and why.
        let connectorsNotStarted = connectorCheck.connectorsNotStarted
        if !connectorsNotStarted.isEmpty {
            await updateRecord { jobRecord in jobRecord.latestTurnConnectorNotices.append(contentsOf: connectorsNotStarted) }
        }
    }

    // On the model's first answer, the turn has been received: it is no longer the
    // record's unanswered turn, and a new session is saved as the job's established one,
    // so the next turn resumes it. By the first `assistant` event the CLI has saved the
    // conversation (FINDINGS §11); an earlier event proves nothing, and one before a
    // verified init isn't trusted. A turn that ends before then (an interrupt at init, a
    // crash, a lost conversation) saves nothing: the next turn resends the unanswered
    // turn, in a new session with the brief unless one was already established.
    private func recordFirstAnswer() async {
        guard isLockdownVerified, !hasRecordedFirstAnswer else { return }
        hasRecordedFirstAnswer = true
        let newSessionID = newSessionIDAwaitingFirstAnswer
        newSessionIDAwaitingFirstAnswer = nil
        await updateRecord { jobRecord in
            jobRecord.unansweredTurn = nil
            if let newSessionID {
                jobRecord.establishedClaudeSessionID = newSessionID
            }
        }
    }

    private func requestApproval(_ canUseToolRequest: ClaudeJobCanUseToolRequest) async {
        let approvalRequest = canUseToolRequest.approvalRequest(turnConnectors: turnConnectors)
        // A tool of an MCP server the job doesn't have can't happen once init passed (it
        // would have listed the server); one asked for anyway is refused and ends the job.
        if ClaudeJobConnectorInitializationCheck.isMCPTool(approvalRequest.toolName),
           !ClaudeJobConnectorInitializationCheck.isAttachedConnectorTool(approvalRequest.toolName, attachedConnectors: turnConnectors.map(\.attachment)) {
            send(ClaudeJobControlResponseLine.deny(requestID: approvalRequest.requestID, message: Self.unattachedConnectorToolDenialMessage))
            stopProcess(decidingOutcome: .failed(reason: .couldNotStart(detail: "Claude Code asked to use \(approvalRequest.toolName), which isn't one of the job's connectors")))
            return
        }
        // Under `denyAndCarryOn` and `searchWithoutAsking` the CLI was started without an
        // approval surface, so no request should arrive (FINDINGS §13, §28). One that does
        // anyway is never asked: it is denied at once (fail closed) and kept as refused;
        // the turn's result lists it too and replaces the list.
        guard autonomyLevel == .askEachTime else {
            Self.logger.error("Claude Code asked for approval of \(approvalRequest.toolName, privacy: .public) in a job that denies requests; denying it")
            send(ClaudeJobControlResponseLine.deny(requestID: approvalRequest.requestID, message: Self.autonomousApprovalDenialMessage))
            let refusedAction = canUseToolRequest.refusedAction(turnConnectors: turnConnectors)
            await updateRecord { jobRecord in jobRecord.latestTurnRefusals.append(refusedAction) }
            return
        }
        // Quitting: nobody will answer, so deny at once rather than leave the CLI waiting.
        // The quit has usually closed stdin already; the failed write then ends the
        // process group (`handleWriteFailure`) without waiting out the shutdown's grace.
        guard !isQuitRequested else {
            send(ClaudeJobControlResponseLine.deny(requestID: approvalRequest.requestID, message: Self.quittingApprovalDenialMessage))
            return
        }
        do {
            publish(try await store.applyLifecycleEvent(.approvalRequested(approvalRequest), to: jobID, at: .now))
            pendingApprovalRequestsByID[approvalRequest.requestID] = approvalRequest
        } catch {
            // Being cancelled (or finished): nobody will answer, so deny now rather than
            // leave the CLI waiting.
            send(ClaudeJobControlResponseLine.deny(requestID: approvalRequest.requestID, message: Self.cancelledApprovalDenialMessage))
            if case .illegalTransition = error { return }
            await handleStoreFailure(error)
        }
    }

    // Keeps the turn's usage, refusals and final message, decides its outcome, and lets the process
    // exit (closing stdin after the result ends an idle CLI).
    private func handleTurnResult(_ turnResult: ClaudeJobTurnResult) async {
        // Every refusal of the turn, those denied above included (a denied request is
        // listed too, FINDINGS §3).
        let turnRefusals = JobTurnRefusals(refusedActions: turnResult.refusedToolUses.map { refusedToolUse in
            refusedToolUse.refusedAction(turnConnectors: turnConnectors)
        })
        let turnOutcome: JobOutcome
        let finalMessage: JobFinalMessage?
        // Claude Code no longer has the conversation this turn resumed (it removes old
        // sessions): forget it, so the next turn starts a new session with the brief.
        let isEstablishedConversationLost: Bool
        if case .resumeEstablishedSession? = expectedSessionStart?.sessionChoice {
            isEstablishedConversationLost = turnResult.reportsConversationNotFound
        } else {
            isEstablishedConversationLost = false
        }
        if isEstablishedConversationLost {
            finalMessage = nil
            turnOutcome = .failed(reason: .agentConversationNotFound)
        } else if turnResult.reportsSpendLimitReached {
            // What the turn did before the stop stays done, the last request's tool calls
            // included (FINDINGS §29).
            finalMessage = nil
            turnOutcome = .failed(reason: .reachedSpendLimit)
        } else if turnResult.turnResult.isError {
            finalMessage = nil
            let errorMessage = turnResult.turnResult.resultText
                ?? turnResult.turnResult.errorMessages.first
                ?? "Claude Code ended the turn with \(turnResult.turnResult.subtype)"
            turnOutcome = .failed(reason: .agentReportedError(message: errorMessage))
        } else {
            do {
                finalMessage = try turnResult.decodeFinalMessage()
                turnOutcome = finalMessage == nil
                    ? .failed(reason: .agentReportedError(message: "Claude Code finished the turn without its final message"))
                    : .completed
            } catch {
                finalMessage = nil
                turnOutcome = .failed(reason: .agentReportedError(message: "The agent's final message didn't match the schema: \(error)"))
            }
        }
        let turnUsage = turnResult.usageSinceLastResult
        await updateRecord { jobRecord in
            jobRecord.usage = Self.usage(jobRecord.usage, adding: turnUsage)
            jobRecord.latestTurnRefusals = turnRefusals
            if let finalMessage {
                jobRecord.latestFinalMessage = finalMessage
            }
            if isEstablishedConversationLost {
                jobRecord.establishedClaudeSessionID = nil
                // The plan stays on the card, but its task ids named the lost session's
                // tasks; the next session numbers its own from 1 again.
                jobRecord.planSteps = jobRecord.planSteps.map { planStep in
                    JobPlanStep(text: planStep.text, status: planStep.status, agentTaskID: nil)
                }
            }
        }
        decideTurnOutcome(turnOutcome)
        endTurnInput()
    }

    static func usage(_ earlierUsage: JobUsage?, adding turnUsage: JobUsage) -> JobUsage {
        guard let earlierUsage else { return turnUsage }
        let estimatedCostUSD: Decimal?
        if let earlierCostUSD = earlierUsage.estimatedCostUSD, let turnCostUSD = turnUsage.estimatedCostUSD {
            estimatedCostUSD = earlierCostUSD + turnCostUSD
        } else {
            estimatedCostUSD = earlierUsage.estimatedCostUSD ?? turnUsage.estimatedCostUSD
        }
        return JobUsage(
            inputTokens: earlierUsage.inputTokens + turnUsage.inputTokens,
            outputTokens: earlierUsage.outputTokens + turnUsage.outputTokens,
            cachedInputTokens: earlierUsage.cachedInputTokens + turnUsage.cachedInputTokens,
            estimatedCostUSD: estimatedCostUSD
        )
    }

    private func unexpectedExitDetail(_ exitReport: AgentProcessExitReport) -> String {
        guard let lastOutputDecodingFailure else { return exitReport.description }
        return "\(exitReport.description) (an output line couldn't be read: \(lastOutputDecodingFailure))"
    }

    // MARK: - Finishing

    // After the process has exited, or when the spawn never happened: frees the session
    // for the next turn, then records the outcome. The outcome decided during the turn
    // wins over `defaultOutcome`; a record that couldn't be saved wins over both.
    private func releaseSessionAndFinishTurn(defaultOutcome: JobOutcome) async {
        // Read before the release suspends: the turn is over, so a quit landing during
        // the release must not turn its outcome (a crash, say) into an interruption.
        var turnOutcome = decidedTurnOutcome ?? defaultOutcome
        do {
            try await store.releaseSession(for: jobID)
        } catch {
            if case .saveFailed(_, let detail) = error {
                turnOutcome = .failed(reason: .recordSaveFailed(detail: detail))
            } else {
                Self.logger.error("Releasing the session of job \(self.jobID.shortID.rawValue, privacy: .public) failed: \(error.description, privacy: .private)")
            }
        }
        await finishTurn(with: turnOutcome)
    }

    // The definition a turn starts: a user's connector as saved, the built-in Mac apps
    // connector narrowed to the groups the job asked for that are switched on now (nil,
    // left out like a switched-off connector, when none are).
    static func turnDefinition(of currentDefinition: JobConnector, requestedMacAppGroups: [MacToolGroup]) -> JobConnector? {
        guard MacAppsConnector.isReserved(currentDefinition.id) else { return currentDefinition }
        return MacAppsConnector.narrowed(currentDefinition, toRequestedGroups: requestedMacAppGroups)
    }

    private func finishTurn(with turnOutcome: JobOutcome) async {
        do {
            publish(try await store.applyLifecycleEvent(.turnFinished(turnOutcome), to: jobID, at: .now))
        } catch {
            // The outcome is kept in memory either way (that is what the card shows); a
            // record that couldn't be saved can only be reported.
            Self.logger.error("Recording the outcome of job \(self.jobID.shortID.rawValue, privacy: .public) failed: \(error.description, privacy: .private)")
            await publishRecordInMemory()
        }
    }

    // MARK: - Store

    // Applies a lifecycle event; returns false if the job is failing because the record
    // couldn't be saved. Other refusals are the caller's misuse and are thrown.
    private func applyLifecycleEventFailingJobIfUnsaved(_ event: JobLifecycleEvent) async throws(ClaudeJobSessionError) -> Bool {
        do {
            publish(try await store.applyLifecycleEvent(event, to: jobID, at: .now))
            return true
        } catch {
            guard case .saveFailed(_, let detail) = error else { throw .store(error) }
            await failBecauseRecordCouldNotBeSaved(detail: detail)
            return false
        }
    }

    private func updateRecord(_ change: @Sendable (inout JobRecord) -> Void) async {
        do {
            publish(try await store.update(jobID) { jobRecord in change(&jobRecord) })
        } catch {
            await handleStoreFailure(error)
        }
    }

    private func handleStoreFailure(_ storeError: JobStoreError) async {
        guard case .saveFailed(_, let detail) = storeError else {
            Self.logger.error("Job \(self.jobID.shortID.rawValue, privacy: .public) store change refused: \(storeError.description, privacy: .private)")
            return
        }
        await failBecauseRecordCouldNotBeSaved(detail: detail)
    }

    // A record that can't be saved can't be trusted to hold the session's real state, so
    // the job fails visibly and its process is stopped (plan revision 2, S11).
    private func failBecauseRecordCouldNotBeSaved(detail: String) async {
        stopProcess(decidingOutcome: .failed(reason: .recordSaveFailed(detail: detail)))
        await publishRecordInMemory()
    }

    // Decides the turn's outcome and ends the process group; the exit then finishes the
    // turn, and nothing the process prints until then counts.
    private func stopProcess(decidingOutcome turnOutcome: JobOutcome) {
        decideTurnOutcome(turnOutcome)
        isProcessBeingStopped = true
        agentProcess?.terminate()
    }

    // The first decided outcome wins: a result that arrived before a quit still counts.
    private func decideTurnOutcome(_ turnOutcome: JobOutcome) {
        if decidedTurnOutcome == nil {
            decidedTurnOutcome = turnOutcome
        }
    }

    private func publishRecordInMemory() async {
        guard let jobRecord = await store.record(for: jobID) else { return }
        publish(jobRecord)
    }

    private func publish(_ jobRecord: JobRecord) {
        updatesContinuation.yield(.recordChanged(jobRecord))
    }

    // MARK: - Writing to the CLI

    // Answers each pending approval with a deny, since an unanswered request leaves the
    // CLI waiting.
    private func denyPendingApprovals(withIDs pendingApprovalRequestIDs: [String], message: String) {
        for pendingApprovalRequestID in pendingApprovalRequestIDs {
            pendingApprovalRequestsByID[pendingApprovalRequestID] = nil
            send(ClaudeJobControlResponseLine.deny(requestID: pendingApprovalRequestID, message: message))
        }
    }

    // Sends the turn's interrupt, once, while there is a turn to interrupt: not before
    // the spawn, nor after the result (the turn is over and stdin closed), nor while the
    // process is being ended anyway.
    private func interruptTurn() {
        guard agentProcess != nil, !hasSentInterrupt, !hasTurnResultArrived, !isProcessBeingStopped else { return }
        hasSentInterrupt = true
        send(ClaudeStreamInputLine.controlRequest(requestID: "openclicky-job-interrupt-\(UUID().uuidString)", subtype: .interrupt))
    }

    // The turn is over: closing stdin lets the idle CLI exit.
    private func endTurnInput() {
        hasTurnResultArrived = true
        agentProcess?.closeStandardInput()
    }

    private func send(_ line: String) {
        guard let agentProcess else {
            Self.logger.error("Job \(self.jobID.shortID.rawValue, privacy: .public) has no process to write to")
            return
        }
        agentProcess.enqueueLineWrite(line) { [weak self] writeError in
            Task { await self?.handleWriteFailure(writeError) }
        }
    }

    // A failed write means the CLI's stdin is gone. Ending the process turns that into the
    // exit path, which fails the turn with the CLI's stderr (unless its result already
    // arrived).
    private func handleWriteFailure(_ writeError: any Error) {
        Self.logger.error("Writing to job \(self.jobID.shortID.rawValue, privacy: .public)'s Claude Code failed: \(writeError.localizedDescription, privacy: .private)")
        agentProcess?.terminate()
    }
}

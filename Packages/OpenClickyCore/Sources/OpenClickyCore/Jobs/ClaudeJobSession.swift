import Foundation
import os

// What a running job tells the app, in order. The stream ends when the turn's process
// has exited and the record holds the turn's outcome.
public enum JobSessionUpdate: Sendable, Equatable {
    // The record after a change: lifecycle state, plan, usage or final message.
    case recordChanged(JobRecord)
    // One line about what the agent is doing now.
    case activityChanged(String)
    // Tools the job asked for that this CLI doesn't have (it drops unknown names
    // silently); the job runs without them.
    case requestedToolsUnavailable(toolNames: [String])
    // Tool calls the CLI refused this turn: outside the job folder, or denied by the user.
    case toolUsesRefused([JobRefusedToolUse])
}

// Misuse of a session, as opposed to a job failing (which the record reports).
public enum ClaudeJobSessionError: Error, Hashable, Sendable, CustomStringConvertible {
    case alreadyRun
    case notAClaudeCodeJob(JobID)
    // No pending request has this id (already answered, or never asked).
    case unknownApprovalRequest(requestID: String)
    case store(JobStoreError)

    public var description: String {
        switch self {
        case .alreadyRun:
            return "This job session has already run its turn"
        case .notAClaudeCodeJob(let jobID):
            return "Job \(jobID.shortID) isn't a Claude Code job"
        case .unknownApprovalRequest(let requestID):
            return "The job isn't waiting on approval request \(requestID)"
        case .store(let storeError):
            return storeError.description
        }
    }
}

// Runs one turn of a background job on the user's Claude Code CLI: the brief in a new
// session, or a follow-up in the existing one. One process per turn: it is spawned for
// the turn and exits once the turn's `result` has arrived, so a job that isn't working
// has no process. Every state change goes through `JobStore`:
//
//   run(): slotGranted → starting → claimSession → spawn → recordSessionProcess →
//          sessionStarted (running) → events… → result → stdin closed → exit →
//          releaseSession → turnFinished
//
// Calling `run()` is the slot grant: the app's job center calls it once a running-job
// slot is free, on a queued job. Approvals put the job in needsYou until the app calls
// `answerApproval`. Cancel denies what is pending and interrupts the turn, then waits
// for the turn's own terminal `result` (closing stdin would only let the turn finish).
// Nothing here is timed: if the CLI ignores the interrupt, the user's Force stop ends
// its process group.
public actor ClaudeJobSession {
    public struct Configuration: Sendable {
        public var executableURL: URL
        // The environment the CLI was found with (`AgentExecutableResolution.found`). Only
        // PATH, HOME, USER and LANG are passed on (`ClaudeJobLaunchArguments`).
        public var resolvedEnvironment: [String: String]
        // The `JobStore`'s root folder. Checked before every spawn to be outside the job
        // folder, the only folder the job's CLI can write.
        public var jobStoreRootDirectoryURL: URL

        public init(executableURL: URL, resolvedEnvironment: [String: String], jobStoreRootDirectoryURL: URL) {
            self.executableURL = executableURL
            self.resolvedEnvironment = resolvedEnvironment
            self.jobStoreRootDirectoryURL = jobStoreRootDirectoryURL
        }
    }

    // The message a pending approval is denied with when the user cancels the job.
    static let cancelledApprovalDenialMessage = "The user cancelled this job."
    // The reply to a control request jobs don't model.
    static let unsupportedControlRequestMessage = "OpenClicky doesn't support this request in background jobs."
    // A session runs exactly one process, so its events never need telling apart from a
    // predecessor's.
    private static let processGeneration = 1

    public nonisolated let updates: AsyncStream<JobSessionUpdate>
    private let updatesContinuation: AsyncStream<JobSessionUpdate>.Continuation

    private let jobID: JobID
    private let turn: ClaudeJobTurn
    private let store: JobStore
    private let configuration: Configuration

    private var hasRun = false
    // Set from the spawn until the process exits; the turn's message is sent right after
    // the spawn, so a process here has its turn.
    private var agentProcess: AgentProcess?
    // The approvals waiting on the user, kept to echo their input in an allow.
    private var pendingApprovalRequestsByID: [String: JobApprovalRequest] = [:]
    // The turn's outcome once it is known (its `result`, a lockdown violation, a record
    // that couldn't be saved); applied after the process has exited.
    private var decidedTurnOutcome: JobOutcome?
    // Why the last unreadable output line couldn't be decoded, for the failure detail if
    // the turn then ends without a result.
    private var lastOutputDecodingFailure: String?
    private var progressTracker = ClaudeJobProgressTracker()

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "ClaudeJobSession")

    // `updates` has a single consumer.
    public init(jobID: JobID, turn: ClaudeJobTurn, store: JobStore, configuration: Configuration) {
        self.jobID = jobID
        self.turn = turn
        self.store = store
        self.configuration = configuration
        (updates, updatesContinuation) = AsyncStream.makeStream(of: JobSessionUpdate.self)
    }

    // Runs the turn to its end: returns once the process has exited and the record holds
    // the outcome. Throws only for misuse (a job that isn't queued, run twice); a job that
    // fails is reported through its record.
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
        do {
            publish(try await store.applyLifecycleEvent(.slotGranted, to: jobID, at: .now))
        } catch {
            guard case .saveFailed(_, let detail) = error else { throw .store(error) }
            await finishTurn(with: .failed(reason: .recordSaveFailed(detail: detail)))
            return
        }

        guard let launch = await prepareLaunch(of: queuedJobRecord) else { return }
        do {
            try await store.claimSession(for: jobID)
        } catch {
            await finishTurn(with: .failed(reason: Self.failureReason(forClaimError: error)))
            return
        }
        // Cancel may have landed while the claim was being saved.
        if case .cancelling? = await store.record(for: jobID)?.lifecycleState {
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
                generation: Self.processGeneration
            )
        } catch {
            await releaseSessionAndFinishTurn(defaultOutcome: .failed(reason: .couldNotStart(detail: String(describing: error))))
            return
        }
        agentProcess = launchedProcess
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
        for pendingApprovalRequestID in pendingApprovalRequestIDs {
            pendingApprovalRequestsByID[pendingApprovalRequestID] = nil
            send(ClaudeJobControlResponseLine.deny(requestID: pendingApprovalRequestID, message: Self.cancelledApprovalDenialMessage))
        }
        // Once the turn's outcome is known its process is already on its way out, with
        // nothing left to interrupt.
        if agentProcess != nil, decidedTurnOutcome == nil {
            send(ClaudeStreamInputLine.controlRequest(requestID: "openclicky-job-interrupt-\(UUID().uuidString)", subtype: .interrupt))
        }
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

    // MARK: - Launch

    private struct Launch {
        let workspace: JobWorkspace
        let arguments: [String]
        let environment: [String: String]
        let turnText: String
    }

    // Everything the spawn needs, checked. Fails the job (and returns nil) when the job
    // folder is gone or unsafe, or the environment lacks what the CLI needs.
    private func prepareLaunch(of jobRecord: JobRecord) async -> Launch? {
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
        // The invariant that keeps a job from editing its own record (see `JobRecord`).
        guard !Self.isItem(at: configuration.jobStoreRootDirectoryURL, insideFolder: workspace.folderURL) else {
            await finishTurn(with: .failed(reason: .couldNotStart(detail: "The jobs store folder is inside the job folder, where the agent could edit its own record")))
            return nil
        }
        let environment: [String: String]
        do {
            environment = try ClaudeJobLaunchArguments.environment(inheritingFrom: configuration.resolvedEnvironment, workspace: workspace)
        } catch {
            await finishTurn(with: .failed(reason: .couldNotStart(detail: error.description)))
            return nil
        }
        return Launch(
            workspace: workspace,
            arguments: ClaudeJobLaunchArguments.arguments(for: jobRecord, turn: turn),
            environment: environment,
            turnText: ClaudeJobLaunchArguments.turnText(for: turn, brief: jobRecord.brief)
        )
    }

    // Whether `itemURL` is `folderURL` or anywhere beneath it, after resolving links in
    // both, so a link can't hide one inside the other.
    static func isItem(at itemURL: URL, insideFolder folderURL: URL) -> Bool {
        let itemPathComponents = itemURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let folderPathComponents = folderURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return itemPathComponents.starts(with: folderPathComponents)
    }

    private static func failureReason(forClaimError claimError: JobStoreError) -> JobFailureReason {
        if case .saveFailed(_, let detail) = claimError {
            return .recordSaveFailed(detail: detail)
        }
        return .couldNotStart(detail: claimError.description)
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
            // Cancel landed while the process was being recorded: the job is already
            // cancelling, and the interrupt is on its way.
            if case .illegalTransition(.illegalTransition(from: .cancelling, event: .sessionStarted)) = error { return }
            await handleStoreFailure(error)
        }
    }

    // MARK: - Events

    private func handleOutputLine(_ line: String) async {
        let streamEvent: ClaudeJobStreamEvent
        do {
            streamEvent = try ClaudeJobStreamEvent.decode(line: line)
        } catch {
            // Decoding errors can quote the line, which may hold the user's words.
            Self.logger.error("Skipping unreadable Claude Code job output: \(String(describing: error), privacy: .private)")
            lastOutputDecodingFailure = String(describing: error)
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
            checkLockdown(systemInitialization)
        case .controlRequest(.canUseTool(let canUseToolRequest)):
            await requestApproval(canUseToolRequest.approvalRequest)
        case .controlRequest(.unsupported(let requestID, let subtype)):
            Self.logger.error("Refusing Claude Code control request \(subtype, privacy: .public) in a job")
            send(ClaudeJobControlResponseLine.refuse(requestID: requestID, errorMessage: Self.unsupportedControlRequestMessage))
        case .controlResponse(let controlResponse):
            // Interrupt acknowledgements need no action; the turn's `result` follows.
            if case .failure(let message) = controlResponse.outcome {
                Self.logger.error("Claude Code rejected job control request \(controlResponse.requestID, privacy: .public): \(message, privacy: .public)")
            }
        case .result(let turnResult):
            await handleTurnResult(turnResult)
        case .assistantMessage, .toolResults, .unknown:
            break
        }
    }

    // Fails closed when the session isn't the one asked for: a weaker permission mode or a
    // tool nobody vetted (managed settings can change both). Missing tools are only
    // reported, since the job can still work without them.
    private func checkLockdown(_ systemInitialization: ClaudeJobSystemInitialization) {
        let expectedToolNames = ClaudeJobLaunchArguments.requestedToolNames + [ClaudeJobLaunchArguments.structuredOutputToolName]
        let unexpectedToolNames = systemInitialization.toolNames.filter { !expectedToolNames.contains($0) }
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
        guard !lockdownViolations.isEmpty else { return }
        stopProcess(decidingOutcome: .failed(reason: .couldNotStart(detail: "Claude Code started the job with \(lockdownViolations.joined(separator: "; "))")))
    }

    private func requestApproval(_ approvalRequest: JobApprovalRequest) async {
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

    // Keeps the turn's usage and final message, decides its outcome, and lets the process
    // exit (closing stdin after the result ends an idle CLI).
    private func handleTurnResult(_ turnResult: ClaudeJobTurnResult) async {
        if !turnResult.refusedToolUses.isEmpty {
            updatesContinuation.yield(.toolUsesRefused(turnResult.refusedToolUses))
        }
        let turnOutcome: JobOutcome
        let finalMessage: JobFinalMessage?
        if turnResult.turnResult.isError {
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
            if let finalMessage {
                jobRecord.latestFinalMessage = finalMessage
            }
        }
        if decidedTurnOutcome == nil {
            decidedTurnOutcome = turnOutcome
        }
        agentProcess?.closeStandardInput()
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
    // wins over `defaultOutcome`.
    private func releaseSessionAndFinishTurn(defaultOutcome: JobOutcome) async {
        do {
            try await store.releaseSession(for: jobID)
        } catch {
            if case .saveFailed(_, let detail) = error {
                decidedTurnOutcome = .failed(reason: .recordSaveFailed(detail: detail))
            } else {
                Self.logger.error("Releasing the session of job \(self.jobID.shortID.rawValue, privacy: .public) failed: \(error.description, privacy: .public)")
            }
        }
        await finishTurn(with: decidedTurnOutcome ?? defaultOutcome)
    }

    private func finishTurn(with turnOutcome: JobOutcome) async {
        do {
            publish(try await store.applyLifecycleEvent(.turnFinished(turnOutcome), to: jobID, at: .now))
        } catch {
            // The outcome is kept in memory either way (that is what the card shows); a
            // record that couldn't be saved can only be reported.
            Self.logger.error("Recording the outcome of job \(self.jobID.shortID.rawValue, privacy: .public) failed: \(error.description, privacy: .public)")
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
            Self.logger.error("Job \(self.jobID.shortID.rawValue, privacy: .public) store change refused: \(storeError.description, privacy: .public)")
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
    // turn. The first decided outcome wins.
    private func stopProcess(decidingOutcome turnOutcome: JobOutcome) {
        if decidedTurnOutcome == nil {
            decidedTurnOutcome = turnOutcome
        }
        agentProcess?.terminate()
    }

    private func publishRecordInMemory() async {
        guard let jobRecord = await store.record(for: jobID) else { return }
        publish(jobRecord)
    }

    private func publish(_ jobRecord: JobRecord) {
        updatesContinuation.yield(.recordChanged(jobRecord))
    }

    // MARK: - Writing to the CLI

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
        Self.logger.error("Writing to job \(self.jobID.shortID.rawValue, privacy: .public)'s Claude Code failed: \(writeError.localizedDescription, privacy: .public)")
        agentProcess?.terminate()
    }
}

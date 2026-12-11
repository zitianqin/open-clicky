import Foundation
import os

// What every job session (`ClaudeJobSession`, `CodexJobSession`) does with its job's
// record, whichever agent runs the turn: reading the queued job, the slot grant, the job
// folder, the session claim with its process record and release, Force stop, finishing
// the turn, and publishing each change to the session's `updates`. The sessions reach
// the store only through it. Stateless apart from what it is made with; the turn state
// (the decided outcome, the process) is the session's, and `JobSessionRecording` holds
// what a session does with both.
struct JobSessionRecordKeeper: Sendable {
    // How the slot grant at the start of a turn went.
    enum SlotGrant: Sendable {
        // The turn may run: the record as granted, and the turn the grant took off the
        // queue (a follow-up queued while the record was read included).
        case granted(JobRecord, turn: JobTurn)
        // The job was cancelled before the grant, or the turn has already been finished
        // as failed; nothing more to do.
        case nothingToRun
    }

    let jobID: JobID
    let store: JobStore
    let updatesContinuation: AsyncStream<JobSessionUpdate>.Continuation

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "JobSessionRecordKeeper")

    // The queued job this session should run, or nil when a cancel landed before the
    // session read it (nothing to run, and the caller did nothing wrong). Throws for
    // misuse: an unknown job, another agent's job, or a queued job with no turn.
    func queuedRecordToRun(expectedAgentKind: AgentKind) async throws(JobSessionError) -> JobRecord? {
        guard let queuedJobRecord = await store.record(for: jobID) else {
            throw .store(.unknownJob(jobID))
        }
        guard queuedJobRecord.agentKind == expectedAgentKind else {
            throw .wrongAgentKind(jobID, expectedAgentKind: expectedAgentKind)
        }
        guard queuedJobRecord.lifecycleState != .finished(outcome: .cancelled) else { return nil }
        guard queuedJobRecord.pendingTurn != nil else {
            throw .noPendingTurn(jobID)
        }
        return queuedJobRecord
    }

    // The slot grant: the job starts, and its pending turn becomes `unansweredTurn`.
    func grantSlot() async throws(JobSessionError) -> SlotGrant {
        let startingJobRecord: JobRecord
        do {
            startingJobRecord = try await store.applyLifecycleEvent(.slotGranted, to: jobID, at: .now)
            publish(startingJobRecord)
        } catch {
            // A cancel landed while the record was read, finishing the queued job.
            if case .illegalTransition(.illegalTransition(from: .finished(outcome: .cancelled), event: .slotGranted)) = error {
                return .nothingToRun
            }
            guard case .saveFailed(_, let detail) = error else { throw .store(error) }
            await finishTurn(with: .failed(reason: .recordSaveFailed(detail: detail)))
            return .nothingToRun
        }
        // The turn the slot grant took off the queue, not the one read before: a follow-up
        // queued while the record was read was added to it, and must be what's sent. The
        // grant always moves a pending turn here (`JobRecord.setLifecycleState`), and the
        // job was queued with one, so this can only fail if that rule is broken.
        guard let turn = startingJobRecord.unansweredTurn else {
            await finishTurn(with: .failed(reason: .couldNotStart(detail: "No turn was waiting when the job started")))
            return .nothingToRun
        }
        return .granted(startingJobRecord, turn: turn)
    }

    // The job's folder, or why the turn can't run in it.
    func workspaceForTurn() async -> Result<JobWorkspace, JobSessionStartFailure> {
        let workspace: JobWorkspace
        do {
            workspace = try await store.workspace(for: jobID)
        } catch {
            return .failure(JobSessionStartFailure(reason: .couldNotStart(detail: error.description)))
        }
        guard workspace.isFolderPresent else {
            return .failure(JobSessionStartFailure(reason: .workspaceFolderMissing(path: workspace.folderURL.path)))
        }
        return .success(workspace)
    }

    func claimSession() async throws(JobStoreError) {
        try await store.claimSession(for: jobID)
    }

    // Asks for Force stop, unless it already was: pressing it again only signals again.
    func requestForceStop() async throws(JobStoreError) {
        if case .cancelling(_, forceStopRequested: true)? = await store.record(for: jobID)?.lifecycleState { return }
        // The lifecycle refuses Force stop outside cancelling, and says why.
        try await applyLifecycleEvent(.forceStopRequested)
    }

    // Whether the user cancelled the job since its turn started.
    func isCancelling() async -> Bool {
        if case .cancelling? = await store.record(for: jobID)?.lifecycleState {
            return true
        }
        return false
    }

    // Saves the spawned process so a crash from here on leaves it findable. A process
    // that has already exited needs no record; its exit event follows.
    func recordSessionProcess(_ launchedProcess: AgentProcess) async throws(JobStoreError) {
        guard let processIdentity = SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: launchedProcess.processIdentifier) else { return }
        try await store.recordSessionProcess(processIdentity, for: jobID)
    }

    // Applies a lifecycle event and publishes the record it leaves.
    @discardableResult
    func applyLifecycleEvent(_ event: JobLifecycleEvent) async throws(JobStoreError) -> JobRecord {
        let changedJobRecord = try await store.applyLifecycleEvent(event, to: jobID, at: .now)
        publish(changedJobRecord)
        return changedJobRecord
    }

    func update(_ change: @Sendable (inout JobRecord) -> Void) async throws(JobStoreError) {
        publish(try await store.update(jobID) { jobRecord in change(&jobRecord) })
    }

    // After the process has exited, or when the spawn never happened: frees the session
    // for the next turn, then records `turnOutcome`, unless the release couldn't be saved,
    // which fails the job instead.
    func releaseSessionAndFinishTurn(with turnOutcome: JobOutcome) async {
        var finalTurnOutcome = turnOutcome
        do {
            try await store.releaseSession(for: jobID)
        } catch {
            if case .saveFailed(_, let detail) = error {
                finalTurnOutcome = .failed(reason: .recordSaveFailed(detail: detail))
            } else {
                Self.logger.error("Releasing the session of job \(self.jobID.shortID.rawValue, privacy: .public) failed: \(error.description, privacy: .private)")
            }
        }
        await finishTurn(with: finalTurnOutcome)
    }

    func finishTurn(with turnOutcome: JobOutcome) async {
        do {
            publish(try await store.applyLifecycleEvent(.turnFinished(turnOutcome), to: jobID, at: .now))
        } catch {
            // The outcome is kept in memory either way (that is what the card shows); a
            // record that couldn't be saved can only be reported.
            Self.logger.error("Recording the outcome of job \(self.jobID.shortID.rawValue, privacy: .public) failed: \(error.description, privacy: .private)")
            await publishRecordInMemory()
        }
    }

    func publishRecordInMemory() async {
        guard let jobRecord = await store.record(for: jobID) else { return }
        publish(jobRecord)
    }

    func publish(_ jobRecord: JobRecord) {
        updatesContinuation.yield(.recordChanged(jobRecord))
    }

    static func failureReason(forStoreError storeError: JobStoreError) -> JobFailureReason {
        if case .saveFailed(_, let detail) = storeError {
            return .recordSaveFailed(detail: detail)
        }
        return .couldNotStart(detail: storeError.description)
    }

    func logRefusedChange(_ storeError: JobStoreError) {
        Self.logger.error("Job \(self.jobID.shortID.rawValue, privacy: .public) store change refused: \(storeError.description, privacy: .private)")
    }
}

// Why a turn failed before its process was spawned.
struct JobSessionStartFailure: Error, Sendable {
    let reason: JobFailureReason
}

// What both job sessions do with their record around their own turn state. Each session
// supplies the turn's outcome, how it stops its process and how it finishes the turn
// (Claude also drops its browser token); the rest is shared here.
protocol JobSessionRecording: Actor {
    var recordKeeper: JobSessionRecordKeeper { get }
    // The turn's outcome once it is known; the first decided wins.
    var decidedTurnOutcome: JobOutcome? { get set }
    var isQuitRequested: Bool { get }

    // Decides the outcome (if none is yet) and ends the process; its exit then finishes
    // the turn.
    func stopProcess(decidingOutcome turnOutcome: JobOutcome)
    // A cancel that landed between `run()`'s last look and the session starting: the
    // process exists now and must stop.
    func stopTurnCancelledBeforeSessionStarted()
    func finishTurn(with turnOutcome: JobOutcome) async
    // After the process has exited, or when the spawn never happened: the decided
    // outcome, else `defaultOutcome`.
    func releaseSessionAndFinishTurn(defaultOutcome: JobOutcome) async
}

extension JobSessionRecording {
    // The first decided outcome wins: a turn that finished before a quit still counts.
    func decideTurnOutcome(_ turnOutcome: JobOutcome) {
        if decidedTurnOutcome == nil {
            decidedTurnOutcome = turnOutcome
        }
    }

    // The job folder for this turn; nil once the turn has been finished as failed.
    func workspaceForTurn() async -> JobWorkspace? {
        switch await recordKeeper.workspaceForTurn() {
        case .success(let workspace):
            return workspace
        case .failure(let startFailure):
            await finishTurn(with: .failed(reason: startFailure.reason))
            return nil
        }
    }

    // Claims the session right before the spawn. False when the turn has been finished
    // instead: the claim refused, or a quit or a cancel that landed while it was saved.
    // Nothing may suspend from a true answer to the spawn, so a later quit or cancel
    // finds the process.
    func claimSessionForSpawn() async -> Bool {
        do {
            try await recordKeeper.claimSession()
        } catch {
            await finishTurn(with: .failed(reason: JobSessionRecordKeeper.failureReason(forStoreError: error)))
            return false
        }
        let isCancelling = await recordKeeper.isCancelling()
        guard !isQuitRequested else {
            await releaseSessionAndFinishTurn(defaultOutcome: .interrupted(reason: .appStoppedWhileAgentWasWorking))
            return false
        }
        guard !isCancelling else {
            await releaseSessionAndFinishTurn(defaultOutcome: .cancelled)
            return false
        }
        return true
    }

    // Saves the process so a crash from here on leaves it findable.
    func recordSessionProcess(_ launchedProcess: AgentProcess) async {
        do {
            try await recordKeeper.recordSessionProcess(launchedProcess)
        } catch {
            await handleStoreFailure(error)
        }
    }

    func markSessionStarted() async {
        do {
            try await recordKeeper.applyLifecycleEvent(.sessionStarted)
        } catch {
            // Cancel landed after `run()` last looked: the job is already cancelling, and
            // `cancel()` may have run before there was a process to stop.
            if case .illegalTransition(.illegalTransition(from: .cancelling, event: .sessionStarted)) = error {
                stopTurnCancelledBeforeSessionStarted()
                return
            }
            await handleStoreFailure(error)
        }
    }

    // Applies a lifecycle event; nil if the job is failing because the record couldn't
    // be saved. Other refusals are the caller's misuse and are thrown.
    @discardableResult
    func applyLifecycleEventFailingJobIfUnsaved(_ event: JobLifecycleEvent) async throws(JobSessionError) -> JobRecord? {
        do {
            return try await recordKeeper.applyLifecycleEvent(event)
        } catch {
            guard case .saveFailed(_, let detail) = error else { throw .store(error) }
            await failBecauseRecordCouldNotBeSaved(detail: detail)
            return nil
        }
    }

    // False if the job is failing because the record couldn't be saved.
    func requestForceStopFailingJobIfUnsaved() async throws(JobSessionError) -> Bool {
        do {
            try await recordKeeper.requestForceStop()
            return true
        } catch {
            guard case .saveFailed(_, let detail) = error else { throw .store(error) }
            await failBecauseRecordCouldNotBeSaved(detail: detail)
            return false
        }
    }

    func updateRecord(_ change: @Sendable (inout JobRecord) -> Void) async {
        do {
            try await recordKeeper.update(change)
        } catch {
            await handleStoreFailure(error)
        }
    }

    func handleStoreFailure(_ storeError: JobStoreError) async {
        guard case .saveFailed(_, let detail) = storeError else {
            recordKeeper.logRefusedChange(storeError)
            return
        }
        await failBecauseRecordCouldNotBeSaved(detail: detail)
    }

    // A record that can't be saved can't be trusted to hold the session's real state, so
    // the job fails visibly and its process is stopped (plan revision 2, S11).
    func failBecauseRecordCouldNotBeSaved(detail: String) async {
        stopProcess(decidingOutcome: .failed(reason: .recordSaveFailed(detail: detail)))
        await recordKeeper.publishRecordInMemory()
    }
}

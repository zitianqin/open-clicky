import Darwin
import Foundation
import os

// What `JobCenter` tells the app, for its cards and panel. One consumer.
public enum JobCenterEvent: Hashable, Sendable {
    case availabilityChanged(JobsAvailability)
    // The store's changes, in the order they were made (see `JobStore.changes`): the only
    // source of the records the app shows.
    case storeChanged(JobStoreChange)
    // Record folders that couldn't be read at launch; shown as error rows.
    case recordsFailedToLoad([JobRecordLoadFailure])
    // Stream-only notes from a running job (see `JobSessionUpdate`).
    case activityChanged(JobID, activityLine: String)
    case requestedToolsUnavailable(JobID, toolNames: [String])
    case toolUsesRefused(JobID, [JobRefusedToolUse])
}

// What became of a JOB directive.
public enum JobDirectiveOutcome: Hashable, Sendable {
    case started(JobID)
    case followUpQueued(JobID)
    case cancelRequested(JobID)
    case refused(JobDirectiveRefusal)
}

// The app's Claude Code can't run a job right now (not installed, signed out, too old).
// `detail` is the setup hint the job's card shows with Resume.
public struct JobAgentUnavailableError: Error, Hashable, Sendable {
    public let detail: String

    public init(detail: String) {
        self.detail = detail
    }
}

// A card or panel action that couldn't be carried out.
public enum JobCenterError: Error, Hashable, Sendable, CustomStringConvertible {
    case jobsUnavailable(JobsUnavailableReason)
    // Approvals and Force stop need the job's running session.
    case jobNotRunning(JobID)
    case store(JobStoreError)
    case session(ClaudeJobSessionError)

    public var description: String {
        switch self {
        case .jobsUnavailable(let reason):
            return reason.description
        case .jobNotRunning(let jobID):
            return "Job \(jobID.shortID) isn't running"
        case .store(let storeError):
            return storeError.description
        case .session(let sessionError):
            return sessionError.description
        }
    }
}

// Runs OpenClicky's background jobs: the one owner of the job store and of every job's
// session. The app wraps it in a thin published model for its cards and panel.
//
// - Launch (`start()`): lock the jobs folder (one OpenClicky at a time) → load records →
//   end processes an earlier launch left running → recover the records (working jobs
//   become interrupted) → queue the jobs still waiting. Every directive and action waits
//   for this to finish, so none ever sees a job as an earlier launch left it.
// - Slots: at most `JobRunQueue.maximumConcurrentlyRunningJobCount` jobs hold a slot,
//   first come first served. A job's slot covers resolving Claude Code and its session's
//   whole turn; when the turn's process has exited, the next waiting job starts.
// - Quit (`shutDown()`): every running session stops (interrupted, resumable), bounded
//   by `AgentProcess.shutDown()`'s escalation; waiting jobs stay queued for the next
//   launch.
// - Records: published only through the store's ordered `changes`.
public actor JobCenter {
    // Resolves the Claude Code to run a job with, each time a job starts, so installing,
    // signing in or updating needs no relaunch.
    public typealias ClaudeJobConfigurationResolver = @Sendable () async -> Result<ClaudeJobSession.Configuration, JobAgentUnavailableError>
    // Called with true when the first job takes a slot and false when the last frees
    // one: the app holds a power assertion (keeping the Mac from idle sleep) in between.
    // Runs on the center's executor, so the app hops to its main actor itself.
    public typealias AnyJobRunningChangeHandler = @Sendable (_ isAnyJobRunning: Bool) -> Void

    // Hidden, so the store's loader (which skips hidden items) never reads it as a record.
    static let jobsFolderLockFileName = ".openclicky-jobs.lock"

    public nonisolated let events: AsyncStream<JobCenterEvent>
    private let eventsContinuation: AsyncStream<JobCenterEvent>.Continuation

    let store: JobStore
    private let storeRootDirectoryURL: URL
    private let agentFolderURL: URL
    private let resolveClaudeJobConfiguration: ClaudeJobConfigurationResolver
    private let anyJobRunningChanged: AnyJobRunningChangeHandler
    private let leftoverProcessTerminator: JobLeftoverProcessTerminator

    private var availability: JobsAvailability = .unavailable(.notStartedYet)
    private var launchRecovery: Task<Void, Never>?
    private var isQuitting = false
    // Held open (with its lock) for the app's life; the kernel releases it on exit.
    private var jobsFolderLockFileDescriptor: Int32?
    private var runQueue: JobRunQueue
    // The jobs holding a slot, and how far each has got.
    private var activeJobRunsByJobID: [JobID: ActiveJobRun] = [:]
    // Each slot's work, from resolving Claude Code to the session's end; awaited at quit.
    private var jobRunTasksByJobID: [JobID: Task<Void, Never>] = [:]
    // Jobs queued again (a Resume or follow-up) while their previous run still holds its
    // slot (its turn is over, the session is winding down, or a cancel landed while
    // Claude Code was being looked up). They rejoin the queue when that run ends.
    private var jobIDsQueuedAgainWhileHoldingASlot: Set<JobID> = []
    private var lastReportedIsAnyJobRunning = false

    private enum ActiveJobRun {
        // Looking for Claude Code; no session yet. A cancel in this phase is recorded
        // here, so the session is never made.
        case resolvingAgent(isCancelled: Bool)
        case running(ClaudeJobSession)
    }

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "JobCenter")

    // `storeRootDirectoryURL` (Application Support) must stay outside every folder a
    // job's CLI may write (see `JobRecord`). `events` has a single consumer.
    public init(
        storeRootDirectoryURL: URL,
        agentFolderURL: URL,
        resolveClaudeJobConfiguration: @escaping ClaudeJobConfigurationResolver,
        anyJobRunningChanged: @escaping AnyJobRunningChangeHandler
    ) {
        self.init(
            storeRootDirectoryURL: storeRootDirectoryURL,
            agentFolderURL: agentFolderURL,
            maximumRunningJobCount: JobRunQueue.maximumConcurrentlyRunningJobCount,
            leftoverProcessTerminator: JobLeftoverProcessTerminator(),
            resolveClaudeJobConfiguration: resolveClaudeJobConfiguration,
            anyJobRunningChanged: anyJobRunningChanged
        )
    }

    init(
        storeRootDirectoryURL: URL,
        agentFolderURL: URL,
        maximumRunningJobCount: Int,
        leftoverProcessTerminator: JobLeftoverProcessTerminator,
        resolveClaudeJobConfiguration: @escaping ClaudeJobConfigurationResolver,
        anyJobRunningChanged: @escaping AnyJobRunningChangeHandler
    ) {
        self.storeRootDirectoryURL = storeRootDirectoryURL
        self.agentFolderURL = agentFolderURL
        self.leftoverProcessTerminator = leftoverProcessTerminator
        self.resolveClaudeJobConfiguration = resolveClaudeJobConfiguration
        self.anyJobRunningChanged = anyJobRunningChanged
        runQueue = JobRunQueue(maximumRunningJobCount: maximumRunningJobCount)
        store = JobStore(rootDirectoryURL: storeRootDirectoryURL, agentFolderURL: agentFolderURL)
        (events, eventsContinuation) = AsyncStream.makeStream(of: JobCenterEvent.self)
        // Forwards the store's changes from the first one, in order. Ends when the store
        // goes away.
        Task { [storeChanges = store.changes, eventsContinuation] in
            for await storeChange in storeChanges {
                eventsContinuation.yield(.storeChanged(storeChange))
            }
        }
    }

    deinit {
        if let jobsFolderLockFileDescriptor {
            close(jobsFolderLockFileDescriptor)
        }
        eventsContinuation.finish()
    }

    // MARK: Launch

    // Starts launch recovery and returns at once; everything else waits for it. Call
    // once, at launch.
    public func start() {
        guard launchRecovery == nil else { return }
        launchRecovery = Task { await recoverFromEarlierLaunch() }
    }

    private func recoverFromEarlierLaunch() async {
        switch Self.lockJobsFolder(storeRootDirectoryURL: storeRootDirectoryURL) {
        case .success(let lockFileDescriptor):
            jobsFolderLockFileDescriptor = lockFileDescriptor
        case .failure(let unavailableReason):
            // Another OpenClicky owns these jobs: touch nothing, signal nothing.
            Self.logger.error("Jobs are off: \(unavailableReason.description, privacy: .private)")
            setAvailability(.unavailable(unavailableReason))
            return
        }

        let loadFailures: [JobRecordLoadFailure]
        do {
            loadFailures = try await store.loadRecordsFromDisk()
        } catch {
            Self.logger.error("Jobs are off: \(error.description, privacy: .private)")
            setAvailability(.unavailable(.couldNotReadJobsFolder(path: storeRootDirectoryURL.path, detail: error.description)))
            return
        }
        if !loadFailures.isEmpty {
            Self.logger.error("\(loadFailures.count) job records couldn't be read")
            eventsContinuation.yield(.recordsFailedToLoad(loadFailures))
        }

        // Ended before the records are recovered: a leftover still on its session would
        // otherwise let a resumed job put a second process there.
        let leftoverProcesses = await store.leftoverProcessesFromEarlierLaunch()
        await withTaskGroup(of: Void.self) { leftoverEndings in
            for leftoverProcess in leftoverProcesses {
                leftoverEndings.addTask { [leftoverProcessTerminator] in
                    let ending = await leftoverProcessTerminator.endLeftoverProcess(leftoverProcess)
                    Self.logger.notice("Job \(leftoverProcess.jobID.shortID.rawValue, privacy: .public)'s leftover process: \(String(describing: ending), privacy: .public)")
                }
            }
        }
        // A record recovered in memory but not saved still shows as recovered (the store
        // published it); the next launch recovers it again from what is on disk.
        for saveFailure in await store.finishLaunchRecovery(at: .now) {
            Self.logger.error("Recovering a job record failed: \(saveFailure.description, privacy: .private)")
        }

        guard !isQuitting else { return }
        setAvailability(.available)
        let queuedJobIDs = JobRunQueue.queuedJobIDsInStartOrder(from: await store.recordsMostRecentFirst())
        for queuedJobID in queuedJobIDs {
            enqueue(queuedJobID)
        }
    }

    // Returns the open, locked lock file, or why jobs are off.
    private static func lockJobsFolder(storeRootDirectoryURL: URL) -> Result<Int32, JobsUnavailableReason> {
        let storeFolderPath = storeRootDirectoryURL.path
        do {
            try FileManager.default.createDirectory(at: storeRootDirectoryURL, withIntermediateDirectories: true)
        } catch {
            return .failure(.couldNotLockJobsFolder(path: storeFolderPath, detail: error.localizedDescription))
        }
        let lockFilePath = storeRootDirectoryURL.appending(path: jobsFolderLockFileName, directoryHint: .notDirectory).path
        // Close-on-exec: job CLIs must not inherit the lock and keep holding it.
        let ownerReadWritePermissions: mode_t = 0o600
        let lockFileDescriptor = open(lockFilePath, O_RDWR | O_CREAT | O_CLOEXEC, ownerReadWritePermissions)
        guard lockFileDescriptor >= 0 else {
            return .failure(.couldNotLockJobsFolder(path: storeFolderPath, detail: String(cString: strerror(errno))))
        }
        // Non-blocking: a held lock means another OpenClicky, which won't let go soon.
        guard flock(lockFileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            let lockErrorNumber = errno
            close(lockFileDescriptor)
            if lockErrorNumber == EWOULDBLOCK {
                return .failure(.jobsFolderInUseByAnotherOpenClicky(path: storeFolderPath))
            }
            return .failure(.couldNotLockJobsFolder(path: storeFolderPath, detail: String(cString: strerror(lockErrorNumber))))
        }
        return .success(lockFileDescriptor)
    }

    // Waits for launch recovery, then says whether jobs can be used.
    private func availabilityAfterLaunchRecovery() async -> JobsAvailability {
        guard let launchRecovery else { return .unavailable(.notStartedYet) }
        await launchRecovery.value
        return availability
    }

    private func requireJobsAvailable() async throws(JobCenterError) {
        if case .unavailable(let unavailableReason) = await availabilityAfterLaunchRecovery() {
            throw .jobsUnavailable(unavailableReason)
        }
    }

    private func setAvailability(_ newAvailability: JobsAvailability) {
        guard newAvailability != availability else { return }
        availability = newAvailability
        eventsContinuation.yield(.availabilityChanged(newAvailability))
    }

    // MARK: Chat

    // The fenced "your jobs" block for the next chat turn's context. Empty while jobs
    // are unavailable. Throws only if a job can't be encoded as JSON.
    public func makeRecallBlock() async throws -> JobRecallBlock {
        guard await availabilityAfterLaunchRecovery() == .available else {
            return try JobRecallBlock(jobRecordsMostRecentFirst: [])
        }
        return try JobRecallBlock(jobRecordsMostRecentFirst: await store.recordsMostRecentFirst())
    }

    // Carries out a chat reply's JOB directive. `chatAgentKind` is the agent the chat
    // turn ran on, and `modelIdentifier` the model a new job uses (the chat's saved
    // choice for Claude Code, empty for the CLI's default). A refusal is logged; the
    // caller speaks its `spokenLine`.
    public func handle(_ parsedDirective: Result<JobDirective, JobDirectiveRejection>, chatAgentKind: AgentKind, modelIdentifier: String) async -> JobDirectiveOutcome {
        let route = JobDirectiveRouting.route(
            parsedDirective,
            chatAgentKind: chatAgentKind,
            jobsAvailability: await availabilityAfterLaunchRecovery(),
            jobRecords: await store.recordsMostRecentFirst()
        )
        let outcome: JobDirectiveOutcome
        switch route {
        case .startNew(let title, let brief):
            outcome = await startNewJob(title: title, brief: brief, modelIdentifier: modelIdentifier)
        case .queueFollowUp(let jobID, let followUpText):
            outcome = await queueFollowUp(followUpText, to: jobID)
        case .cancel(let jobID):
            do {
                try await cancel(jobID)
                outcome = .cancelRequested(jobID)
            } catch {
                outcome = .refused(.couldNotChangeJob(jobID.shortID, detail: error.description))
            }
        case .refuse(let refusal):
            outcome = .refused(refusal)
        }
        if case .refused(let refusal) = outcome {
            Self.logger.error("Job directive refused: \(refusal.description, privacy: .private)")
        }
        return outcome
    }

    private func startNewJob(title: String, brief: String, modelIdentifier: String) async -> JobDirectiveOutcome {
        let jobID = await store.makeNewJobID()
        let workspace: JobWorkspace
        do {
            workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: title, inAgentFolder: agentFolderURL)
        } catch {
            return .refused(.couldNotStartJob(detail: error.description))
        }
        let newJobRecord = JobRecord(id: jobID, title: title, brief: brief, agentKind: .claudeCode, modelIdentifier: modelIdentifier, createdAt: .now)
        do {
            try await store.create(newJobRecord)
        } catch {
            // The job doesn't exist, so neither should its empty folder.
            do {
                try FileManager.default.removeItem(at: workspace.folderURL)
            } catch let removalError {
                Self.logger.error("Removing an unused job folder failed: \(removalError.localizedDescription, privacy: .private)")
            }
            return .refused(.couldNotStartJob(detail: error.description))
        }
        enqueue(jobID)
        return .started(jobID)
    }

    // Resumes the job if its turn is over, then queues the text as its next turn, in one
    // store change, so nothing can start the job in between. A job that was still
    // waiting is already in the queue (or holds a slot), so only a resumed one is queued.
    private func queueFollowUp(_ followUpText: String, to jobID: JobID) async -> JobDirectiveOutcome {
        var wasResumed = false
        do {
            try await store.update(jobID) { jobRecord throws(JobStoreError) in
                if case .finished = jobRecord.lifecycleState {
                    wasResumed = true
                    do throws(JobLifecycleTransitionError) {
                        try jobRecord.applyLifecycleEvent(.resumeRequested, at: .now)
                    } catch {
                        throw .illegalTransition(error)
                    }
                }
                try jobRecord.queueFollowUp(message: followUpText)
            }
        } catch {
            guard Self.isKeptInMemory(error) else {
                return .refused(.couldNotChangeJob(jobID.shortID, detail: error.description))
            }
        }
        if wasResumed {
            enqueue(jobID)
        }
        return .followUpQueued(jobID)
    }

    // MARK: Cards

    // Cancel from a card or by voice. A job still waiting leaves the queue at once; a
    // running one is interrupted by its session and finishes as cancelled.
    public func cancel(_ jobID: JobID) async throws(JobCenterError) {
        try await requireJobsAvailable()
        switch activeJobRunsByJobID[jobID] {
        case .running(let session):
            do {
                try await session.cancel()
            } catch {
                throw .session(error)
            }
            return
        case .resolvingAgent:
            // Recorded before any suspension, so the session is never made.
            activeJobRunsByJobID[jobID] = .resolvingAgent(isCancelled: true)
        case nil:
            runQueue.removeQueuedJob(jobID)
        }
        try await applyLifecycleEventKeepingUnsavedChanges(.cancelRequested, to: jobID)
    }

    public func answerApproval(of jobID: JobID, requestID: String, decision: JobApprovalDecision) async throws(JobCenterError) {
        let session = try runningSession(of: jobID)
        do {
            try await session.answerApproval(requestID: requestID, decision: decision)
        } catch {
            throw .session(error)
        }
    }

    public func forceStop(_ jobID: JobID) async throws(JobCenterError) {
        let session = try runningSession(of: jobID)
        do {
            try await session.forceStop()
        } catch {
            throw .session(error)
        }
    }

    // Resume from a card. A job interrupted while its agent was starting
    // (`requiresUserConfirmationBeforeResume`) must only be resumed after the card's
    // warning; voice never resumes one (`JobDirectiveRouting`).
    public func resume(_ jobID: JobID) async throws(JobCenterError) {
        try await requireJobsAvailable()
        try await applyLifecycleEventKeepingUnsavedChanges(.resumeRequested, to: jobID)
        enqueue(jobID)
    }

    public func setDismissed(_ isDismissed: Bool, for jobID: JobID) async throws(JobCenterError) {
        try await requireJobsAvailable()
        do {
            try await store.update(jobID) { jobRecord in
                jobRecord.isDismissed = isDismissed
            }
        } catch {
            guard Self.isKeptInMemory(error) else { throw .store(error) }
            Self.logger.error("Saving job \(jobID.shortID.rawValue, privacy: .public)'s dismissal failed: \(error.description, privacy: .private)")
        }
    }

    private func runningSession(of jobID: JobID) throws(JobCenterError) -> ClaudeJobSession {
        guard case .running(let session) = activeJobRunsByJobID[jobID] else {
            throw .jobNotRunning(jobID)
        }
        return session
    }

    // A change whose save failed is still made in memory and published (see `JobStore`),
    // and the job's next turn fails visibly when its own save fails, so it isn't an
    // error for the caller.
    private func applyLifecycleEventKeepingUnsavedChanges(_ event: JobLifecycleEvent, to jobID: JobID) async throws(JobCenterError) {
        do {
            try await store.applyLifecycleEvent(event, to: jobID, at: .now)
        } catch {
            guard Self.isKeptInMemory(error) else { throw .store(error) }
            Self.logger.error("Saving job \(jobID.shortID.rawValue, privacy: .public) failed: \(error.description, privacy: .private)")
        }
    }

    private static func isKeptInMemory(_ storeError: JobStoreError) -> Bool {
        if case .saveFailed = storeError {
            return true
        }
        return false
    }

    // MARK: Slots

    // For a job the store has just queued (created, resumed).
    private func enqueue(_ jobID: JobID) {
        // Quitting: the job stays queued in the store for the next launch.
        guard !isQuitting else { return }
        guard activeJobRunsByJobID[jobID] == nil else {
            jobIDsQueuedAgainWhileHoldingASlot.insert(jobID)
            return
        }
        startJobs(runQueue.enqueue(jobID))
    }

    private func startJobs(_ jobIDs: [JobID]) {
        for jobID in jobIDs {
            activeJobRunsByJobID[jobID] = .resolvingAgent(isCancelled: false)
            jobRunTasksByJobID[jobID] = Task { await runJob(jobID) }
        }
        reportWhetherAnyJobIsRunning()
    }

    // One slot's work: resolve Claude Code, run the job's session to its end, free the slot.
    private func runJob(_ jobID: JobID) async {
        let configurationResolution = await resolveClaudeJobConfiguration()
        guard case .resolvingAgent(isCancelled: false) = activeJobRunsByJobID[jobID], !isQuitting else {
            // Cancelled (the store has it) or quitting (it stays queued): nothing to run.
            finishJobRun(jobID)
            return
        }
        switch configurationResolution {
        case .failure(let agentUnavailableError):
            await failJobBecauseClaudeCodeIsUnavailable(jobID, detail: agentUnavailableError.detail)
        case .success(let configuration):
            let session = ClaudeJobSession(jobID: jobID, store: store, configuration: configuration)
            activeJobRunsByJobID[jobID] = .running(session)
            await withTaskGroup(of: Void.self) { sessionWork in
                sessionWork.addTask { [eventsContinuation] in
                    for await sessionUpdate in session.updates {
                        Self.forward(sessionUpdate, of: jobID, to: eventsContinuation)
                    }
                }
                sessionWork.addTask {
                    do throws(ClaudeJobSessionError) {
                        try await session.run()
                    } catch {
                        Self.logger.error("Job \(jobID.shortID.rawValue, privacy: .public)'s session refused to run: \(error.description, privacy: .private)")
                    }
                }
            }
        }
        finishJobRun(jobID)
    }

    // The job takes its slot and fails at once, with the setup hint and Resume.
    private func failJobBecauseClaudeCodeIsUnavailable(_ jobID: JobID, detail: String) async {
        for event in [JobLifecycleEvent.slotGranted, .turnFinished(.failed(reason: .couldNotStart(detail: detail)))] {
            do {
                try await store.applyLifecycleEvent(event, to: jobID, at: .now)
            } catch {
                Self.logger.error("Failing job \(jobID.shortID.rawValue, privacy: .public) for a missing Claude Code failed: \(error.description, privacy: .private)")
                guard Self.isKeptInMemory(error) else { return }
            }
        }
    }

    // Records come through the store's changes; the rest is passed on.
    private static func forward(_ sessionUpdate: JobSessionUpdate, of jobID: JobID, to eventsContinuation: AsyncStream<JobCenterEvent>.Continuation) {
        switch sessionUpdate {
        case .recordChanged:
            break
        case .activityChanged(let activityLine):
            eventsContinuation.yield(.activityChanged(jobID, activityLine: activityLine))
        case .requestedToolsUnavailable(let toolNames):
            eventsContinuation.yield(.requestedToolsUnavailable(jobID, toolNames: toolNames))
        case .toolUsesRefused(let refusedToolUses):
            eventsContinuation.yield(.toolUsesRefused(jobID, refusedToolUses))
        }
    }

    private func finishJobRun(_ jobID: JobID) {
        activeJobRunsByJobID[jobID] = nil
        jobRunTasksByJobID[jobID] = nil
        var jobIDsToStart = runQueue.runningJobFinished(jobID)
        if jobIDsQueuedAgainWhileHoldingASlot.remove(jobID) != nil, !isQuitting {
            jobIDsToStart += runQueue.enqueue(jobID)
        }
        startJobs(jobIDsToStart)
    }

    private func reportWhetherAnyJobIsRunning() {
        let isAnyJobRunning = !runQueue.runningJobIDs.isEmpty
        guard isAnyJobRunning != lastReportedIsAnyJobRunning else { return }
        lastReportedIsAnyJobRunning = isAnyJobRunning
        anyJobRunningChanged(isAnyJobRunning)
    }

    // MARK: Quit

    // Stops every running job as interrupted (resumable on the next launch) and returns
    // once their processes are gone, bounded by `AgentProcess.shutDown()`'s escalation.
    // A job still resolving Claude Code is waited for (the login-shell lookup has its own
    // timeout) and then not started. Waiting jobs stay queued.
    public func shutDown() async {
        isQuitting = true
        setAvailability(.unavailable(.quitting))
        // Leftovers from the earlier launch are being ended; that finishes first, and
        // starts nothing now.
        await launchRecovery?.value
        for queuedJobID in runQueue.queuedJobIDs {
            runQueue.removeQueuedJob(queuedJobID)
        }
        for activeJobRun in activeJobRunsByJobID.values {
            if case .running(let session) = activeJobRun {
                await session.stopForAppQuit()
            }
        }
        for jobRunTask in Array(jobRunTasksByJobID.values) {
            await jobRunTask.value
        }
    }
}

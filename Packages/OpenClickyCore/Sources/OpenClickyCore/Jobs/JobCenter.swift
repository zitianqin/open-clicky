import Darwin
import Foundation
import os

// What `JobCenter` tells the app, for its cards and panel, in one stream. Record changes
// and the center's own events keep the order they happened in (at launch the loaded
// records come before `.available`); a session's activity lines are forwarded from its own
// task, so the last one can arrive after the change that finished the job. One consumer.
public enum JobCenterEvent: Hashable, Sendable {
    case availabilityChanged(JobsAvailability)
    // The store's changes, in the order they were made (see `JobStore.publishChange`): the only
    // source of the records the app shows.
    case storeChanged(JobStoreChange)
    // Record folders that couldn't be read at launch; shown as error rows.
    case recordsFailedToLoad([JobRecordLoadFailure])
    // Stream-only notes from a running job (see `JobSessionUpdate`).
    case activityChanged(JobID, activityLine: String)
    case requestedToolsUnavailable(JobID, toolNames: [String])
    // The routines' changes, in the order they were made (see `RoutineStore.publishChange`),
    // including routines being turned off by a read or save failure.
    case routineStoreChanged(RoutineStoreChange)
}

// What became of a JOB directive.
public enum JobDirectiveOutcome: Hashable, Sendable {
    case started(JobID)
    case followUpQueued(JobID)
    case cancelRequested(JobID)
    // As saved: awaiting the user's Turn on, with no web (`RoutineChange.createFromChat`).
    case routineCreated(RoutineRecord)
    case routinePaused(RoutineRecord)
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
//   become interrupted) → queue the jobs still waiting. Every directive, the recall
//   block, Cancel, Resume and Dismiss wait for this to finish, so none ever sees a job as
//   an earlier launch left it. Approvals and Force stop need the job's running session,
//   and no session exists before recovery has finished.
// - Slots: at most `JobRunQueue.maximumConcurrentlyRunningJobCount` jobs hold a slot,
//   first come first served. A job's slot covers resolving Claude Code and its session's
//   whole turn; when the turn's process has exited, the next waiting job starts.
// - Quit (`shutDown()`): every running session stops (interrupted, resumable), bounded
//   by `AgentProcess.shutDown()`'s escalation; waiting jobs, and jobs still resolving
//   Claude Code, stay queued for the next launch.
// - Records: published only as the store's changes (`JobStore.ChangePublisher`), sent
//   straight into `events` from the store's actor, so they keep their order with
//   everything else the center sends.
public actor JobCenter {
    // Resolves the Claude Code to run a job with, each time a job starts, so installing,
    // signing in or updating needs no relaunch. Quit doesn't wait for it: a run still
    // resolving has spawned nothing, so its task is cancelled and dropped.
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
    // The app makes its routine changes here directly (`RoutineStore.apply(_:at:)`): the
    // store refuses them before launch recovery has loaded it and once routines are off.
    public let routineStore: RoutineStore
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
    // Which jobs hold a slot and which wait, including a job queued again behind its own
    // run. `activeJobRunsByJobID` has exactly the jobs in `runQueue.runningJobIDs`.
    private var runQueue: JobRunQueue
    // The run of each job holding a slot.
    private var activeJobRunsByJobID: [JobID: ActiveJobRun] = [:]
    private var lastReportedIsAnyJobRunning = false
    // Routines whose run is being started, claimed before the first suspension, so a call
    // made meanwhile can't pass the same re-check and start the occurrence twice.
    private var routineIDsWithRunBeingStarted: Set<RoutineID> = []
    // Tests only: suspends a routine run's start right before the routine is read again
    // and the job saved, so a test can change the routine in that window.
    private let suspendBeforeSavingRoutineRun: (@Sendable () async -> Void)?

    private struct ActiveJobRun {
        enum Phase {
            // Looking for Claude Code; no session yet. A cancel in this phase is recorded
            // here, so the session is never made.
            case resolvingAgent(isCancelled: Bool)
            case running(ClaudeJobSession)
        }

        var phase: Phase
        // The slot's work, from resolving Claude Code to the session's end.
        let task: Task<Void, Never>
    }

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "JobCenter")

    // `storeRootDirectoryURL` (Application Support) must stay outside every folder a
    // job's CLI may write (see `JobRecord`), and so must `skillsFolderURLs`, the skills
    // library's folders (bundled and the user's): a job folder holding any of them is
    // refused. `events` has a single consumer.
    public init(
        storeRootDirectoryURL: URL,
        agentFolderURL: URL,
        skillsFolderURLs: [URL],
        resolveClaudeJobConfiguration: @escaping ClaudeJobConfigurationResolver,
        anyJobRunningChanged: @escaping AnyJobRunningChangeHandler
    ) {
        self.init(
            storeRootDirectoryURL: storeRootDirectoryURL,
            agentFolderURL: agentFolderURL,
            skillsFolderURLs: skillsFolderURLs,
            maximumRunningJobCount: JobRunQueue.maximumConcurrentlyRunningJobCount,
            leftoverProcessTerminator: JobLeftoverProcessTerminator(),
            resolveClaudeJobConfiguration: resolveClaudeJobConfiguration,
            anyJobRunningChanged: anyJobRunningChanged
        )
    }

    init(
        storeRootDirectoryURL: URL,
        agentFolderURL: URL,
        skillsFolderURLs: [URL] = [],
        maximumRunningJobCount: Int,
        leftoverProcessTerminator: JobLeftoverProcessTerminator,
        resolveClaudeJobConfiguration: @escaping ClaudeJobConfigurationResolver,
        anyJobRunningChanged: @escaping AnyJobRunningChangeHandler,
        connectorLogsHomeFolderPath: String = NSHomeDirectory(),
        suspendBeforeSavingRoutineRun: (@Sendable () async -> Void)? = nil
    ) {
        self.suspendBeforeSavingRoutineRun = suspendBeforeSavingRoutineRun
        self.storeRootDirectoryURL = storeRootDirectoryURL
        self.agentFolderURL = agentFolderURL
        self.leftoverProcessTerminator = leftoverProcessTerminator
        self.resolveClaudeJobConfiguration = resolveClaudeJobConfiguration
        self.anyJobRunningChanged = anyJobRunningChanged
        runQueue = JobRunQueue(maximumRunningJobCount: maximumRunningJobCount)
        let (events, eventsContinuation) = AsyncStream.makeStream(of: JobCenterEvent.self)
        self.events = events
        self.eventsContinuation = eventsContinuation
        // Yielded on the store's actor before the change returns, so a change is in
        // `events` before anything the center sends after it.
        store = JobStore(rootDirectoryURL: storeRootDirectoryURL, agentFolderURL: agentFolderURL, skillsFolderURLs: skillsFolderURLs, connectorLogsHomeFolderPath: connectorLogsHomeFolderPath) { storeChange in
            eventsContinuation.yield(.storeChanged(storeChange))
        }
        routineStore = RoutineStore(rootDirectoryURL: storeRootDirectoryURL) { routineStoreChange in
            eventsContinuation.yield(.routineStoreChanged(routineStoreChange))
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
        await store.removeConnectorLogsOfJobsWithConnectors()

        // Under the jobs folder lock, like the records. Unreadable: routines are off and the
        // file is never written over; jobs carry on.
        do {
            try await routineStore.loadRoutinesFromDisk()
        } catch {
            Self.logger.error("Routines are off: \(error.description, privacy: .private)")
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
        let ownerReadWritePermissions: mode_t = 0o600
        // Close-on-exec: job CLIs must not inherit the lock and keep holding it.
        // No-follow: a link planted in the lock file's place can't make OpenClicky create
        // or lock a file elsewhere.
        let lockFileDescriptor = open(lockFilePath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, ownerReadWritePermissions)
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

    // The fenced "your jobs" block for the next chat turn's context, with what a job
    // started now may do (`newJobAutonomyLevel`, the level the turn's directive will
    // pass), and the routines. Empty while jobs are unavailable. Routines are left out
    // while they are off (the store has logged why), so none can be named for a pause.
    // Throws only if a job or routine can't be encoded as JSON.
    public func makeRecallBlock(newJobAutonomyLevel: JobAutonomyLevel) async throws -> JobRecallBlock {
        guard await availabilityAfterLaunchRecovery() == .available else {
            return .empty
        }
        let recalledRoutineRecords: [RoutineRecord]
        switch await routinesForDirectives() {
        case .success(let storedRoutineRecords):
            recalledRoutineRecords = storedRoutineRecords
        case .failure:
            recalledRoutineRecords = []
        }
        return try JobRecallBlock(jobRecordsMostRecentFirst: await store.recordsMostRecentFirst(), newJobAutonomyLevel: newJobAutonomyLevel, routineRecords: recalledRoutineRecords)
    }

    // Carries out a chat reply's JOB directive. `chatAgentKind` is the agent the chat
    // turn ran on, `modelIdentifier` the model a new job uses (the chat's saved choice
    // for Claude Code, empty for the CLI's default), `autonomyLevel` the setting a new
    // job is created with, `skillsForNewJob` the enabled skills a new job gets a copy
    // of and `connectorsForNewJob` the enabled connectors it gets (only if it asks before
    // each call, `JobConnector.attachable`); a follow-up keeps the job's own. `userWords`
    // is what the user said or typed in the turn, kept on a routine the directive creates
    // for review in Settings. A refusal is logged; the caller speaks its `spokenLine`.
    public func handle(
        _ parsedDirective: Result<JobDirective, JobDirectiveRejection>,
        chatAgentKind: AgentKind,
        modelIdentifier: String,
        autonomyLevel: JobAutonomyLevel,
        skillsForNewJob: [LibrarySkill],
        connectorsForNewJob: [JobConnector],
        userWords: String
    ) async -> JobDirectiveOutcome {
        let route = JobDirectiveRouting.route(
            parsedDirective,
            chatAgentKind: chatAgentKind,
            jobsAvailability: await availabilityAfterLaunchRecovery(),
            jobRecords: await store.recordsMostRecentFirst(),
            routineRecords: await routinesForDirectives()
        )
        let outcome: JobDirectiveOutcome
        switch route {
        case .startNew(let title, let brief, let requestedMacAppGroups):
            outcome = await startNewJob(jobID: await store.makeNewJobID(), title: title, brief: brief, modelIdentifier: modelIdentifier, autonomyLevel: autonomyLevel, skills: skillsForNewJob, connectors: connectorsForNewJob, requestedMacAppGroups: requestedMacAppGroups)
        case .queueFollowUp(let jobID, let followUpText):
            outcome = await queueFollowUp(followUpText, to: jobID)
        case .cancel(let jobID):
            do {
                try await cancel(jobID)
                outcome = .cancelRequested(jobID)
            } catch {
                outcome = .refused(.couldNotChangeJob(jobID.shortID, detail: error.description))
            }
        case .createRoutine(let title, let schedule, let brief):
            outcome = await createRoutineFromChat(title: title, schedule: schedule, brief: brief, userWords: userWords)
        case .pauseRoutine(let routineID):
            outcome = await pauseRoutineFromChat(routineID)
        case .refuse(let refusal):
            outcome = .refused(refusal)
        }
        if case .refused(let refusal) = outcome {
            Self.logger.error("Job directive refused: \(refusal.description, privacy: .private)")
        }
        return outcome
    }

    // `jobID` comes from `store.makeNewJobID()`. A routine run makes it first, so it can
    // re-check its routine with no suspension left before the job is created. A skill that
    // can't be copied refuses the job rather than starting it without the skill: the user
    // enabled it, and a job quietly missing it would do the work differently. The one
    // place jobs are created, so it holds the routine-only rule: a level only routines may
    // have (`JobAutonomyLevel.isRoutineOnly`) is refused for any other job, whatever the
    // caller passed.
    //
    // It also decides the built-in Mac apps connector (plan Revision 1 item 8): only a job
    // whose start directive asked for groups (`requestedMacAppGroups`) gets it, narrowed to
    // the asked groups that are switched on now (`MacAppsConnector.narrowed`), and keeps
    // only those; an asked group that's off is left out for good and logged. Routine runs never get it: a routine's brief
    // reruns unattended and its tag can't carry an apps field, and the levels routines
    // usually run at can't have connectors anyway. A job that doesn't get it keeps
    // `--safe-mode` and never starts the helper.
    private func startNewJob(jobID: JobID, title: String, brief: String, modelIdentifier: String, autonomyLevel: JobAutonomyLevel, skills: [LibrarySkill], connectors: [JobConnector], requestedMacAppGroups: [MacToolGroup] = [], routineRun: JobRoutineRun? = nil) async -> JobDirectiveOutcome {
        if autonomyLevel.isRoutineOnly, routineRun == nil {
            return .refused(.autonomyLevelOnlyForRoutines(autonomyLevel))
        }
        let connectors = connectorsWithMacAppsDecided(connectors, requestedMacAppGroups: routineRun == nil ? requestedMacAppGroups : [], jobShortID: jobID.shortID)
        // Only a job that asks before each call gets any. One that breaks a rule is left out
        // and logged rather than refusing the job: Settings refuses to save such a
        // connector, so only settings from before a rule (or edited by hand) get here.
        let (usableConnectors, leftOutConnectors) = JobConnector.usableForOneJob(JobConnector.attachable(connectors, toJobAt: autonomyLevel))
        for (_, problem) in leftOutConnectors {
            Self.logger.error("A new job was started without a connector that can't be used: \(problem.description, privacy: .private)")
        }
        let attachedConnectors = usableConnectors.map(\.attachment)
        let workspace: JobWorkspace
        do {
            workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: title, inAgentFolder: agentFolderURL)
        } catch {
            return .refused(.couldNotStartJob(detail: error.description))
        }
        let attachedSkills: [JobAttachedSkill]
        do {
            attachedSkills = try JobSkillSnapshot.copy(skills, into: workspace)
        } catch {
            removeUnusedWorkspace(workspace)
            return .refused(.couldNotStartJob(detail: error.description))
        }
        // The groups the job keeps are those it asked for that were switched on now (the
        // narrowed definition's), so a group switched on later never reaches it and the
        // recall block's `apps` is what it can really use.
        let grantedMacAppGroups = usableConnectors.first { MacAppsConnector.isReserved($0.id) }.map(MacAppsConnector.offeredGroups(of:)) ?? []
        let newJobRecord = JobRecord(id: jobID, title: title, brief: brief, agentKind: .claudeCode, modelIdentifier: modelIdentifier, autonomyLevel: autonomyLevel, createdAt: .now, routineRun: routineRun, attachedSkills: attachedSkills, attachedConnectors: attachedConnectors, requestedMacAppGroups: grantedMacAppGroups)
        do {
            try await store.create(newJobRecord)
        } catch {
            removeUnusedWorkspace(workspace)
            return .refused(.couldNotStartJob(detail: error.description))
        }
        enqueue(jobID)
        return .started(jobID)
    }

    // The stored routines for routing a directive, or why routines are off.
    private func routinesForDirectives() async -> Result<[RoutineRecord], RoutineStoreError> {
        do {
            return .success(try await routineStore.routinesToPlan())
        } catch {
            return .failure(error)
        }
    }

    // Saves the chat's routine awaiting Turn on, with no web (`RoutineChange.createFromChat`
    // fixes both). Starts no run: nothing runs until the user turns it on in Settings.
    private func createRoutineFromChat(title: String, schedule: RoutineSchedule, brief: String, userWords: String) async -> JobDirectiveOutcome {
        do {
            guard let createdRoutineRecord = try await routineStore.apply(.createFromChat(title: title, brief: brief, schedule: schedule, userWords: userWords), at: .now) else {
                return .refused(.couldNotCreateRoutine(detail: "The routine store returned no routine"))
            }
            return .routineCreated(createdRoutineRecord)
        } catch {
            return .refused(error.isFailureOfTheRoutinesFile ? .routinesOff(error) : .couldNotCreateRoutine(detail: error.description))
        }
    }

    // Pauses the routine by `RoutineRecord.pausedFromChat`, the rule routing used, read
    // again on the routine as it is now: routing read it a moment ago. Checked before the
    // save too, so a refused pause saves nothing, not even a new `updatedAt`.
    private func pauseRoutineFromChat(_ routineID: RoutineID) async -> JobDirectiveOutcome {
        do {
            if case .failure(let refusal) = try await routineStore.routineToRun(routineID).pausedFromChat() {
                return .refused(refusal)
            }
            var refusalWhenSaved: JobDirectiveRefusal?
            let savedRoutineRecord = try await routineStore.update(routineID, at: .now) { routineRecord in
                switch routineRecord.pausedFromChat() {
                case .success(let pausedRoutineRecord):
                    routineRecord = pausedRoutineRecord
                case .failure(let refusal):
                    refusalWhenSaved = refusal
                }
            }
            if let refusalWhenSaved {
                return .refused(refusalWhenSaved)
            }
            return .routinePaused(savedRoutineRecord)
        } catch .unknownRoutine {
            return .refused(.unknownRoutine(routineID.shortID))
        } catch {
            return .refused(error.isFailureOfTheRoutinesFile ? .routinesOff(error) : .couldNotPauseRoutine(routineID.shortID, detail: error.description))
        }
    }

    // `connectors` with the built-in Mac apps connector kept only when the job asked for
    // groups, and then cut down to those of them that are switched on. Every other
    // connector is passed through unchanged.
    private func connectorsWithMacAppsDecided(_ connectors: [JobConnector], requestedMacAppGroups: [MacToolGroup], jobShortID: JobShortID) -> [JobConnector] {
        let userConnectors = connectors.filter { !MacAppsConnector.isReserved($0.id) }
        guard !requestedMacAppGroups.isEmpty else { return userConnectors }
        guard let switchedOnDefinition = connectors.first(where: { MacAppsConnector.isReserved($0.id) }) else {
            Self.logger.notice("Job \(jobShortID.rawValue, privacy: .public) asked for Mac apps, but none are switched on in Settings")
            return userConnectors
        }
        let switchedOnGroups = Set(MacAppsConnector.offeredGroups(of: switchedOnDefinition))
        for requestedGroup in requestedMacAppGroups where !switchedOnGroups.contains(requestedGroup) {
            Self.logger.notice("Job \(jobShortID.rawValue, privacy: .public) asked for \(requestedGroup.rawValue, privacy: .public), which is switched off in Settings")
        }
        guard let narrowedDefinition = MacAppsConnector.narrowed(switchedOnDefinition, toRequestedGroups: requestedMacAppGroups) else {
            return userConnectors
        }
        return [narrowedDefinition] + userConnectors
    }

    // A job that was never created doesn't exist, so neither should its folder.
    private func removeUnusedWorkspace(_ workspace: JobWorkspace) {
        do {
            try FileManager.default.removeItem(at: workspace.folderURL)
        } catch {
            Self.logger.error("Removing an unused job folder failed: \(error.localizedDescription, privacy: .private)")
        }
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
        // Also drops it being queued again behind its own run, so it doesn't run again.
        runQueue.removeWaitingJob(jobID)
        switch activeJobRunsByJobID[jobID]?.phase {
        case .running(let session)?:
            do {
                try await session.cancel()
            } catch {
                throw .session(error)
            }
            return
        case .resolvingAgent?:
            // Recorded before any suspension, so the session is never made.
            activeJobRunsByJobID[jobID]?.phase = .resolvingAgent(isCancelled: true)
        case nil:
            break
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

    // The job's folder, checked by the store (a real folder or gone, never a link), for
    // Open folder and revealing output files.
    public func workspace(for jobID: JobID) async throws(JobCenterError) -> JobWorkspace {
        try await requireJobsAvailable()
        do {
            return try await store.workspace(for: jobID)
        } catch {
            throw .store(error)
        }
    }

    private func runningSession(of jobID: JobID) throws(JobCenterError) -> ClaudeJobSession {
        guard case .running(let session)? = activeJobRunsByJobID[jobID]?.phase else {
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

    // For a job the store has just queued (created, resumed). A job still holding a slot
    // is queued again behind its own run (`JobRunQueue.enqueue`).
    private func enqueue(_ jobID: JobID) {
        // Quitting: the job stays queued in the store for the next launch.
        guard !isQuitting else { return }
        startJobs(runQueue.enqueue(jobID))
    }

    private func startJobs(_ jobIDs: [JobID]) {
        for jobID in jobIDs {
            // `runJob` runs on this actor, so it can't start before the run is stored.
            activeJobRunsByJobID[jobID] = ActiveJobRun(phase: .resolvingAgent(isCancelled: false), task: Task { await runJob(jobID) })
        }
        reportWhetherAnyJobIsRunning()
    }

    // One slot's work: resolve Claude Code, run the job's session to its end, free the slot.
    private func runJob(_ jobID: JobID) async {
        let configurationResolution = await resolveClaudeJobConfiguration()
        // Quitting: `shutDown` drops a run still resolving and frees its slot itself, and
        // the job stays queued for the next launch.
        guard !isQuitting else { return }
        guard case .resolvingAgent(isCancelled: false)? = activeJobRunsByJobID[jobID]?.phase else {
            // Cancelled (the store has it): nothing to run.
            finishJobRun(jobID)
            await pruneRoutineRunsIfRoutineRun(jobID)
            return
        }
        switch configurationResolution {
        case .failure(let agentUnavailableError):
            await failJobThatCouldNotStart(jobID, detail: agentUnavailableError.detail)
        case .success(let configuration):
            let session = ClaudeJobSession(jobID: jobID, store: store, configuration: configuration)
            activeJobRunsByJobID[jobID]?.phase = .running(session)
            let sessionMisuse = await withTaskGroup(of: ClaudeJobSessionError?.self) { sessionWork in
                sessionWork.addTask { [eventsContinuation] in
                    for await sessionUpdate in session.updates {
                        Self.forward(sessionUpdate, of: jobID, to: eventsContinuation)
                    }
                    return nil
                }
                sessionWork.addTask {
                    do throws(ClaudeJobSessionError) {
                        try await session.run()
                        return nil
                    } catch {
                        return error
                    }
                }
                var sessionMisuse: ClaudeJobSessionError?
                for await childResult in sessionWork {
                    if let childResult {
                        sessionMisuse = childResult
                    }
                }
                return sessionMisuse
            }
            if let sessionMisuse {
                // The session refused the job (for example it had no turn to run). Failed
                // rather than left queued, where nothing would ever start it again.
                Self.logger.error("Job \(jobID.shortID.rawValue, privacy: .public)'s session refused to run: \(sessionMisuse.description, privacy: .private)")
                await failJobThatCouldNotStart(jobID, detail: sessionMisuse.description)
            }
        }
        finishJobRun(jobID)
        await pruneRoutineRunsIfRoutineRun(jobID)
    }

    // The queued job takes its slot and fails at once, with the reason and Resume.
    private func failJobThatCouldNotStart(_ jobID: JobID, detail: String) async {
        for event in [JobLifecycleEvent.slotGranted, .turnFinished(.failed(reason: .couldNotStart(detail: detail)))] {
            do {
                try await store.applyLifecycleEvent(event, to: jobID, at: .now)
            } catch {
                Self.logger.error("Recording that job \(jobID.shortID.rawValue, privacy: .public) couldn't start failed: \(error.description, privacy: .private)")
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
        }
    }

    private func finishJobRun(_ jobID: JobID) {
        activeJobRunsByJobID[jobID] = nil
        startJobs(runQueue.runningJobFinished(jobID))
    }

    private func reportWhetherAnyJobIsRunning() {
        let isAnyJobRunning = !runQueue.runningJobIDs.isEmpty
        guard isAnyJobRunning != lastReportedIsAnyJobRunning else { return }
        lastReportedIsAnyJobRunning = isAnyJobRunning
        anyJobRunningChanged(isAnyJobRunning)
    }

    // MARK: Routines

    // Plans every routine at `now` (`RoutineRunPlanner`) and carries the plan out: starts
    // due runs (each re-checked by `startRoutineRunIfDue`) and has the routine store save
    // the rest (`RoutineStore.carryOut`). Returns the plan; the app arms one timer at its
    // `nextDeadline` and plans again then or when a condition changes. While routines are
    // off (the store refuses to plan) nothing is armed, ever again until the next launch.
    // `skillsForNewRuns` and `connectorsForNewRuns` are the ones enabled now: a run is a new
    // job, so it gets them like any other new job (connectors only at a level that asks).
    public func runDueRoutines(at now: Date, calendar: Calendar, conditions: RoutineRunConditions, modelIdentifier: String, skillsForNewRuns: [LibrarySkill], connectorsForNewRuns: [JobConnector]) async -> RoutineRunPlan {
        let areJobsAvailable = await availabilityAfterLaunchRecovery() == .available
        let routinesToPlan: [RoutineRecord]
        do {
            routinesToPlan = try await routineStore.routinesToPlan()
        } catch {
            // Off (the store published why) or not loaded because jobs are off.
            return .nothingArmed
        }
        let plan = RoutineRunPlanner.plan(routines: routinesToPlan, jobRecords: await store.recordsMostRecentFirst(), now: now, calendar: calendar, conditions: conditions, areJobsAvailable: areJobsAvailable)
        for decision in plan.decisions {
            var decisionToSave = decision
            if case .start(let occurrence) = decision.action {
                let startOutcome = await startRoutineRunIfDue(routineID: decision.routineID, occurrence: occurrence, now: now, calendar: calendar, conditions: conditions, modelIdentifier: modelIdentifier, skillsForNewRun: skillsForNewRuns, connectorsForNewRun: connectorsForNewRuns)
                guard case .refused(.couldNotCreateJob) = startOutcome else { continue }
                // Spent as missed, so a job that can't be created isn't retried in a loop.
                decisionToSave = RoutineRunDecision(routineID: decision.routineID, action: .consume(through: occurrence, because: .missed), deadline: decision.deadline)
            }
            do {
                try await routineStore.carryOut(decisionToSave, at: now)
            } catch where !error.isFailureOfTheRoutinesFile {
                Self.logger.notice("Routine \(decision.routineID.shortID.rawValue, privacy: .public) changed meanwhile: \(error.description, privacy: .private)")
            } catch {
                return .nothingArmed
            }
        }
        return plan
    }

    // Starts the run for `occurrence` only if the planner, re-run here on the records as
    // they are now, still starts exactly it. The routine is claimed before the first
    // suspension and the run's job record (which spends the occurrence) is saved before
    // the claim is let go, so each occurrence runs at most once. The routine then records
    // it as spent too (forward only), so an unreadable job.json can't rerun it.
    func startRoutineRunIfDue(routineID: RoutineID, occurrence: Date, now: Date, calendar: Calendar, conditions: RoutineRunConditions, modelIdentifier: String, skillsForNewRun: [LibrarySkill], connectorsForNewRun: [JobConnector]) async -> RoutineRunStartOutcome {
        let startOutcome = await startRoutineRun(routineID, occurrence: occurrence, modelIdentifier: modelIdentifier, skills: skillsForNewRun, connectors: connectorsForNewRun) { routineRecord, jobRecords in
            let decision = RoutineRunPlanner.decision(for: routineRecord, jobRecords: jobRecords, now: now, calendar: calendar, conditions: conditions)
            return decision.action == .start(occurrence: occurrence) ? nil : .occurrenceNotDue(occurrence)
        }
        if case .started = startOutcome {
            do {
                try await routineStore.carryOut(RoutineRunDecision(routineID: routineID, action: .start(occurrence: occurrence), deadline: nil), at: now)
            } catch {
                Self.logger.error("Saving routine \(routineID.shortID.rawValue, privacy: .public)'s spent occurrence failed: \(error.description, privacy: .private)")
            }
        }
        return startOutcome
    }

    // Run now from Settings: spends no occurrence, and runs a paused routine too, but
    // never one awaiting Turn on or one whose earlier run hasn't finished.
    public func runRoutineNow(_ routineID: RoutineID, modelIdentifier: String, skillsForNewRun: [LibrarySkill], connectorsForNewRun: [JobConnector]) async -> RoutineRunStartOutcome {
        await startRoutineRun(routineID, occurrence: nil, modelIdentifier: modelIdentifier, skills: skillsForNewRun, connectors: connectorsForNewRun) { routineRecord, jobRecords in
            RoutineRunHistory.runNowRefusal(of: routineRecord, in: jobRecords)
        }
    }

    // A new ordinary job with the routine's title, brief and autonomy level, carrying the
    // routine and occurrence and a copy of `skills`, unless `refusal` (given the routine and
    // every job) says no.
    private func startRoutineRun(
        _ routineID: RoutineID,
        occurrence: Date?,
        modelIdentifier: String,
        skills: [LibrarySkill],
        connectors: [JobConnector],
        refusal: (RoutineRecord, [JobRecord]) -> RoutineRunRefusal?
    ) async -> RoutineRunStartOutcome {
        guard routineIDsWithRunBeingStarted.insert(routineID).inserted else {
            return .refused(.runAlreadyBeingStarted)
        }
        defer { routineIDsWithRunBeingStarted.remove(routineID) }
        if case .unavailable(let unavailableReason) = await availabilityAfterLaunchRecovery() {
            return .refused(.jobsUnavailable(unavailableReason))
        }
        let routineRecord: RoutineRecord
        do {
            routineRecord = try await routineStore.routineToRun(routineID)
        } catch {
            return .refused(error.isFailureOfTheRoutinesFile ? .routinesOff(error) : .unknownRoutine(routineID))
        }
        if let refusal = refusal(routineRecord, await store.recordsMostRecentFirst()) {
            return .refused(refusal)
        }
        let jobID = await store.makeNewJobID()
        // Re-read at the last suspension before the job is created (`store.create` still
        // awaits one actor hop; that small gap is accepted): abandon the start if the
        // routine was paused, deleted or given other work meanwhile, or routines went off.
        await suspendBeforeSavingRoutineRun?()
        let currentRoutineRecord: RoutineRecord
        do {
            currentRoutineRecord = try await routineStore.routineToRun(routineID)
        } catch {
            return .refused(error.isFailureOfTheRoutinesFile ? .routinesOff(error) : .routineChangedWhileStarting)
        }
        guard currentRoutineRecord.runsTheSameWork(as: routineRecord) else {
            return .refused(.routineChangedWhileStarting)
        }
        let routineRun = JobRoutineRun(routineID: routineID, occurrence: occurrence, spendLimit: routineRecord.spendLimitPerTurnUSD)
        switch await startNewJob(jobID: jobID, title: routineRecord.title, brief: routineRecord.brief, modelIdentifier: modelIdentifier, autonomyLevel: routineRecord.autonomyLevel, skills: skills, connectors: connectors, routineRun: routineRun) {
        case .started:
            return .started(jobID)
        case let otherOutcome:
            return .refused(.couldNotCreateJob(detail: String(describing: otherOutcome)))
        }
    }

    // Called by the app as the Mac wakes: the routine runs working on their brief through
    // the sleep, or whose brief failed during it, are marked
    // (`JobStore.markRoutineBriefTurnsAsSpanningSleep`), so a failure it caused doesn't
    // count toward pausing, now or after a relaunch.
    public func noteSystemSlept(from sleepStart: Date, to sleepEnd: Date) async {
        Self.logger.notice("The Mac slept for \(Int(sleepEnd.timeIntervalSince(sleepStart)), privacy: .public) s")
        for saveFailure in await store.markRoutineBriefTurnsAsSpanningSleep(from: sleepStart, to: sleepEnd) {
            Self.logger.error("Marking a routine run as spanning a sleep failed: \(saveFailure.description, privacy: .private)")
        }
    }

    // The run-finished hook: once a routine's run has finished its turn, deletes the old
    // runs `RoutineRunHistory.runsToPrune` picks. The store re-checks each one right
    // before deleting it, since a Resume or follow-up may have queued it again meanwhile.
    private func pruneRoutineRunsIfRoutineRun(_ jobID: JobID) async {
        guard !isQuitting, await store.record(for: jobID)?.routineRun != nil else { return }
        for prunedJobID in RoutineRunHistory.runsToPrune(from: await store.recordsMostRecentFirst()) {
            do {
                if try await !store.deleteRoutineRunIfStillPrunable(prunedJobID) {
                    Self.logger.notice("Routine run \(prunedJobID.shortID.rawValue, privacy: .public) is no longer prunable, so it's kept")
                }
            } catch {
                Self.logger.error("Pruning routine run \(prunedJobID.shortID.rawValue, privacy: .public) failed: \(error.description, privacy: .private)")
            }
        }
    }

    // MARK: Quit

    // Stops every running job as interrupted (resumable on the next launch) and returns
    // once their processes are gone, bounded by `AgentProcess.shutDown()`'s escalation.
    // A job still resolving Claude Code has spawned nothing, so it isn't waited for: its
    // run is cancelled and dropped, and it stays queued like the waiting jobs.
    public func shutDown() async {
        isQuitting = true
        setAvailability(.unavailable(.quitting))
        // Leftovers from the earlier launch are being ended; that finishes first, and
        // starts nothing now.
        await launchRecovery?.value
        runQueue.removeAllWaitingJobs()
        var sessionRunTasks: [Task<Void, Never>] = []
        for (jobID, activeJobRun) in activeJobRunsByJobID {
            switch activeJobRun.phase {
            case .resolvingAgent:
                activeJobRun.task.cancel()
                activeJobRunsByJobID[jobID] = nil
                // Nothing waits any more, so freeing the slot starts nothing.
                _ = runQueue.runningJobFinished(jobID)
            case .running(let session):
                await session.stopForAppQuit()
                sessionRunTasks.append(activeJobRun.task)
            }
        }
        reportWhetherAnyJobIsRunning()
        for sessionRunTask in sessionRunTasks {
            await sessionRunTask.value
        }
    }
}

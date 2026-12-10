import Darwin
import Foundation

public enum JobStoreError: Error, Hashable, Sendable, CustomStringConvertible {
    case couldNotReadStoreFolder(path: String, detail: String)
    case saveFailed(jobID: JobID, detail: String)
    case jobAlreadyExists(JobID)
    case unknownJob(JobID)
    case illegalTransition(JobLifecycleTransitionError)
    // Another process is (or may still be) working on this job's CLI session. Two
    // processes on one session silently lose turns (measured in stage 0).
    case sessionInUse(JobID)
    // `recordSessionProcess` or `releaseSession` without a claim from `claimSession`.
    case sessionNotClaimed(JobID)
    // `claimSession` on a job that isn't starting: only a job given a slot may spawn.
    case sessionClaimedWhileNotStarting(jobID: JobID, lifecycleState: JobLifecycleState)
    // `queueFollowUp` on a job that isn't queued. Outside the queue the pending turn is
    // cleared by the next state change, so the follow-up (and any turn a Resume would
    // restore) would be silently lost: resume first, then queue the follow-up.
    case followUpQueuedWhileNotQueued(jobID: JobID, lifecycleState: JobLifecycleState)
    case couldNotDelete(path: String, detail: String)
    // Something other than a real folder (a link, a file) is where the job's folder
    // should be, so using it could touch something that isn't the job's.
    case workspaceFolderDoesNotBelongToJob(path: String)
    // The jobs store is inside the job's folder, where the job's agent could edit its
    // own record (see `JobRecord`), so the folder isn't handed out.
    case storeFolderInsideWorkspace(workspacePath: String)
    // A skills library folder is inside the job's folder, where the job's agent could
    // rewrite the skills later jobs follow (see `SkillLibrary`).
    case skillsFolderInsideWorkspace(workspacePath: String, skillsFolderPath: String)

    public var description: String {
        switch self {
        case .couldNotReadStoreFolder(let path, let detail):
            return "Couldn't read the jobs folder at \(path): \(detail)"
        case .saveFailed(let jobID, let detail):
            return "Couldn't save job \(jobID.shortID): \(detail)"
        case .jobAlreadyExists(let jobID):
            return "Job \(jobID.shortID) already exists"
        case .unknownJob(let jobID):
            return "There is no job \(jobID.shortID)"
        case .illegalTransition(let transitionError):
            return transitionError.description
        case .sessionInUse(let jobID):
            return "Job \(jobID.shortID) is already running in another process"
        case .sessionNotClaimed(let jobID):
            return "Job \(jobID.shortID) has no session claim"
        case .sessionClaimedWhileNotStarting(let jobID, let lifecycleState):
            return "Job \(jobID.shortID) can't start its agent while \(lifecycleState)"
        case .followUpQueuedWhileNotQueued(let jobID, let lifecycleState):
            return "Job \(jobID.shortID) can't take a follow-up while \(lifecycleState); resume it first"
        case .couldNotDelete(let path, let detail):
            return "Couldn't delete \(path): \(detail)"
        case .workspaceFolderDoesNotBelongToJob(let path):
            return "\(path) doesn't look like this job's folder, so it wasn't deleted"
        case .storeFolderInsideWorkspace(let workspacePath):
            return "The jobs store folder is inside the job folder \(workspacePath), where the agent could edit its own record"
        case .skillsFolderInsideWorkspace(let workspacePath, let skillsFolderPath):
            return "The skills folder \(skillsFolderPath) is inside the job folder \(workspacePath), where the agent could rewrite skills"
        }
    }
}

// A change to the records in memory, passed to the store's `publishChange` in the order
// the changes were made.
public enum JobStoreChange: Hashable, Sendable {
    // Every record, after loading them from disk.
    case recordsLoaded([JobRecord])
    case recordChanged(JobRecord)
    case recordRemoved(JobID)
}

// A job folder in the store that couldn't be loaded. Shown as an error row; a corrupt
// record is never silently dropped.
public struct JobRecordLoadFailure: Hashable, Sendable {
    public let recordFolderURL: URL
    public let detail: String
}

// Owns every job record and keeps it on disk:
//   <rootDirectory>/<job UUID>/job.json
// next to `RoutineStore`'s routines.json.
// The app passes `~/Library/Application Support/OpenClicky/Jobs`, which must stay
// outside every folder a job's CLI may write (see `JobRecord`), as must the skills
// library's folders (`skillsFolderURLs`): `workspace(for:)` refuses a job folder holding
// any of them. Each record is written
// atomically (a temporary file renamed over the old one), so a crash mid-write leaves
// the previous version, never half a file.
//
// Job folders live in `agentFolderURL`. A record holds no path: the store rebuilds the
// job's folder from the agent folder and the job's id and title, and checks it before
// every use (`workspace(for:)`), so an edited record can't point the store at anything
// outside the agent folder.
//
// The in-memory copy is the source of truth while the app runs; every change goes
// through this actor on the latest copy, so two callers can't overwrite each other's
// edits. When a write fails, the in-memory change is kept (it is what the card shows)
// and a typed error is thrown: the caller fails the job visibly and stops its process.
//
// `publishChange` is called with every in-memory change as it is made, saved or not, on
// this actor, so whoever shows the records (the app, through `JobCenter`) gets them in
// the order they happened and never an older copy after a newer one, which records
// passed along by several sessions and callers couldn't promise. It is called before the
// changing method returns, so a caller's own events sent afterwards come after it.
public actor JobStore {
    static let recordFileName = "job.json"

    // Where the app keeps the job records: in Application Support, outside every folder a
    // job's CLI may write, so a job can't edit its own record. The one spelling of the
    // path: the app's `JobsModel` and the Mac apps helper (which must never copy from it)
    // both read it here.
    public static let defaultStoreFolderURL = URL.applicationSupportDirectory
        .appending(path: "OpenClicky/Jobs", directoryHint: .isDirectory)

    private let rootDirectoryURL: URL
    private let agentFolderURL: URL
    // The skills library's folders (`SkillLibrary`), which, like this store, no job folder
    // may hold.
    private let skillsFolderURLs: [URL]
    private let processLivenessChecker: any JobProcessLivenessChecking
    // Whose `Library/Caches/claude-cli-nodejs` holds the jobs' connector logs: the user's
    // home, which is also what a job's CLI is given as HOME (the login shell's). Tests pass
    // a scratch folder.
    private let connectorLogsHomeFolderPath: String
    private var recordsByJobID: [JobID: JobRecord] = [:]
    // Jobs whose session a process of this app owns or is about to own.
    private var claimedJobIDs: Set<JobID> = []

    // Runs on the store's executor; it must not block.
    public typealias ChangePublisher = @Sendable (JobStoreChange) -> Void
    private let publishChange: ChangePublisher

    public init(
        rootDirectoryURL: URL,
        agentFolderURL: URL,
        skillsFolderURLs: [URL] = [],
        processLivenessChecker: any JobProcessLivenessChecking = SystemJobProcessLivenessChecker(),
        connectorLogsHomeFolderPath: String = NSHomeDirectory(),
        publishChange: @escaping ChangePublisher = { _ in }
    ) {
        self.connectorLogsHomeFolderPath = connectorLogsHomeFolderPath
        self.rootDirectoryURL = rootDirectoryURL
        self.agentFolderURL = agentFolderURL
        self.skillsFolderURLs = skillsFolderURLs
        self.processLivenessChecker = processLivenessChecker
        self.publishChange = publishChange
    }

    // MARK: Loading

    // Reads every record from disk, replacing what is in memory. Call once at launch,
    // before anything else. Returns the folders that couldn't be read.
    public func loadRecordsFromDisk() throws(JobStoreError) -> [JobRecordLoadFailure] {
        let fileManager = FileManager.default
        let recordFolderURLs: [URL]
        do {
            try fileManager.createDirectory(at: rootDirectoryURL, withIntermediateDirectories: true)
            recordFolderURLs = try fileManager.contentsOfDirectory(
                at: rootDirectoryURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw .couldNotReadStoreFolder(path: rootDirectoryURL.path, detail: error.localizedDescription)
        }

        var loadedRecordsByJobID: [JobID: JobRecord] = [:]
        var loadFailures: [JobRecordLoadFailure] = []
        // routines.json shares the folder (`RoutineStore`) and is the one item in it that
        // isn't a job's record folder; anything else unexpected still shows as unreadable.
        let jobRecordFolderURLs = recordFolderURLs.filter { $0.lastPathComponent != RoutineStore.routinesFileName }
        for recordFolderURL in jobRecordFolderURLs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                let jobRecord = try Self.decodeRecord(
                    from: Data(contentsOf: recordFolderURL.appending(path: Self.recordFileName, directoryHint: .notDirectory))
                )
                guard recordFolderURL.lastPathComponent == jobRecord.id.uuid.uuidString else {
                    loadFailures.append(JobRecordLoadFailure(recordFolderURL: recordFolderURL, detail: "The record belongs to job \(jobRecord.id), not this folder"))
                    continue
                }
                loadedRecordsByJobID[jobRecord.id] = jobRecord
            } catch {
                loadFailures.append(JobRecordLoadFailure(recordFolderURL: recordFolderURL, detail: String(describing: error)))
            }
        }
        recordsByJobID = loadedRecordsByJobID
        publishChange(.recordsLoaded(recordsMostRecentFirst()))
        return loadFailures
    }

    // MARK: Reading

    public func record(for jobID: JobID) -> JobRecord? {
        recordsByJobID[jobID]
    }

    // Every job, the most recently changed first, for the panel's list and the chat's
    // recall block (which bounds how many it quotes).
    public func recordsMostRecentFirst() -> [JobRecord] {
        recordsByJobID.values.sorted { $0.wasChangedMoreRecently(than: $1) }
    }

    // The job's folder, after checking that it is a real folder (or gone) directly inside
    // the agent folder, not a link to somewhere else, and that it doesn't hold this
    // store. Call it before every spawn: the folder is the one root a job's CLI writes.
    public func workspace(for jobID: JobID) throws(JobStoreError) -> JobWorkspace {
        guard let jobRecord = recordsByJobID[jobID] else {
            throw .unknownJob(jobID)
        }
        return try checkedWorkspace(of: jobRecord)
    }

    // A new id whose short id no stored job uses, so `[JOB:continue:<shortID>]` names
    // exactly one job. `generateUUID` is injectable for tests.
    public func makeNewJobID(generateUUID: () -> UUID = UUID.init) -> JobID {
        let shortIDsInUse = Set(recordsByJobID.keys.map(\.shortID))
        while true {
            let candidateJobID = JobID(uuid: generateUUID())
            if !shortIDsInUse.contains(candidateJobID.shortID) {
                return candidateJobID
            }
        }
    }

    // MARK: Changing

    public func create(_ newJobRecord: JobRecord) throws(JobStoreError) {
        guard recordsByJobID[newJobRecord.id] == nil else {
            throw .jobAlreadyExists(newJobRecord.id)
        }
        // Saved first: a job that was never saved doesn't exist. Kept in memory, it would
        // show in the list and the chat's recall, then vanish at the next launch.
        try write(newJobRecord)
        keepInMemory(newJobRecord)
    }

    @discardableResult
    public func applyLifecycleEvent(_ event: JobLifecycleEvent, to jobID: JobID, at eventDate: Date) throws(JobStoreError) -> JobRecord {
        try update(jobID) { jobRecord throws(JobStoreError) in
            do throws(JobLifecycleTransitionError) {
                try jobRecord.applyLifecycleEvent(event, at: eventDate)
            } catch {
                throw .illegalTransition(error)
            }
        }
    }

    // Changes the record's progress fields (plan, final message, usage, dismissed, Codex
    // thread id).
    @discardableResult
    public func update(_ jobID: JobID, change: (inout JobRecord) throws(JobStoreError) -> Void) throws(JobStoreError) -> JobRecord {
        guard var jobRecord = recordsByJobID[jobID] else {
            throw .unknownJob(jobID)
        }
        try change(&jobRecord)
        precondition(jobRecord.id == jobID, "A record update must not replace the record with another job's")
        keepInMemory(jobRecord)
        try write(jobRecord)
        return jobRecord
    }

    // Removes the job's record and its workspace folder. Refused while a process owns
    // the job's session. The workspace goes first, so a failure there leaves the record
    // for the user to retry. A job whose folder was replaced by a symbolic link can still
    // be deleted: the link itself is removed, never what it points at. Anything else in
    // the folder's place (a file) is refused, since it isn't the job's to delete.
    public func deleteJob(_ jobID: JobID) throws(JobStoreError) {
        guard let jobRecord = recordsByJobID[jobID] else {
            throw .unknownJob(jobID)
        }
        guard !isSessionInUse(jobRecord) else {
            throw .sessionInUse(jobID)
        }
        let workspaceFolderURL = try expectedWorkspaceFolderURL(of: jobRecord)
        switch Self.itemKind(at: workspaceFolderURL) {
        // The user already deleted the folder.
        case .missing:
            break
        case .directory:
            // While the folder still has its real path, which names the cache folder.
            removeConnectorLogs(of: jobRecord, inWorkspaceFolder: workspaceFolderURL)
            try removeItem(at: workspaceFolderURL)
        case .symbolicLink:
            try removeSymbolicLinkWithoutFollowing(at: workspaceFolderURL)
        case .otherOrUnreadable:
            throw .workspaceFolderDoesNotBelongToJob(path: workspaceFolderURL.path)
        }
        // A record whose first save failed has no folder to remove.
        let recordFolderURL = recordFolderURL(for: jobID)
        if FileManager.default.fileExists(atPath: recordFolderURL.path) {
            try removeItem(at: recordFolderURL)
        }
        recordsByJobID[jobID] = nil
        publishChange(.recordRemoved(jobID))
    }

    // At launch, once the records are loaded: removes every connector job's MCP logs, which
    // a turn a crash or quit cut short may have left (`ClaudeJobMCPLogCleanup`). No job runs
    // yet, so none is writing them.
    public func removeConnectorLogsOfJobsWithConnectors() {
        for jobRecord in recordsByJobID.values where !jobRecord.attachedConnectors.isEmpty {
            guard let workspaceFolderURL = try? expectedWorkspaceFolderURL(of: jobRecord),
                  Self.itemKind(at: workspaceFolderURL) == .directory
            else { continue }
            removeConnectorLogs(of: jobRecord, inWorkspaceFolder: workspaceFolderURL)
        }
    }

    // Removes the job's connector logs, logging every failure; a job without connectors
    // has none. A job folder that became a link is skipped: its real path is the link's
    // target, which isn't what the CLI named the cache folder from.
    private func removeConnectorLogs(of jobRecord: JobRecord, inWorkspaceFolder workspaceFolderURL: URL) {
        guard !jobRecord.attachedConnectors.isEmpty else { return }
        ClaudeJobMCPLogCleanup.removeLogFoldersAndLog(ofJobFolderAt: workspaceFolderURL, homeFolderPath: connectorLogsHomeFolderPath, jobID: jobRecord.id, expectsCacheFolder: false)
    }

    // Deletes a run `RoutineRunHistory.runsToPrune` picked, but only if it is still a
    // routine run and still prunable (`RoutineRunHistory.isPrunable`, the one definition):
    // checked here, on the store actor right before the delete, since a Resume or follow-up
    // may have queued it again after the caller read the records. Returns false, deleting
    // nothing, when it isn't (or is gone).
    public func deleteRoutineRunIfStillPrunable(_ jobID: JobID) throws(JobStoreError) -> Bool {
        guard let jobRecord = recordsByJobID[jobID], jobRecord.routineRun != nil, RoutineRunHistory.isPrunable(jobRecord) else {
            return false
        }
        try deleteJob(jobID)
        return true
    }

    // Marks as having spanned a system sleep every routine run, created before `sleepEnd`,
    // whose brief turn is being worked on (starting, running or waiting on the user, with
    // the brief as its turn in progress; a run still queued hadn't started), or whose
    // brief failed during the sleep (`updatedAt` within it: a dark wake can let the CLI
    // fail before the full wake). Called as the Mac wakes. A save that fails is reported
    // and the mark kept in memory, like any change (see `update`).
    public func markRoutineBriefTurnsAsSpanningSleep(from sleepStart: Date, to sleepEnd: Date) -> [JobStoreError] {
        var saveFailures: [JobStoreError] = []
        for jobRecord in recordsByJobID.values where jobRecord.createdAt < sleepEnd
            && (Self.isWorkingOnRoutineBrief(jobRecord) || Self.routineBriefFailed(jobRecord, from: sleepStart, to: sleepEnd)) {
            do {
                try update(jobRecord.id) { $0.markBriefTurnAsSpanningSleep() }
            } catch {
                saveFailures.append(error)
            }
        }
        return saveFailures
    }

    private static func isWorkingOnRoutineBrief(_ jobRecord: JobRecord) -> Bool {
        guard jobRecord.routineRun != nil, jobRecord.turnInProgress == .initialBrief else { return false }
        switch jobRecord.lifecycleState {
        case .starting, .running, .awaitingApproval:
            return true
        case .queued, .cancelling, .finished:
            return false
        }
    }

    // A finished run whose brief failed, last changed (so finished: `updatedAt` is the
    // last state change) within the sleep.
    private static func routineBriefFailed(_ jobRecord: JobRecord, from sleepStart: Date, to sleepEnd: Date) -> Bool {
        guard case .failed? = jobRecord.routineRun?.briefTurnOutcome, case .finished = jobRecord.lifecycleState else {
            return false
        }
        return jobRecord.updatedAt >= sleepStart && jobRecord.updatedAt <= sleepEnd
    }

    // MARK: One process per session

    // Call once the job is starting (after applying `slotGranted`) and before spawning
    // or resuming its CLI; refused in any other state, so a job that never got a slot,
    // or has finished, can't put a process on its session. Also refused while another
    // process of this app owns the session, or a process recorded by an earlier launch
    // is still alive. A recorded process that has since exited no longer counts.
    //
    // Saves a spawn-in-progress marker before returning, so a crash between the spawn and
    // `recordSessionProcess` can't leave an agent nobody knows about. If that save fails
    // (a thrown `.saveFailed`), nothing may be spawned: the caller fails the job. The
    // record in memory is put back as it was, so the job doesn't look busy. A claim that
    // throws, for any reason, holds nothing, so there is nothing to release.
    public func claimSession(for jobID: JobID) throws(JobStoreError) {
        guard let jobRecord = recordsByJobID[jobID] else {
            throw .unknownJob(jobID)
        }
        guard jobRecord.lifecycleState == .starting else {
            throw .sessionClaimedWhileNotStarting(jobID: jobID, lifecycleState: jobRecord.lifecycleState)
        }
        guard !isSessionInUse(jobRecord) else {
            throw .sessionInUse(jobID)
        }
        do throws(JobStoreError) {
            try update(jobID) { jobRecord in
                jobRecord.sessionProcess = .spawnInProgress
            }
        } catch {
            keepInMemory(jobRecord)
            throw error
        }
        claimedJobIDs.insert(jobID)
    }

    // Call right after the spawn, so a crash from here on leaves the process findable.
    public func recordSessionProcess(_ processIdentity: JobProcessIdentity, for jobID: JobID) throws(JobStoreError) {
        guard claimedJobIDs.contains(jobID) else {
            throw .sessionNotClaimed(jobID)
        }
        try update(jobID) { jobRecord in
            jobRecord.sessionProcess = .running(processIdentity)
        }
    }

    // Call once the job's process has exited, or when a successful claim's spawn never
    // happened. Refused without this app's claim, so a caller whose claim was refused
    // (another process owns the session) can't wipe the record of that live process.
    public func releaseSession(for jobID: JobID) throws(JobStoreError) {
        guard claimedJobIDs.contains(jobID) else {
            throw .sessionNotClaimed(jobID)
        }
        claimedJobIDs.remove(jobID)
        try update(jobID) { jobRecord in
            jobRecord.sessionProcess = nil
        }
    }

    // MARK: Launch recovery

    // Step 1 at launch, after `loadRecordsFromDisk`: CLI processes an earlier launch
    // left running. The app ends each one before step 2.
    public func leftoverProcessesFromEarlierLaunch() -> [JobLeftoverProcess] {
        JobLaunchRecovery.leftoverProcesses(in: Array(recordsByJobID.values), processLivenessChecker: processLivenessChecker)
    }

    // Step 2: marks jobs that were working as interrupted (or cancelled, if they were
    // being cancelled) and forgets processes that have exited. Every record is recovered
    // in memory even when some can't be saved; returns one `.saveFailed` per record that
    // couldn't be written, for the caller to fail those jobs visibly.
    public func finishLaunchRecovery(at recoveryDate: Date) -> [JobStoreError] {
        var saveFailures: [JobStoreError] = []
        for jobRecord in recordsByJobID.values.sorted(by: { $0.createdAt < $1.createdAt }) {
            let recoveredJobRecord = JobLaunchRecovery.recoveredRecord(
                jobRecord,
                processLivenessChecker: processLivenessChecker,
                recoveryDate: recoveryDate
            )
            guard recoveredJobRecord != jobRecord else { continue }
            keepInMemory(recoveredJobRecord)
            do {
                try write(recoveredJobRecord)
            } catch {
                saveFailures.append(error)
            }
        }
        return saveFailures
    }

    // MARK: Disk

    // Reads a record in the current format; any other version is refused rather than
    // guessed at. See `JobRecord.currentSchemaVersion` for how the format may change.
    static func decodeRecord(from recordData: Data) throws -> JobRecord {
        // Checked before decoding the rest: a record from a newer version may not decode
        // as this one, and must not be read as if it did.
        struct SchemaVersionOnly: Decodable {
            let schemaVersion: Int
        }
        let recordDecoder = JSONDecoder()
        let storedSchemaVersion = try recordDecoder.decode(SchemaVersionOnly.self, from: recordData).schemaVersion
        guard storedSchemaVersion == JobRecord.currentSchemaVersion else {
            throw UnsupportedSchemaVersionError(storedSchemaVersion: storedSchemaVersion)
        }
        return try recordDecoder.decode(JobRecord.self, from: recordData)
    }

    struct UnsupportedSchemaVersionError: Error, CustomStringConvertible {
        let storedSchemaVersion: Int

        var description: String {
            "Record schema version \(storedSchemaVersion) isn't supported (this version reads \(JobRecord.currentSchemaVersion))"
        }
    }

    private func isSessionInUse(_ jobRecord: JobRecord) -> Bool {
        if claimedJobIDs.contains(jobRecord.id) {
            return true
        }
        switch jobRecord.sessionProcess {
        case nil:
            return false
        // Only seen before launch recovery: an unrecorded process may be on the session.
        case .spawnInProgress:
            return true
        case .running(let processIdentity):
            return processLivenessChecker.isProcessRunning(processIdentity)
        }
    }

    // The job's folder is only ever used when it is a real folder, or gone (the user
    // deleted it; the caller reports that). A link in its place could lead anywhere, so it
    // is refused. The agent folder is the user's own setting and is used as it is, links
    // in its path included.
    private func checkedWorkspace(of jobRecord: JobRecord) throws(JobStoreError) -> JobWorkspace {
        let workspaceFolderURL = try expectedWorkspaceFolderURL(of: jobRecord)
        switch Self.itemKind(at: workspaceFolderURL) {
        case .missing, .directory:
            break
        case .symbolicLink, .otherOrUnreadable:
            throw .workspaceFolderDoesNotBelongToJob(path: workspaceFolderURL.path)
        }
        // The invariant that keeps a job from editing its own record (see `JobRecord`).
        guard !Self.isItem(at: rootDirectoryURL, insideFolder: workspaceFolderURL) else {
            throw .storeFolderInsideWorkspace(workspacePath: workspaceFolderURL.path)
        }
        // The same for the skills later jobs copy.
        if let skillsFolderURL = skillsFolderURLs.first(where: { Self.isItem(at: $0, insideFolder: workspaceFolderURL) }) {
            throw .skillsFolderInsideWorkspace(workspacePath: workspaceFolderURL.path, skillsFolderPath: skillsFolderURL.path)
        }
        return JobWorkspace(folderURL: workspaceFolderURL)
    }

    // Whether `itemURL` is `folderURL` or anywhere beneath it, after resolving links in
    // both (so a link can't hide one inside the other) and ignoring case (APFS folders
    // are case-insensitive by default, so "Jobs" and "jobs" are one folder).
    static func isItem(at itemURL: URL, insideFolder folderURL: URL) -> Bool {
        func comparablePathComponents(of url: URL) -> [String] {
            url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.map { pathComponent in
                pathComponent.folding(options: [.caseInsensitive], locale: nil)
            }
        }
        return comparablePathComponents(of: itemURL).starts(with: comparablePathComponents(of: folderURL))
    }

    // Where the job's folder must be: its own name, derived from its id and title,
    // directly inside the agent folder.
    private func expectedWorkspaceFolderURL(of jobRecord: JobRecord) throws(JobStoreError) -> URL {
        do throws(JobWorkspaceError) {
            return try JobWorkspaceLayout.workspaceFolderURL(named: jobRecord.workspaceFolderName, inAgentFolder: agentFolderURL)
        } catch {
            throw .workspaceFolderDoesNotBelongToJob(path: agentFolderURL.appending(path: jobRecord.workspaceFolderName).path)
        }
    }

    private enum ItemKind {
        case missing
        case directory
        case symbolicLink
        // A file or other item, or a path that can't be examined (permissions).
        case otherOrUnreadable
    }

    // `lstat`, not `stat`: a symbolic link is reported as the link, never as what it
    // points at.
    private static func itemKind(at itemURL: URL) -> ItemKind {
        var fileStatus = stat()
        guard lstat(itemURL.path, &fileStatus) == 0 else {
            return errno == ENOENT ? .missing : .otherOrUnreadable
        }
        switch fileStatus.st_mode & S_IFMT {
        case S_IFDIR:
            return .directory
        case S_IFLNK:
            return .symbolicLink
        default:
            return .otherOrUnreadable
        }
    }

    // Every change to a record in memory goes through here, so `publishChange` misses none.
    private func keepInMemory(_ jobRecord: JobRecord) {
        recordsByJobID[jobRecord.id] = jobRecord
        publishChange(.recordChanged(jobRecord))
    }

    private func recordFolderURL(for jobID: JobID) -> URL {
        rootDirectoryURL.appending(path: jobID.uuid.uuidString, directoryHint: .isDirectory)
    }

    private func write(_ jobRecord: JobRecord) throws(JobStoreError) {
        let recordEncoder = JSONEncoder()
        // Readable and stable on disk, so a record can be inspected and diffed by hand.
        // Dates keep the default encoding (seconds as a number), which round-trips exactly.
        recordEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let recordFolderURL = recordFolderURL(for: jobRecord.id)
        do {
            let recordData = try recordEncoder.encode(jobRecord)
            try FileManager.default.createDirectory(at: recordFolderURL, withIntermediateDirectories: true)
            try recordData.write(to: recordFolderURL.appending(path: Self.recordFileName, directoryHint: .notDirectory), options: .atomic)
        } catch {
            throw .saveFailed(jobID: jobRecord.id, detail: error.localizedDescription)
        }
    }

    // `unlink` removes the link itself and never follows it.
    private func removeSymbolicLinkWithoutFollowing(at linkURL: URL) throws(JobStoreError) {
        guard unlink(linkURL.path) == 0 else {
            throw .couldNotDelete(path: linkURL.path, detail: String(cString: strerror(errno)))
        }
    }

    private func removeItem(at itemURL: URL) throws(JobStoreError) {
        do {
            try FileManager.default.removeItem(at: itemURL)
        } catch {
            throw .couldNotDelete(path: itemURL.path, detail: error.localizedDescription)
        }
    }
}

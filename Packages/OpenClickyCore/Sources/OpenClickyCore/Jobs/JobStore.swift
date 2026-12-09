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
    // `recordSessionProcess` without a claim from `claimSession`.
    case sessionNotClaimed(JobID)
    case couldNotDelete(path: String, detail: String)
    // The record's folder name isn't the job's own, or the folder leads outside the agent
    // folder, so using it could touch something that isn't the job's.
    case workspaceFolderDoesNotBelongToJob(path: String)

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
        case .couldNotDelete(let path, let detail):
            return "Couldn't delete \(path): \(detail)"
        case .workspaceFolderDoesNotBelongToJob(let path):
            return "\(path) doesn't look like this job's folder, so it wasn't deleted"
        }
    }
}

// A job folder in the store that couldn't be loaded. Shown as an error row; a corrupt
// record is never silently dropped.
public struct JobRecordLoadFailure: Hashable, Sendable {
    public let recordFolderURL: URL
    public let detail: String
}

// Owns every job record and keeps it on disk:
//   <rootDirectory>/<job UUID>/job.json
// The app passes `~/Library/Application Support/OpenClicky/Jobs`, which must stay
// outside every folder a job's CLI may write (see `JobRecord`). Each record is written
// atomically (a temporary file renamed over the old one), so a crash mid-write leaves
// the previous version, never half a file.
//
// Job folders live in `agentFolderURL`. A record holds only its folder's name, and the
// store checks it before every use (`workspace(for:)`), so a corrupt or edited record
// can't point the store at anything outside the agent folder.
//
// The in-memory copy is the source of truth while the app runs; every change goes
// through this actor on the latest copy, so two callers can't overwrite each other's
// edits. When a write fails, the in-memory change is kept (it is what the card shows)
// and a typed error is thrown: the caller fails the job visibly and stops its process.
public actor JobStore {
    static let recordFileName = "job.json"

    private let rootDirectoryURL: URL
    private let agentFolderURL: URL
    private let processLivenessChecker: any JobProcessLivenessChecking
    private let pathResolver: any JobFileSystemPathResolving
    private var recordsByJobID: [JobID: JobRecord] = [:]
    // Jobs whose session a process of this app owns or is about to own.
    private var claimedJobIDs: Set<JobID> = []

    public init(
        rootDirectoryURL: URL,
        agentFolderURL: URL,
        processLivenessChecker: any JobProcessLivenessChecking = SystemJobProcessLivenessChecker(),
        pathResolver: any JobFileSystemPathResolving = SystemJobFileSystemPathResolver()
    ) {
        self.rootDirectoryURL = rootDirectoryURL
        self.agentFolderURL = agentFolderURL
        self.processLivenessChecker = processLivenessChecker
        self.pathResolver = pathResolver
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
        for recordFolderURL in recordFolderURLs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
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
        return loadFailures
    }

    // MARK: Reading

    public func record(for jobID: JobID) -> JobRecord? {
        recordsByJobID[jobID]
    }

    // Every job, the most recently changed first, for the panel's list and the chat's
    // recall block (which bounds how many it quotes).
    public func recordsMostRecentFirst() -> [JobRecord] {
        recordsByJobID.values.sorted { firstRecord, secondRecord in
            if firstRecord.updatedAt != secondRecord.updatedAt {
                return firstRecord.updatedAt > secondRecord.updatedAt
            }
            return firstRecord.createdAt > secondRecord.createdAt
        }
    }

    // The job's folder, after checking that the record names the job's own folder and
    // that it leads, links resolved, to a folder directly inside the agent folder.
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
        recordsByJobID[newJobRecord.id] = newJobRecord
        try write(newJobRecord)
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

    // Changes the record's progress fields (plan, final message, usage, grants, session id).
    @discardableResult
    public func update(_ jobID: JobID, change: (inout JobRecord) throws(JobStoreError) -> Void) throws(JobStoreError) -> JobRecord {
        guard var jobRecord = recordsByJobID[jobID] else {
            throw .unknownJob(jobID)
        }
        try change(&jobRecord)
        precondition(jobRecord.id == jobID, "A record update must not replace the record with another job's")
        recordsByJobID[jobID] = jobRecord
        try write(jobRecord)
        return jobRecord
    }

    // Removes the job's record and its workspace folder. Refused while a process owns
    // the job's session, and when the record's folder isn't the job's own. The workspace
    // goes first, so a failure there leaves the record for the user to retry.
    public func deleteJob(_ jobID: JobID) throws(JobStoreError) {
        guard let jobRecord = recordsByJobID[jobID] else {
            throw .unknownJob(jobID)
        }
        guard !isSessionInUse(jobRecord) else {
            throw .sessionInUse(jobID)
        }
        let workspaceFolderURL = try checkedWorkspace(of: jobRecord).folderURL
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: workspaceFolderURL.path) {
            try removeItem(at: workspaceFolderURL)
        }
        // A record whose first save failed has no folder to remove.
        let recordFolderURL = recordFolderURL(for: jobID)
        if fileManager.fileExists(atPath: recordFolderURL.path) {
            try removeItem(at: recordFolderURL)
        }
        recordsByJobID[jobID] = nil
    }

    // MARK: One process per session

    // Call before spawning (or resuming) the job's CLI. Refused while another process of
    // this app owns the session, or a process recorded by an earlier launch is still
    // alive. A recorded process that has since exited no longer counts.
    //
    // Saves a spawn-in-progress marker before returning, so a crash between the spawn and
    // `recordSessionProcess` can't leave an agent nobody knows about. If that save fails
    // (a thrown `.saveFailed`), nothing may be spawned: the caller fails the job and calls
    // `releaseSession`.
    public func claimSession(for jobID: JobID) throws(JobStoreError) {
        guard let jobRecord = recordsByJobID[jobID] else {
            throw .unknownJob(jobID)
        }
        guard !isSessionInUse(jobRecord) else {
            throw .sessionInUse(jobID)
        }
        try update(jobID) { jobRecord in
            jobRecord.sessionProcess = .spawnInProgress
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

    // Call once the job's process has exited, or when it was never spawned.
    public func releaseSession(for jobID: JobID) throws(JobStoreError) {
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
            recordsByJobID[jobRecord.id] = recoveredJobRecord
            do {
                try write(recoveredJobRecord)
            } catch {
                saveFailures.append(error)
            }
        }
        return saveFailures
    }

    // MARK: Disk

    // Reads a record written by this version or an older one. Migration rule: fields
    // added after the first format are optional (or decode with a default), so an older
    // record decodes as it is; a version bump is only for a field that changes meaning,
    // and then this is where the older format is converted. A newer record is refused
    // rather than guessed at.
    static func decodeRecord(from recordData: Data) throws -> JobRecord {
        // Checked before decoding the rest: a record from a newer version may not decode
        // as this one, and must not be read as if it did.
        struct SchemaVersionOnly: Decodable {
            let schemaVersion: Int
        }
        let recordDecoder = JSONDecoder()
        let storedSchemaVersion = try recordDecoder.decode(SchemaVersionOnly.self, from: recordData).schemaVersion
        guard (JobRecord.firstSchemaVersion...JobRecord.currentSchemaVersion).contains(storedSchemaVersion) else {
            throw UnsupportedSchemaVersionError(storedSchemaVersion: storedSchemaVersion)
        }
        var jobRecord = try recordDecoder.decode(JobRecord.self, from: recordData)
        jobRecord.schemaVersion = JobRecord.currentSchemaVersion
        return jobRecord
    }

    struct UnsupportedSchemaVersionError: Error, CustomStringConvertible {
        let storedSchemaVersion: Int

        var description: String {
            "Record schema version \(storedSchemaVersion) isn't supported (this version reads \(JobRecord.firstSchemaVersion) to \(JobRecord.currentSchemaVersion))"
        }
    }

    private func isSessionInUse(_ jobRecord: JobRecord) -> Bool {
        if claimedJobIDs.contains(jobRecord.id) {
            return true
        }
        switch jobRecord.sessionProcess {
        case nil:
            return false
        // Only seen before launch recovery (or after a failed claim): an unrecorded
        // process may be on the session.
        case .spawnInProgress:
            return true
        case .running(let processIdentity):
            return processLivenessChecker.isProcessRunning(processIdentity)
        }
    }

    // The record's name must be exactly the job's own folder name, and the folder must
    // resolve (links followed) to that name directly inside the resolved agent folder: a
    // folder replaced by a link out of the agent folder fails too.
    private func checkedWorkspace(of jobRecord: JobRecord) throws(JobStoreError) -> JobWorkspace {
        let standardizedAgentFolderURL = agentFolderURL.standardizedFileURL
        let workspaceFolderURL = standardizedAgentFolderURL.appending(path: jobRecord.workspaceFolderName, directoryHint: .isDirectory)
        let expectedWorkspaceFolderName = JobWorkspaceLayout.folderName(forJobID: jobRecord.id, title: jobRecord.title)
        guard jobRecord.workspaceFolderName == expectedWorkspaceFolderName,
              let resolvedAgentFolderPath = pathResolver.resolvingSymbolicLinks(inAbsolutePath: standardizedAgentFolderURL.path),
              let resolvedWorkspaceFolderPath = pathResolver.resolvingSymbolicLinks(inAbsolutePath: workspaceFolderURL.standardizedFileURL.path),
              resolvedWorkspaceFolderPath == URL(filePath: resolvedAgentFolderPath, directoryHint: .isDirectory)
                .appending(path: expectedWorkspaceFolderName, directoryHint: .isDirectory)
                .path else {
            throw .workspaceFolderDoesNotBelongToJob(path: workspaceFolderURL.path)
        }
        return JobWorkspace(folderURL: workspaceFolderURL)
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

    private func removeItem(at itemURL: URL) throws(JobStoreError) {
        do {
            try FileManager.default.removeItem(at: itemURL)
        } catch {
            throw .couldNotDelete(path: itemURL.path, detail: error.localizedDescription)
        }
    }
}

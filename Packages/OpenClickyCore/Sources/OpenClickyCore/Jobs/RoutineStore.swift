import Foundation

public enum RoutineStoreError: Error, Hashable, Sendable, CustomStringConvertible {
    // routines.json exists but couldn't be read or understood. Routines stay off and the
    // file is never written over, so nothing the user set up is lost to a bad read.
    case couldNotReadRoutinesFile(path: String, detail: String)
    // A change before `loadRoutinesFromDisk` succeeded: what's on disk isn't known yet,
    // so saving could overwrite it.
    case routinesNotLoaded
    case saveFailed(detail: String)
    case routineAlreadyExists(RoutineID)
    case unknownRoutine(RoutineID)

    // routines.json couldn't be read or written, rather than a change naming the wrong
    // routine: `JobCenter` turns routines off for these.
    public var isFailureOfTheRoutinesFile: Bool {
        switch self {
        case .couldNotReadRoutinesFile, .routinesNotLoaded, .saveFailed:
            return true
        case .routineAlreadyExists, .unknownRoutine:
            return false
        }
    }

    public var description: String {
        switch self {
        case .couldNotReadRoutinesFile(let path, let detail):
            return "Couldn't read the routines at \(path): \(detail)"
        case .routinesNotLoaded:
            return "The routines haven't been read, so they can't be changed"
        case .saveFailed(let detail):
            return "Couldn't save the routines: \(detail)"
        case .routineAlreadyExists(let routineID):
            return "Routine \(routineID.shortID) already exists"
        case .unknownRoutine(let routineID):
            return "There is no routine \(routineID.shortID)"
        }
    }
}

// A change to the routines in memory, passed to the store's `publishChange` in the order
// the changes were made.
public enum RoutineStoreChange: Hashable, Sendable {
    // Every routine, oldest first, after loading them from disk.
    case routinesLoaded([RoutineRecord])
    case routineChanged(RoutineRecord)
    case routineRemoved(RoutineID)
    // routines.json couldn't be read or saved; nothing changes or runs until the next launch.
    case routinesTurnedOff(RoutineStoreError)
}

// Owns every routine and keeps them in one file in the jobs store folder:
//   <rootDirectory>/routines.json
// The same folder as `JobStore`'s records (which skips this file), so the jobs folder
// lock `JobCenter` holds covers it too: a second OpenClicky can't run routines twice. It
// must stay outside every folder a job's CLI may write, like the job records, or a job
// could rewrite the routine that runs it. Routines are few and have no process or folder,
// so the whole list is one file, written atomically (a temporary file renamed over the
// old one): a crash mid-write leaves the previous list, never half a file.
//
// A change is saved before it is kept: one that can't be written throws and changes
// nothing, so memory never holds a routine (or a spent occurrence) the file doesn't.
// A failed save, like a file that can't be read, turns routines off: the store refuses
// every later change and every plan (`routinesToPlan`) with the reason until the next
// launch, and publishes `.routinesTurnedOff` once. A failed save leaves `consumedThrough`
// where it was, so planning on would re-arm the same past deadline, firing in a loop.
// `publishChange` is called on this actor with each change kept, before the changing
// method returns, so whoever shows the routines gets them in order.
public actor RoutineStore {
    // `JobStore.loadRecordsFromDisk` skips this name; everything else in the folder is a
    // job's record folder.
    static let routinesFileName = "routines.json"

    // The only format so far; `decodeRoutinesFile` reads no other. As with
    // `JobRecord.currentSchemaVersion`: once shipped, a field added later must decode
    // with a default when missing, and a bump means teaching the decoder the old format.
    static let currentSchemaVersion = 1

    // The file as stored: its version, then every routine.
    struct RoutinesFile: Codable {
        let schemaVersion: Int
        let routines: [RoutineRecord]
    }

    private enum LoadState {
        case notLoaded
        case loaded
        // The file couldn't be read or saved. Kept so later changes and plans are refused
        // with the reason, and an unreadable file is never written over.
        case off(RoutineStoreError)
    }

    private let routinesFileURL: URL
    private var loadState: LoadState = .notLoaded
    private var routinesByRoutineID: [RoutineID: RoutineRecord] = [:]

    // Runs on the store's executor; it must not block.
    public typealias ChangePublisher = @Sendable (RoutineStoreChange) -> Void
    private let publishChange: ChangePublisher

    // `rootDirectoryURL` is the jobs store folder, the one `JobStore` gets.
    public init(rootDirectoryURL: URL, publishChange: @escaping ChangePublisher = { _ in }) {
        routinesFileURL = rootDirectoryURL.appending(path: Self.routinesFileName, directoryHint: .notDirectory)
        self.publishChange = publishChange
    }

    // MARK: Loading

    // Reads routines.json, replacing what is in memory. Call once at launch, under the
    // jobs folder lock. No file yet means no routines. A file that can't be read or
    // decoded (another version, a hand edit, a bad time or interval, two routines with
    // one id) throws, and every later change is refused, so the file is never overwritten.
    public func loadRoutinesFromDisk() throws(RoutineStoreError) {
        let routinesFileData: Data
        do {
            routinesFileData = try Data(contentsOf: routinesFileURL)
        } catch CocoaError.fileReadNoSuchFile {
            routinesByRoutineID = [:]
            loadState = .loaded
            publishChange(.routinesLoaded([]))
            return
        } catch {
            throw markUnreadable(detail: error.localizedDescription)
        }
        let decodedRoutines: [RoutineRecord]
        do {
            decodedRoutines = try Self.decodeRoutinesFile(from: routinesFileData)
        } catch {
            throw markUnreadable(detail: String(describing: error))
        }
        var decodedRoutinesByRoutineID: [RoutineID: RoutineRecord] = [:]
        for routineRecord in decodedRoutines {
            guard decodedRoutinesByRoutineID[routineRecord.id] == nil else {
                throw markUnreadable(detail: "Routine \(routineRecord.id) is listed twice")
            }
            decodedRoutinesByRoutineID[routineRecord.id] = routineRecord
        }
        routinesByRoutineID = decodedRoutinesByRoutineID
        loadState = .loaded
        publishChange(.routinesLoaded(routinesOldestFirst()))
    }

    private func markUnreadable(detail: String) -> RoutineStoreError {
        let readError = RoutineStoreError.couldNotReadRoutinesFile(path: routinesFileURL.path, detail: detail)
        routinesByRoutineID = [:]
        turnOff(readError)
        return readError
    }

    private func turnOff(_ fileError: RoutineStoreError) {
        if case .off = loadState { return }
        loadState = .off(fileError)
        publishChange(.routinesTurnedOff(fileError))
    }

    // MARK: Reading

    public func routine(for routineID: RoutineID) -> RoutineRecord? {
        routinesByRoutineID[routineID]
    }

    // Every routine, the first created first, so a list of them doesn't reorder as they
    // run or change.
    public func routinesOldestFirst() -> [RoutineRecord] {
        RoutineRecord.sortedOldestFirst(routinesByRoutineID.values)
    }

    // Every routine, for the planner; refused while routines are off or not loaded yet, so
    // nothing is planned (or armed) on routines that can't be saved.
    public func routinesToPlan() throws(RoutineStoreError) -> [RoutineRecord] {
        try requireLoaded()
        return routinesOldestFirst()
    }

    // The routine a run is being started for; refused like `routinesToPlan`.
    public func routineToRun(_ routineID: RoutineID) throws(RoutineStoreError) -> RoutineRecord {
        try requireLoaded()
        guard let routineRecord = routinesByRoutineID[routineID] else {
            throw .unknownRoutine(routineID)
        }
        return routineRecord
    }

    // A new id whose short id no stored routine uses, so a routine's short id names
    // exactly one routine. `generateUUID` is injectable for tests.
    public func makeNewRoutineID(generateUUID: () -> UUID = UUID.init) -> RoutineID {
        let shortIDsInUse = Set(routinesByRoutineID.keys.map(\.shortID))
        while true {
            let candidateRoutineID = RoutineID(uuid: generateUUID())
            if !shortIDsInUse.contains(candidateRoutineID.shortID) {
                return candidateRoutineID
            }
        }
    }

    // MARK: Changing

    public func create(_ newRoutineRecord: RoutineRecord) throws(RoutineStoreError) {
        try requireLoaded()
        guard routinesByRoutineID[newRoutineRecord.id] == nil else {
            throw .routineAlreadyExists(newRoutineRecord.id)
        }
        var changedRoutinesByRoutineID = routinesByRoutineID
        changedRoutinesByRoutineID[newRoutineRecord.id] = newRoutineRecord
        try saveAndKeep(changedRoutinesByRoutineID)
        publishChange(.routineChanged(newRoutineRecord))
    }

    // Changes a routine and sets its `updatedAt` to `changeDate`. Returns the routine as
    // saved.
    @discardableResult
    public func update(
        _ routineID: RoutineID,
        at changeDate: Date,
        change: (inout RoutineRecord) -> Void
    ) throws(RoutineStoreError) -> RoutineRecord {
        try requireLoaded()
        guard var routineRecord = routinesByRoutineID[routineID] else {
            throw .unknownRoutine(routineID)
        }
        change(&routineRecord)
        routineRecord.updatedAt = changeDate
        var changedRoutinesByRoutineID = routinesByRoutineID
        changedRoutinesByRoutineID[routineID] = routineRecord
        try saveAndKeep(changedRoutinesByRoutineID)
        publishChange(.routineChanged(routineRecord))
        return routineRecord
    }

    // Removes the routine. Its runs are ordinary jobs and are left alone: one still
    // working finishes as it would.
    public func delete(_ routineID: RoutineID) throws(RoutineStoreError) {
        try requireLoaded()
        guard routinesByRoutineID[routineID] != nil else {
            throw .unknownRoutine(routineID)
        }
        var changedRoutinesByRoutineID = routinesByRoutineID
        changedRoutinesByRoutineID[routineID] = nil
        try saveAndKeep(changedRoutinesByRoutineID)
        publishChange(.routineRemoved(routineID))
    }

    // Carries out a change the user made. Returns the routine as saved, or nil once
    // deleted.
    @discardableResult
    public func apply(_ routineChange: RoutineChange, at changeDate: Date) throws(RoutineStoreError) -> RoutineRecord? {
        switch routineChange {
        case .createFromChat(let title, let brief, let schedule, let userWords):
            let newRoutineRecord = RoutineRecord.fromChat(id: makeNewRoutineID(), title: title, brief: brief, schedule: schedule, userWords: userWords, createdAt: changeDate)
            try create(newRoutineRecord)
            return newRoutineRecord
        case .create(let title, let brief, let schedule, let autonomyLevel, let spendLimitPerTurnUSD, let activation, let createdFromTemplate):
            let newRoutineRecord = RoutineRecord(id: makeNewRoutineID(), title: title, brief: brief, schedule: schedule, autonomyLevel: autonomyLevel, spendLimitPerTurnUSD: spendLimitPerTurnUSD, activation: activation, createdFromTemplate: createdFromTemplate, createdAt: changeDate)
            try create(newRoutineRecord)
            return newRoutineRecord
        case .edit(let routineID, let title, let brief, let schedule, let autonomyLevel, let spendLimitPerTurnUSD):
            return try update(routineID, at: changeDate) { $0.edit(title: title, brief: brief, schedule: schedule, autonomyLevel: autonomyLevel, spendLimitPerTurnUSD: spendLimitPerTurnUSD, at: changeDate) }
        case .turnOn(let routineID):
            return try update(routineID, at: changeDate) { $0.turnOn(at: changeDate) }
        case .pauseByUser(let routineID):
            return try update(routineID, at: changeDate) { $0.activation = .paused(reason: .byUser) }
        case .delete(let routineID):
            try delete(routineID)
            return nil
        }
    }

    // Saves what a planner decision spends or pauses, onto the routine as it is now (the
    // plan was made a moment earlier; see `RoutineRecord.spendOccurrences` and
    // `pauseAfterConsecutiveFailedRuns`). `.start` spends its occurrence, forward only:
    // carry it out only once the run's job record is saved, as a second record of the
    // spent occurrence beside the job's own (so an unreadable job.json on the next launch
    // can't rerun it). Waits and `.none` save nothing.
    public func carryOut(_ decision: RoutineRunDecision, at changeDate: Date) throws(RoutineStoreError) {
        switch decision.action {
        case .none, .waitForSystemWake, .waitForNetwork:
            return
        case .start(let occurrence):
            try update(decision.routineID, at: changeDate) { $0.consumedThrough = max($0.consumedThrough, occurrence) }
        case .consume(let consumedOccurrence, let consumption):
            try update(decision.routineID, at: changeDate) { $0.spendOccurrences(through: consumedOccurrence, because: consumption) }
        case .pause(let consecutiveFailedRunCount, let failureStreakResetAtWhenPlanned):
            try update(decision.routineID, at: changeDate) {
                $0.pauseAfterConsecutiveFailedRuns(count: consecutiveFailedRunCount, failureStreakResetAtWhenPlanned: failureStreakResetAtWhenPlanned)
            }
        }
    }

    // MARK: Disk

    // Reads the file in the current format; any other version is refused rather than
    // guessed at.
    static func decodeRoutinesFile(from routinesFileData: Data) throws -> [RoutineRecord] {
        // Checked before decoding the rest: a newer format may not decode as this one, and
        // must not be read as if it did.
        struct SchemaVersionOnly: Decodable {
            let schemaVersion: Int
        }
        let routinesFileDecoder = JSONDecoder()
        let storedSchemaVersion = try routinesFileDecoder.decode(SchemaVersionOnly.self, from: routinesFileData).schemaVersion
        guard storedSchemaVersion == currentSchemaVersion else {
            throw UnsupportedSchemaVersionError(storedSchemaVersion: storedSchemaVersion)
        }
        return try routinesFileDecoder.decode(RoutinesFile.self, from: routinesFileData).routines
    }

    struct UnsupportedSchemaVersionError: Error, CustomStringConvertible {
        let storedSchemaVersion: Int

        var description: String {
            "Routines schema version \(storedSchemaVersion) isn't supported (this version reads \(RoutineStore.currentSchemaVersion))"
        }
    }

    private func requireLoaded() throws(RoutineStoreError) {
        switch loadState {
        case .loaded:
            return
        case .notLoaded:
            throw .routinesNotLoaded
        case .off(let fileError):
            throw fileError
        }
    }

    private func saveAndKeep(_ changedRoutinesByRoutineID: [RoutineID: RoutineRecord]) throws(RoutineStoreError) {
        let routinesFileEncoder = JSONEncoder()
        // Readable and stable on disk, like the job records. Dates keep the default
        // encoding (seconds as a number), which round-trips exactly.
        routinesFileEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let routinesInFileOrder = changedRoutinesByRoutineID.values.sorted { $0.id.uuid.uuidString < $1.id.uuid.uuidString }
        do {
            let routinesFileData = try routinesFileEncoder.encode(RoutinesFile(schemaVersion: Self.currentSchemaVersion, routines: routinesInFileOrder))
            try FileManager.default.createDirectory(at: routinesFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try routinesFileData.write(to: routinesFileURL, options: .atomic)
        } catch {
            let saveError = RoutineStoreError.saveFailed(detail: error.localizedDescription)
            turnOff(saveError)
            throw saveError
        }
        routinesByRoutineID = changedRoutinesByRoutineID
    }
}

import Foundation
import Testing
@testable import OpenClickyCore

struct RoutineStoreTests {
    private let creationDate = Date(timeIntervalSince1970: 1_800_000_000.25)

    private func makeTemporaryFolderURL() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "openclicky-routine-store-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func routinesFileURL(in storeFolderURL: URL) -> URL {
        storeFolderURL.appending(path: RoutineStore.routinesFileName, directoryHint: .notDirectory)
    }

    private func makeRoutine(title: String = "Morning briefing", activation: RoutineActivation = .awaitingConfirmation) throws -> RoutineRecord {
        RoutineRecord(
            id: RoutineID(uuid: UUID()),
            title: title,
            brief: "Summarise the news on renewable energy.",
            schedule: .weekdays(at: try #require(RoutineTimeOfDay(hour: 7, minute: 45))),
            autonomyLevel: .denyAndCarryOn,
            activation: activation,
            createdAt: creationDate
        )
    }

    @Test func routinesSurviveAReloadExactly() async throws {
        let storeFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: storeFolderURL) }
        let store = RoutineStore(rootDirectoryURL: storeFolderURL)
        try await store.loadRoutinesFromDisk()
        #expect(await store.routinesOldestFirst().isEmpty)

        let briefingRoutine = try makeRoutine()
        let hourlyRoutine = RoutineRecord(
            id: RoutineID(uuid: UUID()),
            title: "Inbox check",
            brief: "Check the feed.",
            schedule: .everyHours(try #require(RoutineHourInterval(hours: 2))),
            autonomyLevel: .askEachTime,
            activation: .enabled,
            createdAt: creationDate.addingTimeInterval(60)
        )
        try await store.create(briefingRoutine)
        try await store.create(hourlyRoutine)
        let pausedRoutine = try await store.update(hourlyRoutine.id, at: creationDate.addingTimeInterval(120)) { routineRecord in
            routineRecord.activation = .paused(reason: .afterConsecutiveFailedRuns(count: 3))
            routineRecord.consumedThrough = creationDate.addingTimeInterval(90)
        }
        #expect(pausedRoutine.updatedAt == creationDate.addingTimeInterval(120))

        let reloadedStore = RoutineStore(rootDirectoryURL: storeFolderURL)
        try await reloadedStore.loadRoutinesFromDisk()
        #expect(await reloadedStore.routinesOldestFirst() == [briefingRoutine, pausedRoutine])

        try await reloadedStore.delete(briefingRoutine.id)
        let storeAfterDelete = RoutineStore(rootDirectoryURL: storeFolderURL)
        try await storeAfterDelete.loadRoutinesFromDisk()
        #expect(await storeAfterDelete.routinesOldestFirst() == [pausedRoutine])
    }

    // Fail closed: a file that can't be read turns routines off with the reason and is
    // never written over, so a bad read can't lose what the user set up.
    @Test func anUnreadableFileIsALoadFailureAndIsNeverOverwritten() async throws {
        let storeFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: storeFolderURL) }
        try FileManager.default.createDirectory(at: storeFolderURL, withIntermediateDirectories: true)
        let unreadableFileContents = [
            Data("not json".utf8),
            Data(#"{"schemaVersion":2,"routines":[]}"#.utf8),
            Data(#"{"schemaVersion":1,"routines":[{"title":"missing everything else"}]}"#.utf8),
        ]
        for unreadableFileData in unreadableFileContents {
            try unreadableFileData.write(to: routinesFileURL(in: storeFolderURL))
            let store = RoutineStore(rootDirectoryURL: storeFolderURL)
            await #expect(throws: RoutineStoreError.self) {
                try await store.loadRoutinesFromDisk()
            }
            #expect(await store.routinesOldestFirst().isEmpty)
            let routine = try makeRoutine()
            do {
                try await store.create(routine)
                Issue.record("A store that couldn't read its file must refuse changes")
            } catch {
                guard case .couldNotReadRoutinesFile = error else {
                    Issue.record("Expected the read failure, got \(error)")
                    continue
                }
            }
            #expect(try Data(contentsOf: routinesFileURL(in: storeFolderURL)) == unreadableFileData)
        }
    }

    @Test func aRoutineListedTwiceIsALoadFailure() async throws {
        let storeFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: storeFolderURL) }
        let routine = try makeRoutine()
        try FileManager.default.createDirectory(at: storeFolderURL, withIntermediateDirectories: true)
        let duplicatedFileData = try JSONEncoder().encode(RoutineStore.RoutinesFile(schemaVersion: RoutineStore.currentSchemaVersion, routines: [routine, routine]))
        try duplicatedFileData.write(to: routinesFileURL(in: storeFolderURL))
        await #expect(throws: RoutineStoreError.self) {
            try await RoutineStore(rootDirectoryURL: storeFolderURL).loadRoutinesFromDisk()
        }
    }

    // Before the file has been read, saving could overwrite routines the store doesn't
    // know about.
    @Test func changesBeforeLoadingAreRefused() async throws {
        let storeFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: storeFolderURL) }
        let store = RoutineStore(rootDirectoryURL: storeFolderURL)
        await #expect(throws: RoutineStoreError.routinesNotLoaded) {
            try await store.create(try makeRoutine())
        }
        #expect(!FileManager.default.fileExists(atPath: routinesFileURL(in: storeFolderURL).path))
    }

    // A change that can't be saved didn't happen (nothing in memory, no change published),
    // and turns routines off: everything after it is refused.
    @Test func aChangeThatCantBeSavedChangesNothing() async throws {
        let storeFolderURL = makeTemporaryFolderURL()
        let (publishedChangeStream, publishedChangeContinuation) = AsyncStream.makeStream(of: RoutineStoreChange.self)
        let store = RoutineStore(rootDirectoryURL: storeFolderURL) { publishedChangeContinuation.yield($0) }
        try await store.loadRoutinesFromDisk()
        let routine = try makeRoutine()
        try await store.create(routine)
        let readAndListOnlyPermissions: Int16 = 0o500
        let fullOwnerPermissions: Int16 = 0o700
        try FileManager.default.setAttributes([.posixPermissions: readAndListOnlyPermissions], ofItemAtPath: storeFolderURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: storeFolderURL.path)
            try? FileManager.default.removeItem(at: storeFolderURL)
        }
        do {
            try await store.update(routine.id, at: creationDate.addingTimeInterval(60)) { $0.activation = .enabled }
            Issue.record("Saving into a read-only folder should fail")
        } catch {
            guard case .saveFailed = error else {
                Issue.record("Expected a save failure, got \(error)")
                return
            }
        }
        #expect(await store.routine(for: routine.id) == routine)
        // Routines are now off until the next launch, even once the folder is writable.
        try FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: storeFolderURL.path)
        do {
            try await store.delete(routine.id)
            Issue.record("Changes after a failed save should be refused")
        } catch {
            #expect(error.isFailureOfTheRoutinesFile)
        }
        await #expect(throws: RoutineStoreError.self) { try await store.routinesToPlan() }

        var publishedChanges: [RoutineStoreChange] = []
        for await change in publishedChangeStream {
            publishedChanges.append(change)
            if case .routinesTurnedOff = change { break }
        }
        #expect(publishedChanges.count == 3)
        #expect(Array(publishedChanges.prefix(2)) == [.routinesLoaded([]), .routineChanged(routine)])
        guard case .routinesTurnedOff(.saveFailed)? = publishedChanges.last else {
            Issue.record("Expected routines turned off by the failed save, got \(publishedChanges)")
            return
        }
    }

    @Test func newRoutineIDsNeverShareAShortID() async throws {
        let storeFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: storeFolderURL) }
        let store = RoutineStore(rootDirectoryURL: storeFolderURL)
        try await store.loadRoutinesFromDisk()
        let existingRoutine = try makeRoutine()
        try await store.create(existingRoutine)
        // The first candidate repeats the existing routine's UUID, so it shares its short id.
        var candidateUUIDs = [existingRoutine.id.uuid, UUID()]
        let newRoutineID = await store.makeNewRoutineID { candidateUUIDs.removeFirst() }
        #expect(newRoutineID.shortID != existingRoutine.id.shortID)
    }

    // routines.json lives in the jobs store folder, whose other items are job record
    // folders; the job store must not report it as an unreadable job.
    @Test func theJobStoreSkipsTheRoutinesFile() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let storeFolderURL = temporaryFolderURL.appending(path: "store", directoryHint: .isDirectory)
        let routineStore = RoutineStore(rootDirectoryURL: storeFolderURL)
        try await routineStore.loadRoutinesFromDisk()
        try await routineStore.create(try makeRoutine())
        let jobStore = JobStore(rootDirectoryURL: storeFolderURL, agentFolderURL: temporaryFolderURL.appending(path: "agent", directoryHint: .isDirectory))
        #expect(try await jobStore.loadRecordsFromDisk().isEmpty)
    }
}

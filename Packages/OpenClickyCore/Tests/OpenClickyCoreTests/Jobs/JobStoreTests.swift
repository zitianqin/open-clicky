import Darwin
import Foundation
import Testing
@testable import OpenClickyCore

struct JobStoreTests {
    // Says which recorded processes are alive, so no real process is involved.
    struct FakeProcessLivenessChecker: JobProcessLivenessChecking {
        let runningProcessIdentities: Set<JobProcessIdentity>

        func isProcessRunning(_ processIdentity: JobProcessIdentity) -> Bool {
            runningProcessIdentities.contains(processIdentity)
        }
    }

    private let liveLeftoverProcess = JobProcessIdentity(processIdentifier: 4242, startTimeMicrosecondsSince1970: 1_700_000_000_000_000, processGroupID: 4242)
    private let exitedProcess = JobProcessIdentity(processIdentifier: 4343, startTimeMicrosecondsSince1970: 1_700_000_000_000_001, processGroupID: 4343)
    private let creationDate = Date(timeIntervalSince1970: 1_800_000_000.25)

    private func makeTemporaryFolderURL() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "openclicky-job-store-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func agentFolderURL(in temporaryFolderURL: URL) -> URL {
        temporaryFolderURL.appending(path: "agent", directoryHint: .isDirectory)
    }

    private func recordFolderURL(of jobID: JobID, in temporaryFolderURL: URL) -> URL {
        temporaryFolderURL.appending(path: "store/\(jobID.uuid.uuidString)", directoryHint: .isDirectory)
    }

    private func makeRecord(in temporaryFolderURL: URL, title: String = "Trip plan", createdAt: Date? = nil) throws -> JobRecord {
        let jobID = JobID(uuid: UUID())
        _ = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: title, inAgentFolder: agentFolderURL(in: temporaryFolderURL))
        return JobRecord(
            id: jobID,
            title: title,
            brief: "Plan three days in Kyoto.",
            agentKind: .claudeCode,
            modelIdentifier: "sonnet",
            createdAt: createdAt ?? creationDate
        )
    }

    private func makeStore(in temporaryFolderURL: URL, runningProcessIdentities: Set<JobProcessIdentity> = []) -> JobStore {
        JobStore(
            rootDirectoryURL: temporaryFolderURL.appending(path: "store", directoryHint: .isDirectory),
            agentFolderURL: agentFolderURL(in: temporaryFolderURL),
            processLivenessChecker: FakeProcessLivenessChecker(runningProcessIdentities: runningProcessIdentities)
        )
    }

    // Crash state for a working job: started, with `sessionProcess` as given.
    private func startWorking(_ jobRecord: JobRecord, recordedProcess: JobProcessIdentity?, in store: JobStore) async throws {
        try await store.create(jobRecord)
        try await store.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: creationDate)
        try await store.claimSession(for: jobRecord.id)
        if let recordedProcess {
            try await store.recordSessionProcess(recordedProcess, for: jobRecord.id)
            try await store.applyLifecycleEvent(.sessionStarted, to: jobRecord.id, at: creationDate)
        }
    }

    @Test func recordsSurviveAReloadExactly() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        var jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        #expect(try await store.loadRecordsFromDisk().isEmpty)
        try await store.create(jobRecord)

        let workspace = try await store.workspace(for: jobRecord.id)
        let planFilePath = workspace.outputFolderURL.appending(path: "plan.md").path
        let approvalRequest = JobApprovalRequest(
            requestID: "r1", toolName: "Write", displayName: "Write", inputSummary: "output/plan.md",
            toolInput: .object(["file_path": .string(planFilePath), "content": .string("# Plan")]),
            target: .files(paths: [planFilePath])
        )
        try await store.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: creationDate)
        try await store.applyLifecycleEvent(.sessionStarted, to: jobRecord.id, at: creationDate)
        try await store.applyLifecycleEvent(.approvalRequested(approvalRequest), to: jobRecord.id, at: creationDate)
        jobRecord = try await store.update(jobRecord.id) { jobRecord in
            do throws(JobApprovalGrantError) {
                try jobRecord.addApprovalGrant(coveringExactly: approvalRequest, in: workspace, pathResolver: FakeJobFileSystemPathResolver())
            } catch {
                Issue.record("A write inside the job folder should be grantable: \(error)")
            }
            jobRecord.isDismissed = true
            jobRecord.planSteps = [JobPlanStep(text: "Find hotels", status: .inProgress)]
            jobRecord.usage = JobUsage(inputTokens: 10, outputTokens: 20, cachedInputTokens: 5, estimatedCostUSD: Decimal(string: "0.000320"))
            jobRecord.latestFinalMessage = JobFinalMessage(spokenSummary: "Done.", details: "Three days.", outputFiles: ["output/plan.md"])
        }

        let reloadedStore = makeStore(in: temporaryFolderURL)
        #expect(try await reloadedStore.loadRecordsFromDisk().isEmpty)
        #expect(await reloadedStore.record(for: jobRecord.id) == jobRecord)
    }

    @Test func illegalTransitionsAreTypedAndChangeNothing() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)

        await #expect(throws: JobStoreError.illegalTransition(.illegalTransition(from: .queued, event: .sessionStarted))) {
            try await store.applyLifecycleEvent(.sessionStarted, to: jobRecord.id, at: creationDate)
        }
        #expect(await store.record(for: jobRecord.id) == jobRecord)
    }

    @Test func aFailedSaveIsATypedError() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)
        let recordFolderURL = recordFolderURL(of: jobRecord.id, in: temporaryFolderURL)
        let readAndListOnlyPermissions: Int16 = 0o500
        let fullOwnerPermissions: Int16 = 0o700
        try FileManager.default.setAttributes([.posixPermissions: readAndListOnlyPermissions], ofItemAtPath: recordFolderURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: recordFolderURL.path)
            try? FileManager.default.removeItem(at: temporaryFolderURL)
        }

        do {
            try await store.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: creationDate)
            Issue.record("Saving into a read-only folder should fail")
        } catch {
            guard case .saveFailed(let failedJobID, _) = error else {
                Issue.record("Expected saveFailed, got \(error)")
                return
            }
            #expect(failedJobID == jobRecord.id)
        }
        // The in-memory record keeps the change, so the card can show the job failing.
        #expect(await store.record(for: jobRecord.id)?.lifecycleState == .starting)
    }

    @Test func unreadableRecordsAreReportedNotDropped() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let goodRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(goodRecord)

        let storeFolderURL = temporaryFolderURL.appending(path: "store", directoryHint: .isDirectory)
        let corruptRecordFolderURL = storeFolderURL.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: corruptRecordFolderURL, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: corruptRecordFolderURL.appending(path: JobStore.recordFileName))

        let newerRecordFolderURL = storeFolderURL.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: newerRecordFolderURL, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion": 99}"#.utf8).write(to: newerRecordFolderURL.appending(path: JobStore.recordFileName))

        let reloadedStore = makeStore(in: temporaryFolderURL)
        let loadFailures = try await reloadedStore.loadRecordsFromDisk()
        #expect(Set(loadFailures.map(\.recordFolderURL.lastPathComponent)) == [corruptRecordFolderURL.lastPathComponent, newerRecordFolderURL.lastPathComponent])
        #expect(loadFailures.contains { $0.detail.contains("schema version 99") })
        #expect(await reloadedStore.record(for: goodRecord.id) == goodRecord)
    }

    // Regression for stage 0: two processes resuming one session both "succeed" and a
    // turn is silently lost. The store refuses the second one.
    @Test func aSessionCanBeClaimedByOneProcessAtATime() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)

        await #expect(throws: JobStoreError.sessionNotClaimed(jobRecord.id)) {
            try await store.recordSessionProcess(exitedProcess, for: jobRecord.id)
        }
        try await store.claimSession(for: jobRecord.id)
        await #expect(throws: JobStoreError.sessionInUse(jobRecord.id)) {
            try await store.claimSession(for: jobRecord.id)
        }
        try await store.recordSessionProcess(exitedProcess, for: jobRecord.id)
        #expect(await store.record(for: jobRecord.id)?.sessionProcess == .running(exitedProcess))
        await #expect(throws: JobStoreError.sessionInUse(jobRecord.id)) {
            try await store.deleteJob(jobRecord.id)
        }

        try await store.releaseSession(for: jobRecord.id)
        #expect(await store.record(for: jobRecord.id)?.sessionProcess == nil)
        try await store.claimSession(for: jobRecord.id)
    }

    @Test func aLiveProcessFromAnEarlierLaunchBlocksTheSessionUntilItIsGone() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let leftoverJobRecord = try makeRecord(in: temporaryFolderURL, title: "Leftover")
        let exitedJobRecord = try makeRecord(in: temporaryFolderURL, title: "Exited")
        let cancellingJobRecord = try makeRecord(in: temporaryFolderURL, title: "Cancelling")

        // The earlier launch: three jobs working when the app crashed.
        let crashedStore = makeStore(in: temporaryFolderURL)
        try await startWorking(leftoverJobRecord, recordedProcess: liveLeftoverProcess, in: crashedStore)
        try await startWorking(exitedJobRecord, recordedProcess: exitedProcess, in: crashedStore)
        try await crashedStore.create(cancellingJobRecord)
        for event in [JobLifecycleEvent.slotGranted, .sessionStarted, .cancelRequested] {
            try await crashedStore.applyLifecycleEvent(event, to: cancellingJobRecord.id, at: creationDate)
        }

        let relaunchedStore = makeStore(in: temporaryFolderURL, runningProcessIdentities: [liveLeftoverProcess])
        #expect(try await relaunchedStore.loadRecordsFromDisk().isEmpty)
        #expect(await relaunchedStore.leftoverProcessesFromEarlierLaunch() == [JobLeftoverProcess(jobID: leftoverJobRecord.id, processIdentity: liveLeftoverProcess)])

        let recoveryDate = creationDate.addingTimeInterval(60)
        #expect(await relaunchedStore.finishLaunchRecovery(at: recoveryDate).isEmpty)
        let recoveredLeftoverRecord = try #require(await relaunchedStore.record(for: leftoverJobRecord.id))
        let recoveredExitedRecord = try #require(await relaunchedStore.record(for: exitedJobRecord.id))
        let interruptedWhileWorking = JobLifecycleState.finished(outcome: .interrupted(reason: .appStoppedWhileAgentWasWorking))
        #expect(recoveredLeftoverRecord.lifecycleState == interruptedWhileWorking)
        #expect(recoveredLeftoverRecord.updatedAt == recoveryDate)
        #expect(recoveredExitedRecord.lifecycleState == interruptedWhileWorking)
        #expect(await relaunchedStore.record(for: cancellingJobRecord.id)?.lifecycleState == .finished(outcome: .cancelled))

        // The exited process no longer counts; the live one still holds its session.
        #expect(recoveredExitedRecord.sessionProcess == nil)
        try await relaunchedStore.claimSession(for: exitedJobRecord.id)
        #expect(recoveredLeftoverRecord.sessionProcess == .running(liveLeftoverProcess))
        await #expect(throws: JobStoreError.sessionInUse(leftoverJobRecord.id)) {
            try await relaunchedStore.claimSession(for: leftoverJobRecord.id)
        }
    }

    // A spawn was in progress when the app crashed, and no process was recorded: an agent
    // nobody tracks may be on the session, so resuming needs the user's confirmation.
    @Test func aSpawnInProgressAtACrashIsInterruptedPendingConfirmation() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let crashedStore = makeStore(in: temporaryFolderURL)
        try await startWorking(jobRecord, recordedProcess: nil, in: crashedStore)

        let relaunchedStore = makeStore(in: temporaryFolderURL)
        #expect(try await relaunchedStore.loadRecordsFromDisk().isEmpty)
        #expect(await relaunchedStore.record(for: jobRecord.id)?.sessionProcess == .spawnInProgress)
        // Before recovery the marker holds the session.
        await #expect(throws: JobStoreError.sessionInUse(jobRecord.id)) {
            try await relaunchedStore.claimSession(for: jobRecord.id)
        }
        #expect(await relaunchedStore.leftoverProcessesFromEarlierLaunch().isEmpty)

        #expect(await relaunchedStore.finishLaunchRecovery(at: creationDate).isEmpty)
        let recoveredRecord = try #require(await relaunchedStore.record(for: jobRecord.id))
        #expect(recoveredRecord.lifecycleState == .finished(outcome: .interrupted(reason: .appStoppedWhileStartingAgent)))
        #expect(recoveredRecord.sessionProcess == nil)
        // Once the user confirms, the job can be resumed.
        try await relaunchedStore.applyLifecycleEvent(.resumeRequested, to: jobRecord.id, at: creationDate)
    }

    // One record that can't be saved doesn't stop the others from being recovered.
    @Test func launchRecoveryRecoversEveryRecordAndReportsEverySaveFailure() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        let unsavableJobRecord = try makeRecord(in: temporaryFolderURL, title: "Unsavable", createdAt: creationDate)
        let savableJobRecord = try makeRecord(in: temporaryFolderURL, title: "Savable", createdAt: creationDate.addingTimeInterval(1))
        let crashedStore = makeStore(in: temporaryFolderURL)
        try await startWorking(unsavableJobRecord, recordedProcess: exitedProcess, in: crashedStore)
        try await startWorking(savableJobRecord, recordedProcess: exitedProcess, in: crashedStore)

        let unsavableRecordFolderURL = recordFolderURL(of: unsavableJobRecord.id, in: temporaryFolderURL)
        let readAndListOnlyPermissions: Int16 = 0o500
        let fullOwnerPermissions: Int16 = 0o700
        try FileManager.default.setAttributes([.posixPermissions: readAndListOnlyPermissions], ofItemAtPath: unsavableRecordFolderURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: unsavableRecordFolderURL.path)
            try? FileManager.default.removeItem(at: temporaryFolderURL)
        }

        let relaunchedStore = makeStore(in: temporaryFolderURL)
        #expect(try await relaunchedStore.loadRecordsFromDisk().isEmpty)
        let saveFailures = await relaunchedStore.finishLaunchRecovery(at: creationDate)
        #expect(saveFailures.count == 1)
        guard case .saveFailed(let failedJobID, _) = saveFailures.first else {
            Issue.record("Expected one saveFailed, got \(saveFailures)")
            return
        }
        #expect(failedJobID == unsavableJobRecord.id)

        let interruptedWhileWorking = JobLifecycleState.finished(outcome: .interrupted(reason: .appStoppedWhileAgentWasWorking))
        #expect(await relaunchedStore.record(for: unsavableJobRecord.id)?.lifecycleState == interruptedWhileWorking)
        let reloadedStore = makeStore(in: temporaryFolderURL)
        #expect(try await reloadedStore.loadRecordsFromDisk().isEmpty)
        #expect(await reloadedStore.record(for: savableJobRecord.id)?.lifecycleState == interruptedWhileWorking)
    }

    @Test func deletingAJobRemovesItsRecordAndWorkspace() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)
        let workspace = try await store.workspace(for: jobRecord.id)
        #expect(workspace.isFolderPresent)

        try await store.deleteJob(jobRecord.id)
        #expect(!workspace.isFolderPresent)
        #expect(await store.record(for: jobRecord.id) == nil)
        let reloadedStore = makeStore(in: temporaryFolderURL)
        #expect(try await reloadedStore.loadRecordsFromDisk().isEmpty)
        #expect(await reloadedStore.recordsMostRecentFirst().isEmpty)
    }

    // A crafted or damaged record must not point the store at anything outside the agent
    // folder: neither by the name it holds, nor by a link put where its folder was.
    @Test func aCraftedRecordCannotReachOutsideTheAgentFolder() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let fileManager = FileManager.default
        let unrelatedFolderURL = temporaryFolderURL.appending(path: "Documents", directoryHint: .isDirectory)
        let unrelatedFileURL = unrelatedFolderURL.appending(path: "taxes.pdf")
        try fileManager.createDirectory(at: unrelatedFolderURL, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: unrelatedFileURL)

        let craftedNameRecord = try makeRecord(in: temporaryFolderURL, title: "Crafted name")
        let linkedFolderRecord = try makeRecord(in: temporaryFolderURL, title: "Linked folder")
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(craftedNameRecord)
        try await store.create(linkedFolderRecord)

        // Edit job.json on disk to name a folder outside the agent folder.
        let craftedRecordFileURL = recordFolderURL(of: craftedNameRecord.id, in: temporaryFolderURL).appending(path: JobStore.recordFileName)
        var craftedRecordObject = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: craftedRecordFileURL)) as? [String: Any])
        craftedRecordObject["workspaceFolderName"] = "../Documents"
        try JSONSerialization.data(withJSONObject: craftedRecordObject).write(to: craftedRecordFileURL)

        // Replace the other job's folder with a link to the unrelated folder.
        let linkedWorkspaceFolderURL = try await store.workspace(for: linkedFolderRecord.id).folderURL
        try fileManager.removeItem(at: linkedWorkspaceFolderURL)
        try fileManager.createSymbolicLink(at: linkedWorkspaceFolderURL, withDestinationURL: unrelatedFolderURL)

        let reloadedStore = makeStore(in: temporaryFolderURL)
        #expect(try await reloadedStore.loadRecordsFromDisk().isEmpty)
        for jobID in [craftedNameRecord.id, linkedFolderRecord.id] {
            await #expect(throws: JobStoreError.self) {
                try await reloadedStore.workspace(for: jobID)
            }
            do {
                try await reloadedStore.deleteJob(jobID)
                Issue.record("Deleting job \(jobID) should be refused")
            } catch {
                guard case .workspaceFolderDoesNotBelongToJob = error else {
                    Issue.record("Expected workspaceFolderDoesNotBelongToJob, got \(error)")
                    continue
                }
            }
        }
        #expect(try Data(contentsOf: unrelatedFileURL) == Data("keep".utf8))
    }

    // Migration rule: a field added after the first format is optional, so a record
    // written before it existed still loads.
    @Test func recordsWrittenBeforeAFieldWasAddedStillLoad() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)

        let recordFileURL = recordFolderURL(of: jobRecord.id, in: temporaryFolderURL).appending(path: JobStore.recordFileName)
        var olderRecordObject = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: recordFileURL)) as? [String: Any])
        olderRecordObject["dismissed"] = nil
        try JSONSerialization.data(withJSONObject: olderRecordObject).write(to: recordFileURL)

        let reloadedStore = makeStore(in: temporaryFolderURL)
        #expect(try await reloadedStore.loadRecordsFromDisk().isEmpty)
        let reloadedRecord = try #require(await reloadedStore.record(for: jobRecord.id))
        #expect(!reloadedRecord.isDismissed)
        #expect(reloadedRecord.workspaceFolderName == jobRecord.workspaceFolderName)
    }

    @Test func claudeSessionIDsAreDerivedFromTheJobID() throws {
        let jobID = JobID(uuid: try #require(UUID(uuidString: "00000000-0000-4000-8000-00000000000A")))
        let jobRecord = JobRecord(id: jobID, title: "t", brief: "b", agentKind: .claudeCode, modelIdentifier: "sonnet", createdAt: creationDate)
        #expect(jobRecord.claudeSessionID == "00000000-0000-4000-8000-00000000000a")
        #expect(jobRecord.codexThreadID == nil)
    }

    @Test func recentRecordsAreTheMostRecentlyChangedFirst() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let store = makeStore(in: temporaryFolderURL)
        let olderRecord = try makeRecord(in: temporaryFolderURL, title: "Older", createdAt: creationDate)
        let newerRecord = try makeRecord(in: temporaryFolderURL, title: "Newer", createdAt: creationDate.addingTimeInterval(10))
        try await store.create(olderRecord)
        try await store.create(newerRecord)
        #expect(await store.recordsMostRecentFirst().map(\.title) == ["Newer", "Older"])

        // Changing the older job moves it to the top.
        try await store.applyLifecycleEvent(.cancelRequested, to: olderRecord.id, at: creationDate.addingTimeInterval(20))
        #expect(await store.recordsMostRecentFirst().map(\.title) == ["Older", "Newer"])
    }

    @Test func newJobIDsNeverReuseAStoredShortID() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let store = makeStore(in: temporaryFolderURL)
        let storedRecord = try makeRecord(in: temporaryFolderURL)
        try await store.create(storedRecord)

        // Same first 40 bits as the stored job, so the same short id.
        var collidingUUIDBytes = storedRecord.id.uuid.uuid
        collidingUUIDBytes.15 ^= 0xFF
        let collidingUUID = UUID(uuid: collidingUUIDBytes)
        let distinctUUID = UUID()
        #expect(JobID(uuid: collidingUUID).shortID == storedRecord.id.shortID)

        var candidateUUIDs = [collidingUUID, distinctUUID]
        let newJobID = await store.makeNewJobID { candidateUUIDs.removeFirst() }
        #expect(newJobID == JobID(uuid: distinctUUID))
    }

    @Test func shortIDsAreEightLowercaseBase32Characters() throws {
        let jobID = JobID(uuid: try #require(UUID(uuidString: "FFFFFFFF-FF00-4000-8000-000000000000")))
        #expect(jobID.shortID.rawValue == "77777777")
        #expect(JobID(uuid: try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000000"))).shortID.rawValue == "aaaaaaaa")
        #expect(JobShortID(parsing: "77777777") == jobID.shortID)
        #expect(JobShortID(parsing: "ABCDEFGH")?.rawValue == "abcdefgh")
        #expect(JobShortID(parsing: "abcdefg1") == nil)
        #expect(JobShortID(parsing: "abcdefg") == nil)
    }

    @Test func theSystemCheckerRecognisesThisProcessAndRejectsAReusedID() throws {
        let thisProcessIdentity = try #require(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: getpid()))
        #expect(thisProcessIdentity.processGroupID == getpgrp())
        #expect(SystemJobProcessLivenessChecker().isProcessRunning(thisProcessIdentity))
        let sameIDOtherStartTime = JobProcessIdentity(
            processIdentifier: thisProcessIdentity.processIdentifier,
            startTimeMicrosecondsSince1970: thisProcessIdentity.startTimeMicrosecondsSince1970 - 1,
            processGroupID: thisProcessIdentity.processGroupID
        )
        #expect(!SystemJobProcessLivenessChecker().isProcessRunning(sameIDOtherStartTime))
    }
}

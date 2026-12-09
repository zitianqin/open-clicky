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

    private let liveLeftoverProcess = JobProcessIdentity(processIdentifier: 4242, startTimeMicrosecondsSince1970: 1_700_000_000_000_000)
    private let exitedProcess = JobProcessIdentity(processIdentifier: 4343, startTimeMicrosecondsSince1970: 1_700_000_000_000_001)
    private let creationDate = Date(timeIntervalSince1970: 1_800_000_000.25)

    private func makeTemporaryFolderURL() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "openclicky-job-store-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func makeRecord(in temporaryFolderURL: URL, title: String = "Trip plan", createdAt: Date? = nil) throws -> JobRecord {
        let jobID = JobID(uuid: UUID())
        let workspace = try JobWorkspaceLayout.createWorkspace(
            forJobID: jobID,
            title: title,
            inAgentFolder: temporaryFolderURL.appending(path: "agent", directoryHint: .isDirectory)
        )
        return JobRecord(
            id: jobID,
            title: title,
            brief: "Plan three days in Kyoto.",
            agentKind: .claudeCode,
            modelIdentifier: "sonnet",
            workspaceFolderURL: workspace.folderURL,
            cliSessionID: jobID.uuid.uuidString,
            createdAt: createdAt ?? creationDate
        )
    }

    private func makeStore(in temporaryFolderURL: URL, runningProcessIdentities: Set<JobProcessIdentity> = []) -> JobStore {
        JobStore(
            rootDirectoryURL: temporaryFolderURL.appending(path: "store", directoryHint: .isDirectory),
            processLivenessChecker: FakeProcessLivenessChecker(runningProcessIdentities: runningProcessIdentities)
        )
    }

    @Test func recordsSurviveAReloadExactly() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        var jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        #expect(try await store.loadRecordsFromDisk().isEmpty)
        try await store.create(jobRecord)

        let approvalRequest = JobApprovalRequest(requestID: "r1", toolName: "Bash", displayName: "Bash", inputSummary: "ls", target: .command(commandLine: "ls", workingDirectoryPath: nil))
        try await store.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: creationDate)
        try await store.applyLifecycleEvent(.sessionStarted, to: jobRecord.id, at: creationDate)
        try await store.applyLifecycleEvent(.approvalRequested(approvalRequest), to: jobRecord.id, at: creationDate)
        jobRecord = try await store.update(jobRecord.id) { jobRecord in
            jobRecord.addApprovalGrant(JobApprovalGrant(coveringExactly: approvalRequest))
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
        let recordFolderURL = temporaryFolderURL.appending(path: "store/\(jobRecord.id.uuid.uuidString)", directoryHint: .isDirectory)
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
        #expect(await store.record(for: jobRecord.id)?.runningProcess == exitedProcess)
        await #expect(throws: JobStoreError.sessionInUse(jobRecord.id)) {
            try await store.deleteJob(jobRecord.id)
        }

        try await store.releaseSession(for: jobRecord.id)
        #expect(await store.record(for: jobRecord.id)?.runningProcess == nil)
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
        for (jobRecord, processIdentity) in [(leftoverJobRecord, liveLeftoverProcess), (exitedJobRecord, exitedProcess)] {
            try await crashedStore.create(jobRecord)
            try await crashedStore.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: creationDate)
            try await crashedStore.applyLifecycleEvent(.sessionStarted, to: jobRecord.id, at: creationDate)
            try await crashedStore.claimSession(for: jobRecord.id)
            try await crashedStore.recordSessionProcess(processIdentity, for: jobRecord.id)
        }
        try await crashedStore.create(cancellingJobRecord)
        for event in [JobLifecycleEvent.slotGranted, .sessionStarted, .cancelRequested] {
            try await crashedStore.applyLifecycleEvent(event, to: cancellingJobRecord.id, at: creationDate)
        }

        let relaunchedStore = makeStore(in: temporaryFolderURL, runningProcessIdentities: [liveLeftoverProcess])
        #expect(try await relaunchedStore.loadRecordsFromDisk().isEmpty)
        #expect(await relaunchedStore.leftoverProcessesFromEarlierLaunch() == [JobLeftoverProcess(jobID: leftoverJobRecord.id, processIdentity: liveLeftoverProcess)])

        let recoveryDate = creationDate.addingTimeInterval(60)
        try await relaunchedStore.finishLaunchRecovery(at: recoveryDate)
        let recoveredLeftoverRecord = try #require(await relaunchedStore.record(for: leftoverJobRecord.id))
        let recoveredExitedRecord = try #require(await relaunchedStore.record(for: exitedJobRecord.id))
        #expect(recoveredLeftoverRecord.lifecycleState == .finished(outcome: .interrupted))
        #expect(recoveredLeftoverRecord.updatedAt == recoveryDate)
        #expect(recoveredExitedRecord.lifecycleState == .finished(outcome: .interrupted))
        #expect(await relaunchedStore.record(for: cancellingJobRecord.id)?.lifecycleState == .finished(outcome: .cancelled))

        // The exited process no longer counts; the live one still holds its session.
        #expect(recoveredExitedRecord.runningProcess == nil)
        try await relaunchedStore.claimSession(for: exitedJobRecord.id)
        #expect(recoveredLeftoverRecord.runningProcess == liveLeftoverProcess)
        await #expect(throws: JobStoreError.sessionInUse(leftoverJobRecord.id)) {
            try await relaunchedStore.claimSession(for: leftoverJobRecord.id)
        }
    }

    @Test func deletingAJobRemovesItsRecordAndWorkspace() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)

        try await store.deleteJob(jobRecord.id)
        #expect(!JobWorkspace(folderURL: jobRecord.workspaceFolderURL).isFolderPresent)
        #expect(await store.record(for: jobRecord.id) == nil)
        let reloadedStore = makeStore(in: temporaryFolderURL)
        #expect(try await reloadedStore.loadRecordsFromDisk().isEmpty)
        #expect(await reloadedStore.recentRecords(limit: 10).isEmpty)
    }

    // A damaged record must not be able to point deletion at an unrelated folder.
    @Test func deletingRefusesAFolderThatIsNotTheJobs() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobID = JobID(uuid: UUID())
        let unrelatedFolderURL = temporaryFolderURL.appending(path: "Documents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unrelatedFolderURL, withIntermediateDirectories: true)
        let damagedRecord = JobRecord(
            id: jobID, title: "Damaged", brief: "x", agentKind: .codex, modelIdentifier: "gpt",
            workspaceFolderURL: unrelatedFolderURL, cliSessionID: nil, createdAt: creationDate
        )
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(damagedRecord)

        await #expect(throws: JobStoreError.workspaceFolderDoesNotBelongToJob(path: unrelatedFolderURL.path)) {
            try await store.deleteJob(jobID)
        }
        #expect(JobWorkspace(folderURL: unrelatedFolderURL).isFolderPresent)
    }

    @Test func recentRecordsAreTheMostRecentlyChangedFirst() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let store = makeStore(in: temporaryFolderURL)
        let olderRecord = try makeRecord(in: temporaryFolderURL, title: "Older", createdAt: creationDate)
        let newerRecord = try makeRecord(in: temporaryFolderURL, title: "Newer", createdAt: creationDate.addingTimeInterval(10))
        try await store.create(olderRecord)
        try await store.create(newerRecord)
        #expect(await store.recentRecords(limit: 5).map(\.title) == ["Newer", "Older"])

        // Changing the older job moves it to the top.
        try await store.applyLifecycleEvent(.cancelRequested, to: olderRecord.id, at: creationDate.addingTimeInterval(20))
        #expect(await store.recentRecords(limit: 1).map(\.title) == ["Older"])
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
        #expect(SystemJobProcessLivenessChecker().isProcessRunning(thisProcessIdentity))
        let sameIDOtherStartTime = JobProcessIdentity(
            processIdentifier: thisProcessIdentity.processIdentifier,
            startTimeMicrosecondsSince1970: thisProcessIdentity.startTimeMicrosecondsSince1970 - 1
        )
        #expect(!SystemJobProcessLivenessChecker().isProcessRunning(sameIDOtherStartTime))
    }
}

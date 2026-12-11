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
            autonomyLevel: .askEachTime,
            createdAt: createdAt ?? creationDate
        )
    }

    private func makeStore(
        in temporaryFolderURL: URL,
        runningProcessIdentities: Set<JobProcessIdentity> = [],
        publishChange: @escaping JobStore.ChangePublisher = { _ in }
    ) -> JobStore {
        JobStore(
            rootDirectoryURL: temporaryFolderURL.appending(path: "store", directoryHint: .isDirectory),
            agentFolderURL: agentFolderURL(in: temporaryFolderURL),
            processLivenessChecker: FakeProcessLivenessChecker(runningProcessIdentities: runningProcessIdentities),
            publishChange: publishChange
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
            jobRecord.recordAnsweredTurn(.initialBrief, finalMessage: JobFinalMessage(spokenSummary: "Planned.", details: "", outputFiles: []))
            jobRecord.establishedClaudeSessionID = "session-1"
            jobRecord.isDismissed = true
            jobRecord.planSteps = [JobPlanStep(text: "Find hotels", status: .inProgress, agentTaskID: "1")]
            jobRecord.usage = JobUsage(inputTokens: 10, outputTokens: 20, cachedInputTokens: 5, estimatedCostUSD: Decimal(string: "0.000320"))
            jobRecord.latestFinalMessage = JobFinalMessage(spokenSummary: "Done.", details: "Three days.", outputFiles: ["output/plan.md"])
        }

        let reloadedStore = makeStore(in: temporaryFolderURL)
        #expect(try await reloadedStore.loadRecordsFromDisk().isEmpty)
        #expect(await reloadedStore.record(for: jobRecord.id) == jobRecord)
    }

    // A record saved before Codex jobs has no answered turns and may still carry the
    // removed `codexThreadID`: it loads, with no answered turns.
    @Test func recordsFromBeforeCodexJobsStillLoad() throws {
        let jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Trip plan", brief: "Plan it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: creationDate)
        var olderRecordObject = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(jobRecord)) as? [String: Any])
        #expect(olderRecordObject.removeValue(forKey: "answeredTurns") != nil)
        olderRecordObject["codexThreadID"] = "thread-1"
        let olderRecord = try JobStore.decodeRecord(from: try JSONSerialization.data(withJSONObject: olderRecordObject))
        #expect(olderRecord == jobRecord)
    }

    // A record saved before autonomy levels and kept refusals existed has neither field:
    // it still loads, as a job that asks each time and was refused nothing. A record with
    // both round-trips without a schema change.
    @Test func recordsFromBeforeAutonomyLevelsStillLoad() throws {
        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Trip plan", brief: "Plan it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .denyAndCarryOn, createdAt: creationDate)
        jobRecord.latestTurnRefusals = JobTurnRefusals(refusedActions: [JobRefusedAction(toolName: "WebFetch", target: .url("https://example.com"))])
        let encodedRecordData = try JSONEncoder().encode(jobRecord)
        #expect(try JobStore.decodeRecord(from: encodedRecordData) == jobRecord)

        var olderRecordObject = try #require(try JSONSerialization.jsonObject(with: encodedRecordData) as? [String: Any])
        #expect(olderRecordObject.removeValue(forKey: "autonomyLevel") != nil)
        #expect(olderRecordObject.removeValue(forKey: "latestTurnRefusals") != nil)
        let olderRecord = try JobStore.decodeRecord(from: try JSONSerialization.data(withJSONObject: olderRecordObject))
        #expect(olderRecord.autonomyLevel == .askEachTime)
        #expect(olderRecord.latestTurnRefusals == .none)
        #expect(olderRecord.id == jobRecord.id)
        #expect(olderRecord.schemaVersion == JobRecord.currentSchemaVersion)
    }

    // A record saved before skills has no attached skills: it still loads, with none.
    @Test func recordsFromBeforeSkillsStillLoad() throws {
        let jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Minutes", brief: "Tidy them.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: creationDate, attachedSkills: [JobAttachedSkill(name: "humanizer", description: "Strip AI-isms.")])
        let encodedRecordData = try JSONEncoder().encode(jobRecord)
        #expect(try JobStore.decodeRecord(from: encodedRecordData) == jobRecord)

        var olderRecordObject = try #require(try JSONSerialization.jsonObject(with: encodedRecordData) as? [String: Any])
        #expect(olderRecordObject.removeValue(forKey: "attachedSkills") != nil)
        let olderRecord = try JobStore.decodeRecord(from: try JSONSerialization.data(withJSONObject: olderRecordObject))
        #expect(olderRecord.attachedSkills.isEmpty)
        #expect(olderRecord.id == jobRecord.id)
    }

    // A search-without-asking routine run round-trips with its spend limit. A level this
    // version doesn't know (a newer one wrote it) fails the record's decoding, so the
    // record is listed as unreadable and never run at a guessed level; so does a spend
    // limit that isn't more than zero.
    @Test func searchLevelAndSpendLimitRoundTripAndUnknownValuesDontDecode() throws {
        let spendLimit = try #require(JobSpendLimit(maximumUSD: Decimal(string: "0.5", locale: Locale(identifier: "en_US_POSIX"))!))
        let jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Briefing", brief: "Brief me.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .searchWithoutAsking, createdAt: creationDate, routineRun: JobRoutineRun(routineID: RoutineID(uuid: UUID()), occurrence: nil, spendLimit: spendLimit))
        let encodedRecordData = try JSONEncoder().encode(jobRecord)
        #expect(try JobStore.decodeRecord(from: encodedRecordData) == jobRecord)

        var recordObject = try #require(try JSONSerialization.jsonObject(with: encodedRecordData) as? [String: Any])
        recordObject["autonomyLevel"] = "fetchWithoutAsking"
        #expect(throws: (any Error).self) { try JobStore.decodeRecord(from: try JSONSerialization.data(withJSONObject: recordObject)) }

        recordObject["autonomyLevel"] = JobAutonomyLevel.searchWithoutAsking.rawValue
        var routineRunObject = try #require(recordObject["routineRun"] as? [String: Any])
        routineRunObject["spendLimit"] = 0
        recordObject["routineRun"] = routineRunObject
        #expect(throws: (any Error).self) { try JobStore.decodeRecord(from: try JSONSerialization.data(withJSONObject: recordObject)) }

        // A routine-only level on a job that isn't a routine's run.
        recordObject.removeValue(forKey: "routineRun")
        #expect(throws: DecodingError.self) { try JobStore.decodeRecord(from: try JSONSerialization.data(withJSONObject: recordObject)) }
        recordObject["autonomyLevel"] = JobAutonomyLevel.denyAndCarryOn.rawValue
        #expect(try JobStore.decodeRecord(from: try JSONSerialization.data(withJSONObject: recordObject)).routineRun == nil)
    }

    // The refusals are the latest turn's: a new turn starting clears the last one's.
    @Test func newTurnClearsTheLastTurnsRefusals() throws {
        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Trip plan", brief: "Plan it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .denyAndCarryOn, createdAt: creationDate)
        try jobRecord.applyLifecycleEvent(.slotGranted, at: creationDate)
        try jobRecord.applyLifecycleEvent(.sessionStarted, at: creationDate)
        jobRecord.latestTurnRefusals = JobTurnRefusals(refusedActions: [JobRefusedAction(toolName: "WebSearch", target: .unspecified)])
        try jobRecord.applyLifecycleEvent(.turnFinished(.completed), at: creationDate)
        #expect(jobRecord.latestTurnRefusals.refusedActionCount == 1)
        try jobRecord.applyLifecycleEvent(.resumeRequested, at: creationDate)
        #expect(jobRecord.latestTurnRefusals.refusedActionCount == 1)
        try jobRecord.applyLifecycleEvent(.slotGranted, at: creationDate)
        #expect(jobRecord.latestTurnRefusals == .none)
    }

    // Bounded: past the cap only the count grows.
    @Test func refusalsKeepTheFirstOnesAndTheTrueCount() {
        let refusedActionCount = JobTurnRefusals.maximumKeptRefusedActionCount + 5
        let refusedActions = (0..<refusedActionCount).map { refusedActionIndex in
            JobRefusedAction(toolName: "WebFetch", target: .url("https://example.com/\(refusedActionIndex)"))
        }
        var appendedRefusals = JobTurnRefusals.none
        refusedActions.forEach { appendedRefusals.append($0) }
        let turnRefusals = JobTurnRefusals(refusedActions: refusedActions)
        #expect(appendedRefusals == turnRefusals)
        #expect(turnRefusals.keptRefusedActions == Array(refusedActions.prefix(JobTurnRefusals.maximumKeptRefusedActionCount)))
        #expect(turnRefusals.refusedActionCount == refusedActionCount)
        #expect(turnRefusals.hiddenRefusedActionCount == 5)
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

    // Every change in memory is published in order, including one whose save failed (it
    // is what the card must show), so a viewer never keeps an older copy.
    @Test func changesArePublishedInOrderEvenWhenASaveFails() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let (publishedChangeStream, publishedChangeContinuation) = AsyncStream.makeStream(of: JobStoreChange.self)
        let store = makeStore(in: temporaryFolderURL) { publishedChangeContinuation.yield($0) }
        try await store.create(jobRecord)
        try await store.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: creationDate)
        let recordFolderURL = recordFolderURL(of: jobRecord.id, in: temporaryFolderURL)
        let readAndListOnlyPermissions: Int16 = 0o500
        let fullOwnerPermissions: Int16 = 0o700
        try FileManager.default.setAttributes([.posixPermissions: readAndListOnlyPermissions], ofItemAtPath: recordFolderURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: recordFolderURL.path)
            try? FileManager.default.removeItem(at: temporaryFolderURL)
        }
        await #expect(throws: JobStoreError.self) {
            try await store.applyLifecycleEvent(.sessionStarted, to: jobRecord.id, at: creationDate)
        }
        try FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: recordFolderURL.path)
        try await store.deleteJob(jobRecord.id)

        var publishedChanges: [JobStoreChange] = []
        for await change in publishedChangeStream {
            publishedChanges.append(change)
            if case .recordRemoved = change { break }
        }
        let publishedStates = publishedChanges.compactMap { change -> JobLifecycleState? in
            guard case .recordChanged(let changedRecord) = change else { return nil }
            return changedRecord.lifecycleState
        }
        #expect(publishedStates == [.queued, .starting, .running])
        #expect(publishedChanges.last == .recordRemoved(jobRecord.id))
    }

    // Regression: a claim whose spawn marker couldn't be saved left the marker in memory,
    // so the job looked busy (no delete, no new claim) until the app relaunched.
    @Test func aClaimThatCantBeSavedLeavesTheSessionFree() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)
        try await store.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: creationDate)
        let recordFolderURL = recordFolderURL(of: jobRecord.id, in: temporaryFolderURL)
        let readAndListOnlyPermissions: Int16 = 0o500
        let fullOwnerPermissions: Int16 = 0o700
        try FileManager.default.setAttributes([.posixPermissions: readAndListOnlyPermissions], ofItemAtPath: recordFolderURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: recordFolderURL.path)
            try? FileManager.default.removeItem(at: temporaryFolderURL)
        }

        do {
            try await store.claimSession(for: jobRecord.id)
            Issue.record("Saving into a read-only folder should fail")
        } catch {
            guard case .saveFailed(let failedJobID, _) = error else {
                Issue.record("Expected saveFailed, got \(error)")
                return
            }
            #expect(failedJobID == jobRecord.id)
        }
        #expect(await store.record(for: jobRecord.id)?.sessionProcess == nil)
        await #expect(throws: JobStoreError.sessionNotClaimed(jobRecord.id)) {
            try await store.releaseSession(for: jobRecord.id)
        }

        try FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: recordFolderURL.path)
        try await store.claimSession(for: jobRecord.id)
        #expect(await store.record(for: jobRecord.id)?.sessionProcess == .spawnInProgress)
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
        try await store.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: creationDate)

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

    // Regression: releasing after a refused claim used to clear the record of the
    // process that still owns the session, letting the next claim spawn a second one.
    @Test func aRefusedClaimCantReleaseAnotherProcessesSession() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let earlierLaunchStore = makeStore(in: temporaryFolderURL)
        try await earlierLaunchStore.create(jobRecord)
        try await earlierLaunchStore.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: creationDate)
        try await earlierLaunchStore.claimSession(for: jobRecord.id)
        try await earlierLaunchStore.recordSessionProcess(liveLeftoverProcess, for: jobRecord.id)

        let store = makeStore(in: temporaryFolderURL, runningProcessIdentities: [liveLeftoverProcess])
        #expect(try await store.loadRecordsFromDisk().isEmpty)
        await #expect(throws: JobStoreError.sessionInUse(jobRecord.id)) {
            try await store.claimSession(for: jobRecord.id)
        }
        await #expect(throws: JobStoreError.sessionNotClaimed(jobRecord.id)) {
            try await store.releaseSession(for: jobRecord.id)
        }
        #expect(await store.record(for: jobRecord.id)?.sessionProcess == .running(liveLeftoverProcess))
    }

    // Stage 2 claims after applying `slotGranted` and before spawning; a job that never
    // got a slot, or has finished, can't put a process on its session.
    @Test func aSessionIsClaimedOnlyWhileTheJobIsStarting() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)

        await #expect(throws: JobStoreError.sessionClaimedWhileNotStarting(jobID: jobRecord.id, lifecycleState: .queued)) {
            try await store.claimSession(for: jobRecord.id)
        }
        try await store.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: creationDate)
        try await store.claimSession(for: jobRecord.id)
        try await store.releaseSession(for: jobRecord.id)

        try await store.applyLifecycleEvent(.turnFinished(.failed(reason: .couldNotStart(detail: "missing"))), to: jobRecord.id, at: creationDate)
        let finishedState = try #require(await store.record(for: jobRecord.id)?.lifecycleState)
        await #expect(throws: JobStoreError.sessionClaimedWhileNotStarting(jobID: jobRecord.id, lifecycleState: finishedState)) {
            try await store.claimSession(for: jobRecord.id)
        }
        #expect(await store.record(for: jobRecord.id)?.sessionProcess == nil)
    }

    // A spawn marker on a queued job can't come from `claimSession`, but if one is found
    // (an edited record), launch recovery asks the user rather than just clearing it.
    @Test func aSpawnMarkerOnAQueuedJobNeedsConfirmationAfterLaunch() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        try await makeStore(in: temporaryFolderURL).create(jobRecord)

        let recordFileURL = recordFolderURL(of: jobRecord.id, in: temporaryFolderURL).appending(path: JobStore.recordFileName)
        var editedRecordObject = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: recordFileURL)) as? [String: Any])
        editedRecordObject["sessionProcess"] = ["spawnInProgress": [String: Any]()]
        try JSONSerialization.data(withJSONObject: editedRecordObject).write(to: recordFileURL)

        let relaunchedStore = makeStore(in: temporaryFolderURL)
        #expect(try await relaunchedStore.loadRecordsFromDisk().isEmpty)
        #expect(await relaunchedStore.record(for: jobRecord.id)?.lifecycleState == .queued)
        #expect(await relaunchedStore.record(for: jobRecord.id)?.sessionProcess == .spawnInProgress)
        #expect(await relaunchedStore.finishLaunchRecovery(at: creationDate).isEmpty)
        let recoveredRecord = try #require(await relaunchedStore.record(for: jobRecord.id))
        #expect(recoveredRecord.lifecycleState == .finished(outcome: .interrupted(reason: .appStoppedWhileStartingAgent)))
        #expect(recoveredRecord.sessionProcess == nil)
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
        #expect(recoveredLeftoverRecord.sessionProcess == .running(liveLeftoverProcess))
        for jobID in [exitedJobRecord.id, leftoverJobRecord.id] {
            for event in [JobLifecycleEvent.resumeRequested, .slotGranted] {
                try await relaunchedStore.applyLifecycleEvent(event, to: jobID, at: recoveryDate)
            }
        }
        try await relaunchedStore.claimSession(for: exitedJobRecord.id)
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

    // A job folder replaced by a link must not lead the store outside the agent folder:
    // the workspace is refused, and deleting the job removes the link itself, never what
    // it points at.
    @Test func aJobWhoseFolderBecameALinkIsRefusedButCanBeDeleted() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let fileManager = FileManager.default
        let outsideFolderURL = temporaryFolderURL.appending(path: "Documents", directoryHint: .isDirectory)
        let outsideFileURL = outsideFolderURL.appending(path: "taxes.pdf")
        try fileManager.createDirectory(at: outsideFolderURL, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outsideFileURL)

        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)
        let workspaceFolderURL = try await store.workspace(for: jobRecord.id).folderURL
        try fileManager.removeItem(at: workspaceFolderURL)
        try fileManager.createSymbolicLink(at: workspaceFolderURL, withDestinationURL: outsideFolderURL)

        await #expect(throws: JobStoreError.workspaceFolderDoesNotBelongToJob(path: workspaceFolderURL.path)) {
            try await store.workspace(for: jobRecord.id)
        }
        try await store.deleteJob(jobRecord.id)
        #expect(await store.record(for: jobRecord.id) == nil)
        #expect((try? fileManager.destinationOfSymbolicLink(atPath: workspaceFolderURL.path)) == nil)
        #expect(try Data(contentsOf: outsideFileURL) == Data("keep".utf8))
    }

    // Anything else in the folder's place isn't the job's to delete.
    @Test func aJobWhoseFolderBecameAFileIsNotDeleted() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)
        let workspaceFolderURL = try await store.workspace(for: jobRecord.id).folderURL
        try FileManager.default.removeItem(at: workspaceFolderURL)
        try Data("someone else's".utf8).write(to: workspaceFolderURL)

        await #expect(throws: JobStoreError.workspaceFolderDoesNotBelongToJob(path: workspaceFolderURL.path)) {
            try await store.deleteJob(jobRecord.id)
        }
        #expect(try Data(contentsOf: workspaceFolderURL) == Data("someone else's".utf8))
        #expect(await store.record(for: jobRecord.id) != nil)
    }

    // A job folder the user deleted doesn't stop the job from being deleted.
    @Test func aJobWhoseFolderIsGoneCanBeDeleted() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)
        let workspace = try await store.workspace(for: jobRecord.id)
        try FileManager.default.removeItem(at: workspace.folderURL)

        #expect(!(try await store.workspace(for: jobRecord.id)).isFolderPresent)
        try await store.deleteJob(jobRecord.id)
        #expect(await store.record(for: jobRecord.id) == nil)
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

    // Regression: a create whose save failed left the job in memory, so it showed in the
    // list and the chat's recall, then vanished at the next launch.
    @Test func aCreateThatCantBeSavedLeavesNoJob() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        let store = makeStore(in: temporaryFolderURL)
        let storeRootURL = temporaryFolderURL.appending(path: "store", directoryHint: .isDirectory)
        let readAndListOnlyPermissions: Int16 = 0o500
        let fullOwnerPermissions: Int16 = 0o700
        try FileManager.default.createDirectory(at: storeRootURL, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: readAndListOnlyPermissions], ofItemAtPath: storeRootURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: storeRootURL.path)
            try? FileManager.default.removeItem(at: temporaryFolderURL)
        }

        do {
            try await store.create(jobRecord)
            Issue.record("Saving into a read-only folder should fail")
        } catch {
            guard case .saveFailed(let failedJobID, _) = error else {
                Issue.record("Expected saveFailed, got \(error)")
                return
            }
            #expect(failedJobID == jobRecord.id)
        }
        #expect(await store.record(for: jobRecord.id) == nil)
        #expect(await store.recordsMostRecentFirst().isEmpty)
    }

    // The invariant that keeps a job from editing its own record: a job folder holding
    // the store is never handed out, however the store's path is spelled.
    @Test func workspaceHoldingTheStoreIsRefused() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobID = JobID(uuid: UUID())
        let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: "Trip plan", inAgentFolder: agentFolderURL(in: temporaryFolderURL))
        // Through a link and in other letter case: still the job folder.
        let linkToAgentFolderURL = temporaryFolderURL.appending(path: "link-to-agent")
        try FileManager.default.createSymbolicLink(at: linkToAgentFolderURL, withDestinationURL: agentFolderURL(in: temporaryFolderURL))
        let storeRootURL = linkToAgentFolderURL
            .appending(path: workspace.folderURL.lastPathComponent.uppercased(), directoryHint: .isDirectory)
            .appending(path: "store", directoryHint: .isDirectory)
        let store = JobStore(rootDirectoryURL: storeRootURL, agentFolderURL: agentFolderURL(in: temporaryFolderURL))
        try await store.create(JobRecord(id: jobID, title: "Trip plan", brief: "b", agentKind: .claudeCode, modelIdentifier: "sonnet", autonomyLevel: .askEachTime, createdAt: creationDate))

        await #expect(throws: JobStoreError.storeFolderInsideWorkspace(workspacePath: workspace.folderURL.path)) {
            try await store.workspace(for: jobID)
        }
    }

    // A skills folder inside a job's folder would let that job rewrite the skills later
    // jobs follow, so the folder isn't handed out, as for the store.
    @Test func workspaceHoldingASkillsFolderIsRefused() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobID = JobID(uuid: UUID())
        let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: "Trip plan", inAgentFolder: agentFolderURL(in: temporaryFolderURL))
        let skillsFolderURL = workspace.folderURL.appending(path: "Skills", directoryHint: .isDirectory)
        let store = JobStore(
            rootDirectoryURL: temporaryFolderURL.appending(path: "store", directoryHint: .isDirectory),
            agentFolderURL: agentFolderURL(in: temporaryFolderURL),
            skillsFolderURLs: [temporaryFolderURL.appending(path: "bundled", directoryHint: .isDirectory), skillsFolderURL]
        )
        try await store.create(JobRecord(id: jobID, title: "Trip plan", brief: "b", agentKind: .claudeCode, modelIdentifier: "sonnet", autonomyLevel: .askEachTime, createdAt: creationDate))

        await #expect(throws: JobStoreError.skillsFolderInsideWorkspace(workspacePath: workspace.folderURL.path, skillsFolderPath: skillsFolderURL.path)) {
            try await store.workspace(for: jobID)
        }
    }

    @Test func containmentResolvesLinksAndIgnoresCase() throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobFolderURL = temporaryFolderURL.appending(path: "job", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: jobFolderURL.appending(path: "store"), withIntermediateDirectories: true)
        let linkToJobFolderURL = temporaryFolderURL.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: linkToJobFolderURL, withDestinationURL: jobFolderURL)

        #expect(JobStore.isItem(at: linkToJobFolderURL.appending(path: "store"), insideFolder: jobFolderURL))
        #expect(JobStore.isItem(at: jobFolderURL, insideFolder: jobFolderURL))
        #expect(JobStore.isItem(at: temporaryFolderURL.appending(path: "JOB/store"), insideFolder: jobFolderURL))
        #expect(!JobStore.isItem(at: temporaryFolderURL.appending(path: "jobs-store"), insideFolder: jobFolderURL))
        // A sibling whose name starts the same isn't inside.
        #expect(!JobStore.isItem(at: temporaryFolderURL.appending(path: "job-store"), insideFolder: jobFolderURL))
    }

    // A queued job's turn is kept on disk, so it survives a relaunch; once the job
    // leaves the queue the turn is gone.
    @Test func pendingTurnSurvivesARelaunchAndClearsWhenTheTurnStarts() async throws {
        let temporaryFolderURL = makeTemporaryFolderURL()
        defer { try? FileManager.default.removeItem(at: temporaryFolderURL) }
        let jobRecord = try makeRecord(in: temporaryFolderURL)
        #expect(jobRecord.pendingTurn == .initialBrief)
        let store = makeStore(in: temporaryFolderURL)
        try await store.create(jobRecord)
        try await store.update(jobRecord.id) { jobRecord in jobRecord.pendingTurn = .followUp(message: "Add a day.") }

        let relaunchedStore = makeStore(in: temporaryFolderURL)
        #expect(try await relaunchedStore.loadRecordsFromDisk().isEmpty)
        #expect(await relaunchedStore.record(for: jobRecord.id)?.pendingTurn == .followUp(message: "Add a day."))
        let startingRecord = try await relaunchedStore.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: creationDate)
        #expect(startingRecord.pendingTurn == nil)
    }
}

import Darwin
import Foundation
import os
import Testing
@testable import OpenClickyCore

// `JobCenter` driven end to end through the real sessions and a fake `claude`, which
// works until it is interrupted (a cancel or a quit). Tests wait on the center's events,
// never on timers.
struct JobCenterTests {
    // Collects the center's events and lets a test wait for the records to reach a state.
    private actor EventCollector {
        private(set) var recordsByJobID: [JobID: JobRecord] = [:]
        private(set) var availabilities: [JobsAvailability] = []
        private(set) var hasLoadedRecords = false
        // Whether the records had arrived when `.available` did; nil until it does.
        private(set) var hadLoadedRecordsWhenAvailable: Bool?
        private var waiters: [(isSatisfied: @Sendable (EventCollector.Snapshot) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

        struct Snapshot: Sendable {
            let recordsByJobID: [JobID: JobRecord]
            let availabilities: [JobsAvailability]

            func lifecycleState(of jobID: JobID) -> JobLifecycleState? {
                recordsByJobID[jobID]?.lifecycleState
            }

            func countOfJobs(in wantedState: JobLifecycleState) -> Int {
                recordsByJobID.values.filter { $0.lifecycleState == wantedState }.count
            }

            // Running, and its CLI has answered: the fake script is past its launch log.
            func isAnswering(_ jobID: JobID) -> Bool {
                recordsByJobID[jobID]?.lifecycleState == .running && recordsByJobID[jobID]?.establishedClaudeSessionID != nil
            }
        }

        private var snapshot: Snapshot {
            Snapshot(recordsByJobID: recordsByJobID, availabilities: availabilities)
        }

        func collect(from events: AsyncStream<JobCenterEvent>) async {
            for await event in events {
                switch event {
                case .storeChanged(.recordsLoaded(let jobRecords)):
                    hasLoadedRecords = true
                    recordsByJobID = Dictionary(uniqueKeysWithValues: jobRecords.map { ($0.id, $0) })
                case .storeChanged(.recordChanged(let jobRecord)):
                    recordsByJobID[jobRecord.id] = jobRecord
                case .storeChanged(.recordRemoved(let jobID)):
                    recordsByJobID[jobID] = nil
                case .availabilityChanged(let availability):
                    availabilities.append(availability)
                    if availability == .available {
                        hadLoadedRecordsWhenAvailable = hasLoadedRecords
                    }
                case .recordsFailedToLoad, .activityChanged, .requestedToolsUnavailable, .routineStoreChanged:
                    break
                }
                let currentSnapshot = snapshot
                let satisfiedWaiters = waiters.filter { $0.isSatisfied(currentSnapshot) }
                waiters.removeAll { $0.isSatisfied(currentSnapshot) }
                for satisfiedWaiter in satisfiedWaiters {
                    satisfiedWaiter.continuation.resume()
                }
            }
        }

        func waitUntil(_ isSatisfied: @escaping @Sendable (Snapshot) -> Bool) async {
            if isSatisfied(snapshot) { return }
            await withCheckedContinuation { continuation in
                waiters.append((isSatisfied, continuation))
            }
        }
    }

    // Records the power-assertion calls.
    private final class AnyJobRunningReports: Sendable {
        private let reports = OSAllocatedUnfairLock(initialState: [Bool]())

        var values: [Bool] {
            reports.withLock { $0 }
        }

        func append(_ isAnyJobRunning: Bool) {
            reports.withLock { $0.append(isAnyJobRunning) }
        }
    }

    // Holds Claude Code's resolution until the test lets it go.
    private actor ResolutionGate {
        private var isOpen = false
        private var hasBeenEntered = false
        private var heldResolutions: [CheckedContinuation<Void, Never>] = []
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []

        func passThrough() async {
            hasBeenEntered = true
            entryWaiters.forEach { $0.resume() }
            entryWaiters = []
            if isOpen { return }
            await withCheckedContinuation { heldResolutions.append($0) }
        }

        func waitUntilEntered() async {
            if hasBeenEntered { return }
            await withCheckedContinuation { entryWaiters.append($0) }
        }

        func open() {
            isOpen = true
            heldResolutions.forEach { $0.resume() }
            heldResolutions = []
        }
    }

    private struct Harness {
        let scratchFolderURL: URL
        let storeRootURL: URL
        let agentFolderURL: URL
        let fakeCLI: FakeClaudeJobCLI

        // A `claude` that starts its session, answers, then works until interrupted.
        static func make() throws -> Harness {
            let scratchFolderURL = FileManager.default.temporaryDirectory
                .appending(path: "openclicky-job-center-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: scratchFolderURL, withIntermediateDirectories: true)
            let fakeCLI = try FakeClaudeJobCLI(in: scratchFolderURL, scriptBody: [
                FakeClaudeJobCLI.emit(FakeClaudeJobCLI.initialization(workingDirectoryPath: FakeClaudeJobCLI.workingDirectoryPlaceholder, sessionID: FakeClaudeJobCLI.sessionIDPlaceholder)),
                FakeClaudeJobCLI.emit(FakeClaudeJobCLI.assistantText),
                #"read -r interrupt_line; log_line "$interrupt_line""#,
                FakeClaudeJobCLI.emit(FakeClaudeJobCLI.interruptedResult),
                FakeClaudeJobCLI.logStandardInputUntilClosed,
            ].joined(separator: "\n"))
            return Harness(
                scratchFolderURL: scratchFolderURL,
                storeRootURL: scratchFolderURL.appending(path: "store", directoryHint: .isDirectory),
                agentFolderURL: scratchFolderURL.appending(path: "agent", directoryHint: .isDirectory),
                fakeCLI: fakeCLI
            )
        }

        var configuration: ClaudeJobSession.Configuration {
            ClaudeJobSession.Configuration(
                executableURL: fakeCLI.executableURL,
                resolvedEnvironment: ["PATH": "/usr/bin:/bin", "HOME": scratchFolderURL.path, "USER": NSUserName()],
                connectorLookup: FakeConnectorLookup(),
                connectorSecretReader: FakeConnectorSecretReader()
            )
        }

        func makeJobCenter(
            maximumRunningJobCount: Int = JobRunQueue.maximumConcurrentlyRunningJobCount,
            leftoverGracePeriod: Duration = AgentProcess.gracefulExitPeriod,
            anyJobRunningReports: AnyJobRunningReports = AnyJobRunningReports(),
            resolveClaudeJobConfiguration: JobCenter.ClaudeJobConfigurationResolver? = nil
        ) -> JobCenter {
            let configuration = configuration
            return JobCenter(
                storeRootDirectoryURL: storeRootURL,
                agentFolderURL: agentFolderURL,
                maximumRunningJobCount: maximumRunningJobCount,
                leftoverProcessTerminator: JobLeftoverProcessTerminator(gracePeriod: leftoverGracePeriod, signalSender: SystemJobProcessSignalSender()),
                resolveClaudeJobConfiguration: resolveClaudeJobConfiguration ?? { .success(configuration) },
                anyJobRunningChanged: { anyJobRunningReports.append($0) }
            )
        }

        func launchCount() throws -> Int {
            try fakeCLI.loggedLines(at: fakeCLI.invocationsLogURL).count
        }

        func remove() {
            try? FileManager.default.removeItem(at: scratchFolderURL)
        }
    }

    private struct UnexpectedDirectiveOutcome: Error {
        let outcome: JobDirectiveOutcome
    }

    private func startCollecting(_ jobCenter: JobCenter) -> EventCollector {
        let collector = EventCollector()
        let events = jobCenter.events
        Task { await collector.collect(from: events) }
        return collector
    }

    private func startJob(titled title: String, autonomyLevel: JobAutonomyLevel = .askEachTime, on jobCenter: JobCenter) async throws -> JobID {
        let outcome = await jobCenter.handle(.success(.start(title: title, brief: "Write \(title).")), chatAgentKind: .claudeCode, modelIdentifier: "", autonomyLevel: autonomyLevel, skillsForNewJob: [], connectorsForNewJob: [], userWords: "")
        guard case .started(let jobID) = outcome else {
            throw UnexpectedDirectiveOutcome(outcome: outcome)
        }
        return jobID
    }

    // The fourth job waits for a slot, and takes the one a cancelled job frees.
    @Test(.timeLimit(.minutes(1)))
    func fourthJobWaitsForASlotAtALimitOfThree() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let anyJobRunningReports = AnyJobRunningReports()
        let jobCenter = harness.makeJobCenter(anyJobRunningReports: anyJobRunningReports)
        let collector = startCollecting(jobCenter)
        await jobCenter.start()

        var startedJobIDs: [JobID] = []
        for jobNumber in 1...4 {
            startedJobIDs.append(try await startJob(titled: "Job \(jobNumber)", on: jobCenter))
        }
        let (firstJobID, fourthJobID) = (startedJobIDs[0], startedJobIDs[3])
        let firstThreeJobIDs = Array(startedJobIDs.prefix(3))
        await collector.waitUntil { snapshot in firstThreeJobIDs.allSatisfy(snapshot.isAnswering) }
        #expect(await collector.recordsByJobID[fourthJobID]?.lifecycleState == .queued)
        #expect(try harness.launchCount() == 3)

        try await jobCenter.cancel(firstJobID)
        await collector.waitUntil { snapshot in
            snapshot.lifecycleState(of: firstJobID) == .finished(outcome: .cancelled) && snapshot.isAnswering(fourthJobID)
        }
        #expect(try harness.launchCount() == 4)

        await jobCenter.shutDown()
        await collector.waitUntil { $0.countOfJobs(in: .finished(outcome: .interrupted(reason: .appStoppedWhileAgentWasWorking))) == 3 }
        #expect(anyJobRunningReports.values == [true, false])
    }

    // Cancelling a job that waits for a slot finishes it at once; it never starts.
    @Test(.timeLimit(.minutes(1)))
    func cancelledQueuedJobNeverStarts() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let jobCenter = harness.makeJobCenter(maximumRunningJobCount: 1)
        let collector = startCollecting(jobCenter)
        await jobCenter.start()

        let runningJobID = try await startJob(titled: "Running", on: jobCenter)
        let queuedJobID = try await startJob(titled: "Queued", on: jobCenter)
        await collector.waitUntil { $0.isAnswering(runningJobID) }
        try await jobCenter.cancel(queuedJobID)
        #expect(await jobCenter.store.record(for: queuedJobID)?.lifecycleState == .finished(outcome: .cancelled))

        try await jobCenter.cancel(runningJobID)
        await collector.waitUntil { $0.lifecycleState(of: runningJobID) == .finished(outcome: .cancelled) }
        await jobCenter.shutDown()
        #expect(try harness.launchCount() == 1)
    }

    // A quit while the job's Claude Code is being looked up: the quit doesn't wait for the
    // lookup, nothing is started, and the job stays queued with its brief for the next
    // launch.
    @Test(.timeLimit(.minutes(1)))
    func quitWhileResolvingClaudeCodeLeavesTheJobQueued() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let resolutionGate = ResolutionGate()
        let configuration = harness.configuration
        let anyJobRunningReports = AnyJobRunningReports()
        let jobCenter = harness.makeJobCenter(anyJobRunningReports: anyJobRunningReports) {
            await resolutionGate.passThrough()
            return .success(configuration)
        }
        await jobCenter.start()

        let jobID = try await startJob(titled: "Report", on: jobCenter)
        await resolutionGate.waitUntilEntered()
        // Returns with the lookup still held.
        await jobCenter.shutDown()

        let jobRecord = try #require(await jobCenter.store.record(for: jobID))
        #expect(jobRecord.lifecycleState == .queued)
        #expect(jobRecord.pendingTurn == .initialBrief)
        #expect(try harness.launchCount() == 0)
        #expect(anyJobRunningReports.values == [true, false])
        await resolutionGate.open()
    }

    // A job cancelled while Claude Code is looked up, then resumed before the lookup
    // ends, still runs once its slot frees, rather than sitting queued for good.
    @Test(.timeLimit(.minutes(1)))
    func jobResumedWhileItsCancelledRunHoldsTheSlotStillRuns() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let resolutionGate = ResolutionGate()
        let configuration = harness.configuration
        let jobCenter = harness.makeJobCenter {
            await resolutionGate.passThrough()
            return .success(configuration)
        }
        let collector = startCollecting(jobCenter)
        await jobCenter.start()

        let jobID = try await startJob(titled: "Report", on: jobCenter)
        await resolutionGate.waitUntilEntered()
        try await jobCenter.cancel(jobID)
        try await jobCenter.resume(jobID)
        await resolutionGate.open()

        await collector.waitUntil { $0.isAnswering(jobID) }
        #expect(try harness.launchCount() == 1)
        await jobCenter.shutDown()
    }

    // A job keeps the autonomy level it was started with: a follow-up sent while the
    // setting says otherwise runs the next turn without an approval surface all the same.
    @Test(.timeLimit(.minutes(1)))
    func jobKeepsItsAutonomyLevelAcrossAFollowUp() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let jobCenter = harness.makeJobCenter()
        let collector = startCollecting(jobCenter)
        await jobCenter.start()

        let jobID = try await startJob(titled: "Report", autonomyLevel: .denyAndCarryOn, on: jobCenter)
        await collector.waitUntil { $0.isAnswering(jobID) }
        #expect(try harness.fakeCLI.loggedArgument(after: "--permission-prompts") == "none")
        try await jobCenter.cancel(jobID)
        await collector.waitUntil { $0.lifecycleState(of: jobID) == .finished(outcome: .cancelled) }

        let outcome = await jobCenter.handle(.success(.continueJob(jobID.shortID, followUpText: "Add a summary.")), chatAgentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, skillsForNewJob: [], connectorsForNewJob: [], userWords: "")
        #expect(outcome == .followUpQueued(jobID))
        await collector.waitUntil { snapshot in
            snapshot.lifecycleState(of: jobID) == .running && snapshot.recordsByJobID[jobID]?.unansweredTurn == nil
        }
        #expect(try harness.launchCount() == 2)
        #expect(try harness.fakeCLI.loggedArgument(after: "--permission-prompts") == "none")
        #expect(!(try harness.fakeCLI.loggedLines(at: harness.fakeCLI.argumentsLogURL)).contains("--permission-prompt-tool"))
        #expect(await jobCenter.store.record(for: jobID)?.autonomyLevel == .denyAndCarryOn)
        await jobCenter.shutDown()
    }

    // Regression: a job cancelled after its agent had answered came back from Resume with
    // no turn to run, and sat queued for good. It now runs again and is told to carry on.
    @Test(.timeLimit(.minutes(1)))
    func jobCancelledMidRunThenResumedRunsAgain() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let jobCenter = harness.makeJobCenter()
        let collector = startCollecting(jobCenter)
        await jobCenter.start()

        let jobID = try await startJob(titled: "Report", on: jobCenter)
        await collector.waitUntil { $0.isAnswering(jobID) }
        try await jobCenter.cancel(jobID)
        await collector.waitUntil { $0.lifecycleState(of: jobID) == .finished(outcome: .cancelled) }
        try await jobCenter.resume(jobID)
        // Its agent has answered the resumed turn.
        await collector.waitUntil { snapshot in
            snapshot.lifecycleState(of: jobID) == .running && snapshot.recordsByJobID[jobID]?.unansweredTurn == nil
        }

        #expect(try harness.launchCount() == 2)
        let sentTurnLines = try harness.fakeCLI.loggedLines(at: harness.fakeCLI.standardInputLogURL)
        #expect(sentTurnLines.contains { $0.contains(JobTurn.continueWhereItStoppedText) })
        await jobCenter.shutDown()
    }

    // A session that refuses to run its job (here a job that isn't Claude Code's) fails
    // the job, rather than leaving it queued where nothing would start it again.
    @Test(.timeLimit(.minutes(1)))
    func jobWhoseSessionRefusesToRunFails() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let earlierLaunchStore = JobStore(rootDirectoryURL: harness.storeRootURL, agentFolderURL: harness.agentFolderURL)
        let codexJobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Report", brief: "Write it.", agentKind: .codex, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: .now)
        try await earlierLaunchStore.create(codexJobRecord)

        let jobCenter = harness.makeJobCenter()
        let collector = startCollecting(jobCenter)
        await jobCenter.start()

        let expectedFailure = JobLifecycleState.finished(outcome: .failed(reason: .couldNotStart(detail: JobSessionError.wrongAgentKind(codexJobRecord.id, expectedAgentKind: .claudeCode).description)))
        await collector.waitUntil { $0.lifecycleState(of: codexJobRecord.id) == expectedFailure }
        #expect(try harness.launchCount() == 0)
        await jobCenter.shutDown()
    }

    // The loaded records reach the app before jobs are reported available, so it never
    // shows an empty list as the real one.
    @Test(.timeLimit(.minutes(1)))
    func availableArrivesAfterTheLoadedRecords() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let jobCenter = harness.makeJobCenter()
        let collector = startCollecting(jobCenter)
        await jobCenter.start()

        await collector.waitUntil { $0.availabilities.contains(.available) }
        #expect(await collector.hadLoadedRecordsWhenAvailable == true)
        await jobCenter.shutDown()
    }

    // A quit once the job is starting: its turn ends interrupted, its process is gone,
    // and a Resume sends the brief again.
    @Test(.timeLimit(.minutes(1)))
    func quitWhileStartingInterruptsTheJob() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let jobCenter = harness.makeJobCenter()
        let collector = startCollecting(jobCenter)
        await jobCenter.start()

        let jobID = try await startJob(titled: "Report", on: jobCenter)
        await collector.waitUntil { $0.lifecycleState(of: jobID) == .starting }
        await jobCenter.shutDown()

        let jobRecord = try #require(await jobCenter.store.record(for: jobID))
        #expect(jobRecord.lifecycleState == .finished(outcome: .interrupted(reason: .appStoppedWhileAgentWasWorking)))
        #expect(jobRecord.sessionProcess == nil)
    }

    // A directive that arrives while launch recovery runs waits for it: the job an
    // earlier launch left running is seen as interrupted (and resumable), never as still
    // working, and its leftover process is gone by then.
    @Test(.timeLimit(.minutes(1)))
    func launchRecoveryFinishesBeforeDirectivesAreHandled() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        // Ignores SIGTERM, so recovery takes a grace period and a SIGKILL.
        let leftoverCLI = try SpawnedChildProcess.spawn(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; echo ready; exec /bin/sleep 600"],
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectoryURL: nil,
            standardInputSource: .nullDevice
        )
        // Past the trap, so SIGTERM can't end it.
        _ = leftoverCLI.standardOutputReader.availableData
        let earlierLaunchStore = JobStore(rootDirectoryURL: harness.storeRootURL, agentFolderURL: harness.agentFolderURL)
        let jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Report", brief: "Write it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: .now)
        _ = try JobWorkspaceLayout.createWorkspace(forJobID: jobRecord.id, title: jobRecord.title, inAgentFolder: harness.agentFolderURL)
        try await earlierLaunchStore.create(jobRecord)
        try await earlierLaunchStore.applyLifecycleEvent(.slotGranted, to: jobRecord.id, at: .now)
        try await earlierLaunchStore.claimSession(for: jobRecord.id)
        try await earlierLaunchStore.recordSessionProcess(
            try #require(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: leftoverCLI.processIdentifier)),
            for: jobRecord.id
        )
        try await earlierLaunchStore.applyLifecycleEvent(.sessionStarted, to: jobRecord.id, at: .now)

        let jobCenter = harness.makeJobCenter(leftoverGracePeriod: .milliseconds(300))
        let collector = startCollecting(jobCenter)
        await jobCenter.start()
        let outcome = await jobCenter.handle(.success(.continueJob(jobRecord.id.shortID, followUpText: "Add a summary.")), chatAgentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, skillsForNewJob: [], connectorsForNewJob: [], userWords: "")

        #expect(outcome == .followUpQueued(jobRecord.id))
        #expect(leftoverCLI.hasExited || SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: leftoverCLI.processIdentifier) == nil)
        #expect(await leftoverCLI.waitForExit() == .killedBySignal(signalNumber: SIGKILL))
        await collector.waitUntil { $0.lifecycleState(of: jobRecord.id) == .running }
        await jobCenter.shutDown()
    }

    // A second OpenClicky on the same jobs folder turns jobs off: it reads, recovers and
    // signals nothing, and refuses directives with a spoken reason.
    @Test(.timeLimit(.minutes(1)))
    func heldJobsFolderLockTurnsJobsOff() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        // Claude Code isn't signed in for the first one, so its job fails at once.
        let firstJobCenter = harness.makeJobCenter { .failure(JobAgentUnavailableError(detail: AgentKind.claudeCode.loginHint)) }
        let firstCollector = startCollecting(firstJobCenter)
        await firstJobCenter.start()
        let failedJobID = try await startJob(titled: "Report", on: firstJobCenter)
        await firstCollector.waitUntil { $0.lifecycleState(of: failedJobID) == .finished(outcome: .failed(reason: .couldNotStart(detail: AgentKind.claudeCode.loginHint))) }

        let secondJobCenter = harness.makeJobCenter()
        let secondCollector = startCollecting(secondJobCenter)
        await secondJobCenter.start()
        let outcome = await secondJobCenter.handle(.success(.start(title: "Another", brief: "Write it.")), chatAgentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, skillsForNewJob: [], connectorsForNewJob: [], userWords: "")

        let expectedReason = JobsUnavailableReason.jobsFolderInUseByAnotherOpenClicky(path: harness.storeRootURL.path)
        #expect(outcome == .refused(.jobsUnavailable(expectedReason)))
        #expect(JobDirectiveRefusal.jobsUnavailable(expectedReason).spokenLine == "Background jobs are off because another copy of OpenClicky is using them.")
        await secondCollector.waitUntil { $0.availabilities == [.unavailable(expectedReason)] }
        #expect(!(await secondCollector.hasLoadedRecords))
        #expect(await secondJobCenter.store.recordsMostRecentFirst().isEmpty)
        await firstJobCenter.shutDown()
        await secondJobCenter.shutDown()
    }

    // A store folder that can't be listed turns jobs off with the reason (S7).
    @Test(.timeLimit(.minutes(1)))
    func unreadableStoreTurnsJobsOff() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        try FileManager.default.createDirectory(at: harness.storeRootURL, withIntermediateDirectories: true)
        let writeAndSearchOnlyPermissions: Int16 = 0o300
        let fullOwnerPermissions: Int16 = 0o700
        try FileManager.default.setAttributes([.posixPermissions: writeAndSearchOnlyPermissions], ofItemAtPath: harness.storeRootURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: harness.storeRootURL.path) }

        let jobCenter = harness.makeJobCenter()
        await jobCenter.start()
        let outcome = await jobCenter.handle(.success(.start(title: "Report", brief: "Write it.")), chatAgentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, skillsForNewJob: [], connectorsForNewJob: [], userWords: "")

        guard case .refused(.jobsUnavailable(.couldNotReadJobsFolder(let path, _))) = outcome else {
            Issue.record("Expected an unreadable jobs folder, got \(outcome)")
            return
        }
        #expect(path == harness.storeRootURL.path)
        #expect(try await jobCenter.makeRecallBlock(newJobAutonomyLevel: .denyAndCarryOn).promptText.isEmpty)
    }

    // A new job gets a copy of each enabled skill and lists them on its record; a skill
    // that can't be copied refuses the job and leaves no folder behind.
    @Test(.timeLimit(.minutes(1)))
    func newJobsGetTheirSkillsCopiedOrAreRefused() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let skillFolderURL = harness.scratchFolderURL.appending(path: "skills/notes", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: skillFolderURL, withIntermediateDirectories: true)
        try Data("---\nname: notes\ndescription: Take notes.\n---\nBody.\n".utf8).write(to: skillFolderURL.appending(path: "SKILL.md"))
        let notesSkill = try #require(SkillLibrary.scan(bundledSkillsFolderURL: nil, userSkillsFolderURL: skillFolderURL.deletingLastPathComponent()).skills.first)
        let jobCenter = harness.makeJobCenter()
        await jobCenter.start()

        let outcome = await jobCenter.handle(.success(.start(title: "Minutes", brief: "Tidy them.")), chatAgentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, skillsForNewJob: [notesSkill], connectorsForNewJob: [], userWords: "")
        guard case .started(let jobID) = outcome else { throw UnexpectedDirectiveOutcome(outcome: outcome) }
        let jobRecord = try #require(await jobCenter.store.record(for: jobID))
        #expect(jobRecord.attachedSkills == [JobAttachedSkill(name: "notes", description: "Take notes.")])
        let workspace = try await jobCenter.workspace(for: jobID)
        #expect(FileManager.default.fileExists(atPath: workspace.folderURL.appending(path: "skills/notes/SKILL.md").path))

        try FileManager.default.createSymbolicLink(at: skillFolderURL.appending(path: "ssh"), withDestinationURL: URL(filePath: "/etc"))
        let refusedOutcome = await jobCenter.handle(.success(.start(title: "Second", brief: "Again.")), chatAgentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, skillsForNewJob: [notesSkill], connectorsForNewJob: [], userWords: "")
        guard case .refused(.couldNotStartJob(let detail)) = refusedOutcome else { throw UnexpectedDirectiveOutcome(outcome: refusedOutcome) }
        #expect(detail.contains("ssh"))
        let jobFolderNames = try FileManager.default.contentsOfDirectory(atPath: harness.agentFolderURL.path)
        #expect(jobFolderNames == [workspace.folderURL.lastPathComponent])
        await jobCenter.shutDown()
    }

    // Connectors are attached, by id and name, to jobs that ask before each call only; an
    // invalid one is left out and the job starts with the rest.
    @Test(.timeLimit(.minutes(1)))
    func newJobsGetConnectorsOnlyWhenTheyAsk() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let jobCenter = harness.makeJobCenter()
        await jobCenter.start()
        let connector = JobConnectorTests.makeConnector()

        for autonomyLevel in JobAutonomyLevel.levelsForChatJobs {
            let outcome = await jobCenter.handle(.success(.start(title: "Notes", brief: "Read them.")), chatAgentKind: .claudeCode, modelIdentifier: "", autonomyLevel: autonomyLevel, skillsForNewJob: [], connectorsForNewJob: [connector], userWords: "")
            guard case .started(let jobID) = outcome else { throw UnexpectedDirectiveOutcome(outcome: outcome) }
            #expect(await jobCenter.store.record(for: jobID)?.attachedConnectors == (autonomyLevel == .askEachTime ? [connector.attachment] : []))
        }

        let relativeCommand = JobConnector(id: JobConnectorID(uuid: UUID()), displayName: "Relative", executablePath: "npx", arguments: [], environmentVariables: [])
        let outcome = await jobCenter.handle(.success(.start(title: "Again", brief: "Again.")), chatAgentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, skillsForNewJob: [], connectorsForNewJob: [relativeCommand, connector], userWords: "")
        guard case .started(let jobID) = outcome else { throw UnexpectedDirectiveOutcome(outcome: outcome) }
        #expect(await jobCenter.store.record(for: jobID)?.attachedConnectors == [connector.attachment])
        await jobCenter.shutDown()
    }

    // The built-in Mac apps connector reaches only an askEachTime job whose start tag
    // asked for groups, narrowed to the asked groups that are switched on, and the record
    // keeps what was asked (plan Revision 1 item 8).
    @Test(.timeLimit(.minutes(1)))
    func macAppsGoOnlyToJobsThatAskForSwitchedOnGroups() async throws {
        let harness = try Harness.make()
        defer { harness.remove() }
        let jobCenter = harness.makeJobCenter()
        await jobCenter.start()
        let macApps = try #require(MacAppsConnector.definition(helperExecutablePath: "/Applications/OpenClicky.app/Contents/MacOS/openclicky-mac-tools", enabledGroups: [.calendar, .files], grantedConsentFolderPaths: []))
        let macAppsAttachment = JobAttachedConnector(id: MacAppsConnector.connectorID, displayName: MacAppsConnector.displayName)

        func startJob(asking requestedMacAppGroups: [MacToolGroup], at autonomyLevel: JobAutonomyLevel) async throws -> JobRecord {
            let outcome = await jobCenter.handle(.success(.start(title: "Week", brief: "Plan it.", requestedMacAppGroups: requestedMacAppGroups)), chatAgentKind: .claudeCode, modelIdentifier: "", autonomyLevel: autonomyLevel, skillsForNewJob: [], connectorsForNewJob: [macApps], userWords: "")
            guard case .started(let jobID) = outcome else { throw UnexpectedDirectiveOutcome(outcome: outcome) }
            return try #require(await jobCenter.store.record(for: jobID))
        }

        let notAsking = try await startJob(asking: [], at: .askEachTime)
        #expect(notAsking.attachedConnectors == [])
        #expect(notAsking.requestedMacAppGroups == [])

        // Contacts was switched off when the job was created, so the record never keeps it:
        // turning it on later can't reach this job, and the recall block says only calendar.
        let asking = try await startJob(asking: [.calendar, .contacts], at: .askEachTime)
        #expect(asking.attachedConnectors == [macAppsAttachment])
        #expect(asking.requestedMacAppGroups == [.calendar])
        let allSwitchedOn = try #require(MacAppsConnector.definition(helperExecutablePath: "/Applications/OpenClicky.app/Contents/MacOS/openclicky-mac-tools", enabledGroups: Set(MacToolGroup.allCases), grantedConsentFolderPaths: []))
        #expect(ClaudeJobSession.turnDefinition(of: allSwitchedOn, requestedMacAppGroups: asking.requestedMacAppGroups)?.arguments == ["--group", "calendar"])
        #expect(try JobRecallBlock(jobRecordsMostRecentFirst: [asking], newJobAutonomyLevel: .askEachTime).promptText.contains(#""apps":["calendar"]"#))

        let askingOnlyForAnOffGroup = try await startJob(asking: [.contacts], at: .askEachTime)
        #expect(askingOnlyForAnOffGroup.attachedConnectors == [])
        #expect(askingOnlyForAnOffGroup.requestedMacAppGroups == [])

        let deniedJob = try await startJob(asking: [.calendar], at: .denyAndCarryOn)
        #expect(deniedJob.attachedConnectors == [])
        #expect(deniedJob.requestedMacAppGroups == [])
        await jobCenter.shutDown()
    }
}

import Foundation
import Testing
@testable import OpenClickyCore

// `JobCenter` carrying routine runs out. Claude Code is never launched: the resolver
// either holds a run in the queue until the center shuts down, or fails it at once.
// Tests wait on the center's events, never on timers.
struct RoutineRunsJobCenterTests {
    private let awakeAndOnline = RoutineRunConditions(isSystemAwake: true, isNetworkAvailable: true)

    // Collects the center's job records and whether routines were turned off.
    private actor EventWatcher {
        private(set) var recordsByJobID: [JobID: JobRecord] = [:]
        private(set) var routinesTurnedOffReason: RoutineStoreError?
        private var waiters: [(isSatisfied: @Sendable ([JobID: JobRecord], RoutineStoreError?) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

        func collect(from events: AsyncStream<JobCenterEvent>) async {
            for await event in events {
                switch event {
                case .storeChanged(.recordsLoaded(let jobRecords)):
                    recordsByJobID = Dictionary(uniqueKeysWithValues: jobRecords.map { ($0.id, $0) })
                case .storeChanged(.recordChanged(let jobRecord)):
                    recordsByJobID[jobRecord.id] = jobRecord
                case .storeChanged(.recordRemoved(let jobID)):
                    recordsByJobID[jobID] = nil
                case .routineStoreChanged(.routinesTurnedOff(let reason)):
                    routinesTurnedOffReason = reason
                case .availabilityChanged, .recordsFailedToLoad, .activityChanged, .requestedToolsUnavailable, .routineStoreChanged:
                    break
                }
                let satisfiedWaiters = waiters.filter { $0.isSatisfied(recordsByJobID, routinesTurnedOffReason) }
                waiters.removeAll { $0.isSatisfied(recordsByJobID, routinesTurnedOffReason) }
                satisfiedWaiters.forEach { $0.continuation.resume() }
            }
        }

        func waitUntil(_ isSatisfied: @escaping @Sendable ([JobID: JobRecord], RoutineStoreError?) -> Bool) async {
            if isSatisfied(recordsByJobID, routinesTurnedOffReason) { return }
            await withCheckedContinuation { waiters.append((isSatisfied, $0)) }
        }
    }

    private struct Harness {
        let scratchFolderURL: URL
        let jobCenter: JobCenter
        let watcher: EventWatcher

        // `failsEveryRunAtOnce`: Claude Code is "signed out", so each run fails as it
        // starts. Otherwise each run waits, queued, until the center shuts down.
        static func make(
            scratchFolderURL: URL? = nil,
            failsEveryRunAtOnce: Bool = false,
            suspendBeforeSavingRoutineRun: (@Sendable () async -> Void)? = nil
        ) -> Harness {
            let scratchFolderURL = scratchFolderURL ?? FileManager.default.temporaryDirectory
                .appending(path: "openclicky-routine-runs-\(UUID().uuidString)", directoryHint: .isDirectory)
            let jobCenter = JobCenter(
                storeRootDirectoryURL: scratchFolderURL.appending(path: "store", directoryHint: .isDirectory),
                agentFolderURL: scratchFolderURL.appending(path: "agent", directoryHint: .isDirectory),
                maximumRunningJobCount: JobRunQueue.maximumConcurrentlyRunningJobCount,
                leftoverProcessTerminator: JobLeftoverProcessTerminator(),
                resolveClaudeJobConfiguration: {
                    if !failsEveryRunAtOnce {
                        // Ended by the task's cancellation at shutdown.
                        try? await Task.sleep(for: .seconds(3600))
                    }
                    return .failure(JobAgentUnavailableError(detail: "Claude Code is signed out"))
                },
                anyJobRunningChanged: { _ in },
                suspendBeforeSavingRoutineRun: suspendBeforeSavingRoutineRun
            )
            let watcher = EventWatcher()
            let events = jobCenter.events
            Task { await watcher.collect(from: events) }
            return Harness(scratchFolderURL: scratchFolderURL, jobCenter: jobCenter, watcher: watcher)
        }

        var storeFolderURL: URL {
            scratchFolderURL.appending(path: "store", directoryHint: .isDirectory)
        }

        func routineRuns(of routineID: RoutineID) async -> [JobRecord] {
            RoutineRunHistory.runsNewestFirst(ofRoutine: routineID, in: await jobCenter.store.recordsMostRecentFirst())
        }

        func remove() {
            try? FileManager.default.removeItem(at: scratchFolderURL)
        }
    }

    // An enabled routine every hour, created now; its third occurrence is due at the
    // returned date (planning passes its own `now`, so real time doesn't matter).
    private func makeHourlyRoutine(
        on jobCenter: JobCenter,
        activation: RoutineActivation = .enabled,
        autonomyLevel: JobAutonomyLevel = .denyAndCarryOn,
        spendLimitPerTurnUSD: JobSpendLimit? = nil
    ) async throws -> (RoutineRecord, thirdOccurrence: Date) {
        // Waits for launch recovery, which loads the routines; the store refuses changes before.
        _ = try await jobCenter.makeRecallBlock(newJobAutonomyLevel: .denyAndCarryOn)
        let hourInterval = try #require(RoutineHourInterval(hours: 1))
        let createdRoutineRecord = try await jobCenter.routineStore.apply(.create(
            title: "Inbox sweep",
            brief: "Sort the inbox folder.",
            schedule: .everyHours(hourInterval),
            autonomyLevel: autonomyLevel,
            spendLimitPerTurnUSD: spendLimitPerTurnUSD,
            activation: activation
        ), at: .now)
        let routineRecord = try #require(createdRoutineRecord)
        return (routineRecord, routineRecord.consumedThrough.addingTimeInterval(3 * 3600))
    }

    // Eight calls racing for one occurrence start one run; once it exists, it is spent.
    @Test(.timeLimit(.minutes(1)))
    func anOccurrenceIsStartedOnlyOnceUnderConcurrentCalls() async throws {
        let harness = Harness.make()
        defer { harness.remove() }
        await harness.jobCenter.start()
        let (routineRecord, occurrence) = try await makeHourlyRoutine(on: harness.jobCenter)
        let jobCenter = harness.jobCenter
        let awakeAndOnline = awakeAndOnline

        let startOutcomes = await withTaskGroup(of: RoutineRunStartOutcome.self) { racingStarts in
            for _ in 0..<8 {
                racingStarts.addTask {
                    await jobCenter.startRoutineRunIfDue(routineID: routineRecord.id, occurrence: occurrence, now: occurrence, calendar: .current, conditions: awakeAndOnline, modelIdentifier: "", skillsForNewRun: [], connectorsForNewRun: [])
                }
            }
            return await racingStarts.reduce(into: []) { $0.append($1) }
        }
        #expect(startOutcomes.filter { if case .started = $0 { true } else { false } }.count == 1)
        let runs = await harness.routineRuns(of: routineRecord.id)
        #expect(runs.count == 1)
        #expect(runs.first?.routineRun?.occurrence == occurrence)
        #expect(await jobCenter.startRoutineRunIfDue(routineID: routineRecord.id, occurrence: occurrence, now: occurrence, calendar: .current, conditions: awakeAndOnline, modelIdentifier: "", skillsForNewRun: [], connectorsForNewRun: []) == .refused(.occurrenceNotDue(occurrence)))
        await jobCenter.shutDown()
    }

    // A scheduled run is an ordinary job carrying the routine, its occurrence, title,
    // brief and web access; the plan's deadline is the next occurrence.
    @Test(.timeLimit(.minutes(1)))
    func aDueRoutineStartsAJobWithItsOwnSettings() async throws {
        let harness = Harness.make()
        defer { harness.remove() }
        await harness.jobCenter.start()
        let (routineRecord, occurrence) = try await makeHourlyRoutine(on: harness.jobCenter)

        let plan = await harness.jobCenter.runDueRoutines(at: occurrence.addingTimeInterval(60), calendar: .current, conditions: awakeAndOnline, modelIdentifier: "haiku", skillsForNewRuns: [], connectorsForNewRuns: [])
        #expect(plan.decisions.map(\.action) == [.start(occurrence: occurrence)])
        #expect(plan.nextDeadline == occurrence.addingTimeInterval(3600))
        let run = try #require(await harness.routineRuns(of: routineRecord.id).first)
        #expect(run.title == routineRecord.title)
        #expect(run.brief == routineRecord.brief)
        #expect(run.autonomyLevel == .denyAndCarryOn)
        #expect(run.modelIdentifier == "haiku")
        #expect(run.routineRun == JobRoutineRun(routineID: routineRecord.id, occurrence: occurrence))
        // Spent twice: by the run's record and, forward only, on the routine.
        #expect(await harness.jobCenter.routineStore.routine(for: routineRecord.id)?.consumedThrough == occurrence)
        await harness.jobCenter.shutDown()
    }

    // Search without asking is for routine runs only: a routine's run gets it, with the
    // routine's spend limit snapshotted onto the run, while a chat job asked for at that
    // level is refused at creation and leaves no record or folder behind.
    @Test(.timeLimit(.minutes(1)))
    func searchWithoutAskingIsOnlyForRoutineRuns() async throws {
        let harness = Harness.make()
        defer { harness.remove() }
        await harness.jobCenter.start()
        let spendLimit = try #require(JobSpendLimit(maximumUSD: 2))
        let (routineRecord, occurrence) = try await makeHourlyRoutine(on: harness.jobCenter, autonomyLevel: .searchWithoutAsking, spendLimitPerTurnUSD: spendLimit)
        #expect(routineRecord.spendLimitPerTurnUSD == spendLimit)

        _ = await harness.jobCenter.runDueRoutines(at: occurrence, calendar: .current, conditions: awakeAndOnline, modelIdentifier: "", skillsForNewRuns: [], connectorsForNewRuns: [])
        let run = try #require(await harness.routineRuns(of: routineRecord.id).first)
        #expect(run.autonomyLevel == .searchWithoutAsking)
        #expect(run.routineRun?.spendLimit == spendLimit)

        let jobCountBeforeChatJob = await harness.jobCenter.store.recordsMostRecentFirst().count
        let chatJobOutcome = await harness.jobCenter.handle(.success(.start(title: "Headlines", brief: "Find today's headlines.")), chatAgentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .searchWithoutAsking, skillsForNewJob: [], connectorsForNewJob: [], userWords: "Find today's headlines.")
        #expect(chatJobOutcome == .refused(.autonomyLevelOnlyForRoutines(.searchWithoutAsking)))
        #expect(await harness.jobCenter.store.recordsMostRecentFirst().count == jobCountBeforeChatJob)
        #expect(JobAutonomyLevel.levelsForChatJobs == [.askEachTime, .denyAndCarryOn])
        await harness.jobCenter.shutDown()
    }

    // A relaunch reads the run back from disk and never runs its occurrence again. The
    // first center keeps the jobs folder lock for the test's life, so the relaunch reads
    // the folder with fresh stores and plans on what they load, as the next launch would.
    @Test(.timeLimit(.minutes(1)))
    func aRelaunchNeverRerunsAnOccurrence() async throws {
        let firstLaunch = Harness.make(failsEveryRunAtOnce: true)
        defer { firstLaunch.remove() }
        await firstLaunch.jobCenter.start()
        let (routineRecord, occurrence) = try await makeHourlyRoutine(on: firstLaunch.jobCenter)
        #expect(await firstLaunch.jobCenter.runDueRoutines(at: occurrence, calendar: .current, conditions: awakeAndOnline, modelIdentifier: "", skillsForNewRuns: [], connectorsForNewRuns: []).decisions.map(\.action) == [.start(occurrence: occurrence)])
        await firstLaunch.watcher.waitUntil { records, _ in
            records.values.contains { $0.routineRun?.briefTurnOutcome != nil }
        }
        await firstLaunch.jobCenter.shutDown()

        let relaunchedJobStore = JobStore(rootDirectoryURL: firstLaunch.storeFolderURL, agentFolderURL: firstLaunch.scratchFolderURL.appending(path: "agent", directoryHint: .isDirectory))
        #expect(try await relaunchedJobStore.loadRecordsFromDisk().isEmpty)
        let relaunchedRoutineStore = RoutineStore(rootDirectoryURL: firstLaunch.storeFolderURL)
        try await relaunchedRoutineStore.loadRoutinesFromDisk()
        let plan = RoutineRunPlanner.plan(
            routines: await relaunchedRoutineStore.routinesOldestFirst(),
            jobRecords: await relaunchedJobStore.recordsMostRecentFirst(),
            now: occurrence.addingTimeInterval(60),
            calendar: .current,
            conditions: awakeAndOnline,
            areJobsAvailable: true
        )
        #expect(plan.decisions == [RoutineRunDecision(routineID: routineRecord.id, action: .none, deadline: occurrence.addingTimeInterval(3600))])
    }

    // A routine run never gets the built-in Mac apps connector, even at askEachTime with
    // Mac apps switched on: its tag can't ask for apps, and it reruns unattended.
    @Test(.timeLimit(.minutes(1)))
    func routineRunsNeverGetMacApps() async throws {
        let harness = Harness.make()
        defer { harness.remove() }
        await harness.jobCenter.start()
        let (routineRecord, _) = try await makeHourlyRoutine(on: harness.jobCenter, autonomyLevel: .askEachTime)
        let macApps = try #require(MacAppsConnector.definition(helperExecutablePath: "/Applications/OpenClicky.app/Contents/MacOS/openclicky-mac-tools", enabledGroups: Set(MacToolGroup.allCases), grantedConsentFolderPaths: []))
        let userConnector = JobConnectorTests.makeConnector()
        guard case .started(let jobID) = await harness.jobCenter.runRoutineNow(routineRecord.id, modelIdentifier: "", skillsForNewRun: [], connectorsForNewRun: [macApps, userConnector]) else {
            Issue.record("Run now should start a run")
            return
        }
        let runRecord = await harness.jobCenter.store.record(for: jobID)
        #expect(runRecord?.attachedConnectors == [userConnector.attachment])
        #expect(runRecord?.requestedMacAppGroups == [])
        await harness.jobCenter.shutDown()
    }

    // Nor the browser (M7 plan Revision 1 item 9): with only the browser group switched on,
    // a run at askEachTime still gets no Mac apps helper, so it can never read a tab.
    @Test(.timeLimit(.minutes(1)))
    func routineRunsNeverGetTheBrowser() async throws {
        let harness = Harness.make()
        defer { harness.remove() }
        await harness.jobCenter.start()
        let (routineRecord, _) = try await makeHourlyRoutine(on: harness.jobCenter, autonomyLevel: .askEachTime)
        let browserOnly = try #require(MacAppsConnector.definition(helperExecutablePath: "/Applications/OpenClicky.app/Contents/MacOS/openclicky-mac-tools", enabledGroups: [.browserRead], grantedConsentFolderPaths: []))
        guard case .started(let jobID) = await harness.jobCenter.runRoutineNow(routineRecord.id, modelIdentifier: "", skillsForNewRun: [], connectorsForNewRun: [browserOnly]) else {
            Issue.record("Run now should start a run")
            return
        }
        let runRecord = await harness.jobCenter.store.record(for: jobID)
        #expect(runRecord?.attachedConnectors == [])
        #expect(runRecord?.requestedMacAppGroups == [])
        await harness.jobCenter.shutDown()
    }

    // Run now waits for Turn on and for the last run to finish; it spends no occurrence.
    @Test(.timeLimit(.minutes(1)))
    func runNowIsRefusedBeforeTurnOnAndWhileARunIsUnfinished() async throws {
        let harness = Harness.make()
        defer { harness.remove() }
        await harness.jobCenter.start()
        let (routineRecord, _) = try await makeHourlyRoutine(on: harness.jobCenter, activation: .awaitingConfirmation)

        #expect(await harness.jobCenter.runRoutineNow(routineRecord.id, modelIdentifier: "", skillsForNewRun: [], connectorsForNewRun: []) == .refused(.awaitingTurnOn))
        try await harness.jobCenter.routineStore.apply(.turnOn(routineRecord.id), at: .now)
        // A run is a new job, so it gets a copy of the skills enabled now.
        let skillFolderURL = harness.scratchFolderURL.appending(path: "skills/notes", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: skillFolderURL, withIntermediateDirectories: true)
        try Data("---\nname: notes\ndescription: Take notes.\n---\nBody.\n".utf8).write(to: skillFolderURL.appending(path: "SKILL.md"))
        let notesSkill = try #require(SkillLibrary.scan(bundledSkillsFolderURL: nil, userSkillsFolderURL: skillFolderURL.deletingLastPathComponent()).skills.first)
        guard case .started(let jobID) = await harness.jobCenter.runRoutineNow(routineRecord.id, modelIdentifier: "", skillsForNewRun: [notesSkill], connectorsForNewRun: []) else {
            Issue.record("Run now should start a run once the routine is on")
            return
        }
        let runRecord = await harness.jobCenter.store.record(for: jobID)
        #expect(runRecord?.routineRun == JobRoutineRun(routineID: routineRecord.id, occurrence: nil))
        #expect(runRecord?.attachedSkills == [JobAttachedSkill(name: "notes", description: "Take notes.")])
        // Still queued: the resolver holds it.
        #expect(await harness.jobCenter.runRoutineNow(routineRecord.id, modelIdentifier: "", skillsForNewRun: [], connectorsForNewRun: []) == .refused(.runStillUnfinished))
        let deletedRoutineID = RoutineID(uuid: UUID())
        #expect(await harness.jobCenter.runRoutineNow(deletedRoutineID, modelIdentifier: "", skillsForNewRun: [], connectorsForNewRun: []) == .refused(.unknownRoutine(deletedRoutineID)))
        await harness.jobCenter.shutDown()
    }

    // Three runs whose briefs failed pause the routine at the next plan.
    @Test(.timeLimit(.minutes(1)))
    func threeFailedRunsPauseTheRoutine() async throws {
        let harness = Harness.make(failsEveryRunAtOnce: true)
        defer { harness.remove() }
        await harness.jobCenter.start()
        let (routineRecord, occurrence) = try await makeHourlyRoutine(on: harness.jobCenter)
        for failedRunCount in 1...3 {
            #expect(await harness.jobCenter.runRoutineNow(routineRecord.id, modelIdentifier: "", skillsForNewRun: [], connectorsForNewRun: []) != .refused(.runStillUnfinished))
            await harness.watcher.waitUntil { records, _ in
                records.values.filter { $0.routineRun?.briefTurnOutcome != nil }.count == failedRunCount
            }
        }
        let plan = await harness.jobCenter.runDueRoutines(at: occurrence, calendar: .current, conditions: awakeAndOnline, modelIdentifier: "", skillsForNewRuns: [], connectorsForNewRuns: [])
        #expect(plan.decisions.map(\.action) == [.pause(consecutiveFailedRunCount: 3, failureStreakResetAt: routineRecord.failureStreakResetAt)])
        #expect(plan.nextDeadline == nil)
        #expect(await harness.jobCenter.routineStore.routine(for: routineRecord.id)?.activation == .paused(reason: .afterConsecutiveFailedRuns(count: 3)))
        await harness.jobCenter.shutDown()
    }

    // A save that fails turns routines off with the reason, and no deadline is ever
    // returned again: a missed occurrence left unspent would fire again at once.
    @Test(.timeLimit(.minutes(1)))
    func aRoutineSaveFailureTurnsRoutinesOffForGood() async throws {
        let harness = Harness.make()
        defer { harness.remove() }
        await harness.jobCenter.start()
        let (routineRecord, occurrence) = try await makeHourlyRoutine(on: harness.jobCenter)
        let readAndListOnlyPermissions: Int16 = 0o500
        let fullOwnerPermissions: Int16 = 0o700
        try FileManager.default.setAttributes([.posixPermissions: readAndListOnlyPermissions], ofItemAtPath: harness.storeFolderURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: harness.storeFolderURL.path) }

        // Past the half-hour window, so the occurrence is missed and must be saved as spent.
        let missedLater = occurrence.addingTimeInterval(45 * 60)
        #expect(await harness.jobCenter.runDueRoutines(at: missedLater, calendar: .current, conditions: awakeAndOnline, modelIdentifier: "", skillsForNewRuns: [], connectorsForNewRuns: []) == .nothingArmed)
        await harness.watcher.waitUntil { _, routinesTurnedOffReason in routinesTurnedOffReason != nil }
        guard case .saveFailed? = await harness.watcher.routinesTurnedOffReason else {
            Issue.record("Routines should be off because of the failed save")
            return
        }

        try FileManager.default.setAttributes([.posixPermissions: fullOwnerPermissions], ofItemAtPath: harness.storeFolderURL.path)
        #expect(await harness.jobCenter.runDueRoutines(at: missedLater, calendar: .current, conditions: awakeAndOnline, modelIdentifier: "", skillsForNewRuns: [], connectorsForNewRuns: []) == .nothingArmed)
        guard case .refused(.routinesOff) = await harness.jobCenter.runRoutineNow(routineRecord.id, modelIdentifier: "", skillsForNewRun: [], connectorsForNewRun: []) else {
            Issue.record("Run now should be refused while routines are off")
            return
        }
        await #expect(throws: RoutineStoreError.self) {
            try await harness.jobCenter.routineStore.apply(.pauseByUser(routineRecord.id), at: .now)
        }
        await harness.jobCenter.shutDown()
    }

    // Holds a routine run's start right before the job is saved, until the test lets go.
    private actor StartGate {
        private var hasBeenEntered = false
        private var heldStart: CheckedContinuation<Void, Never>?
        private var entryWaiter: CheckedContinuation<Void, Never>?

        func passThrough() async {
            hasBeenEntered = true
            entryWaiter?.resume()
            entryWaiter = nil
            await withCheckedContinuation { heldStart = $0 }
        }

        func waitUntilEntered() async {
            if hasBeenEntered { return }
            await withCheckedContinuation { entryWaiter = $0 }
        }

        func open() {
            heldStart?.resume()
            heldStart = nil
        }
    }

    // A routine edited while its run is starting: the start is abandoned before the job
    // or its folder is made.
    @Test(.timeLimit(.minutes(1)))
    func aStartIsAbandonedWhenTheRoutineChangesMeanwhile() async throws {
        let startGate = StartGate()
        let harness = Harness.make(suspendBeforeSavingRoutineRun: { await startGate.passThrough() })
        defer { harness.remove() }
        await harness.jobCenter.start()
        let (routineRecord, _) = try await makeHourlyRoutine(on: harness.jobCenter)
        let jobCenter = harness.jobCenter

        let runNow = Task { await jobCenter.runRoutineNow(routineRecord.id, modelIdentifier: "", skillsForNewRun: [], connectorsForNewRun: []) }
        await startGate.waitUntilEntered()
        try await jobCenter.routineStore.apply(.edit(routineRecord.id, title: routineRecord.title, brief: "Sort the outbox folder instead.", schedule: routineRecord.schedule, autonomyLevel: routineRecord.autonomyLevel, spendLimitPerTurnUSD: routineRecord.spendLimitPerTurnUSD), at: .now)
        await startGate.open()

        #expect(await runNow.value == .refused(.routineChangedWhileStarting))
        #expect(await harness.routineRuns(of: routineRecord.id).isEmpty)
        let agentFolderURL = harness.scratchFolderURL.appending(path: "agent", directoryHint: .isDirectory)
        // No job folder was made: the agent folder itself never was.
        #expect(!FileManager.default.fileExists(atPath: agentFolderURL.path))
        await jobCenter.shutDown()
    }

    // A sleep under a working brief is saved on the run, so its failure still doesn't
    // count after a relaunch; a run still queued then isn't marked.
    @Test(.timeLimit(.minutes(1)))
    func aSleepUnderABriefIsSavedAndSurvivesARelaunch() async throws {
        let harness = Harness.make()
        defer { harness.remove() }
        await harness.jobCenter.start()
        let (routineRecord, _) = try await makeHourlyRoutine(on: harness.jobCenter)
        let store = await harness.jobCenter.store
        func routineRun(isWorking: Bool) async throws -> JobID {
            var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Run", brief: "brief", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .denyAndCarryOn, createdAt: .now, routineRun: JobRoutineRun(routineID: routineRecord.id, occurrence: nil))
            if isWorking {
                try jobRecord.applyLifecycleEvent(.slotGranted, at: .now)
                try jobRecord.applyLifecycleEvent(.sessionStarted, at: .now)
            }
            try await store.create(jobRecord)
            return jobRecord.id
        }
        let workingRunID = try await routineRun(isWorking: true)
        let queuedRunID = try await routineRun(isWorking: false)

        await harness.jobCenter.noteSystemSlept(from: Date.now.addingTimeInterval(-600), to: .now)
        // The network was gone after the wake, so the brief failed.
        try await store.applyLifecycleEvent(.turnFinished(.failed(reason: .processExitedUnexpectedly(detail: "offline"))), to: workingRunID, at: .now)
        await harness.jobCenter.shutDown()

        let relaunchedJobStore = JobStore(rootDirectoryURL: harness.storeFolderURL, agentFolderURL: harness.scratchFolderURL.appending(path: "agent", directoryHint: .isDirectory))
        _ = try await relaunchedJobStore.loadRecordsFromDisk()
        let workingRun = try #require(await relaunchedJobStore.record(for: workingRunID))
        #expect(workingRun.routineRun?.briefTurnSpannedSleep == true)
        #expect(await relaunchedJobStore.record(for: queuedRunID)?.routineRun?.briefTurnSpannedSleep == false)
        #expect(RoutineRunHistory.consecutiveFailedRunCount(of: routineRecord, in: await relaunchedJobStore.recordsMostRecentFirst()) == 0)
    }

    // A brief that failed during the sleep (a dark wake let the CLI fail before the full
    // wake) is marked too; one that failed before the sleep isn't.
    @Test func aBriefThatFailedDuringTheSleepIsMarked() async throws {
        let scratchFolderURL = FileManager.default.temporaryDirectory
            .appending(path: "openclicky-routine-sleep-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratchFolderURL) }
        let store = JobStore(
            rootDirectoryURL: scratchFolderURL.appending(path: "store", directoryHint: .isDirectory),
            agentFolderURL: scratchFolderURL.appending(path: "agent", directoryHint: .isDirectory)
        )
        _ = try await store.loadRecordsFromDisk()
        let sleepStart = Date(timeIntervalSince1970: 1_800_000_000)
        let sleepEnd = sleepStart.addingTimeInterval(3600)
        func runWhoseBriefFailed(at failureDate: Date) async throws -> JobID {
            let createdAt = sleepStart.addingTimeInterval(-600)
            var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Run", brief: "brief", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .denyAndCarryOn, createdAt: createdAt, routineRun: JobRoutineRun(routineID: RoutineID(uuid: UUID()), occurrence: nil))
            try jobRecord.applyLifecycleEvent(.slotGranted, at: createdAt)
            try jobRecord.applyLifecycleEvent(.sessionStarted, at: createdAt)
            try jobRecord.applyLifecycleEvent(.turnFinished(.failed(reason: .processExitedUnexpectedly(detail: "offline"))), at: failureDate)
            try await store.create(jobRecord)
            return jobRecord.id
        }
        let failedDuringSleepID = try await runWhoseBriefFailed(at: sleepStart.addingTimeInterval(1200))
        let failedBeforeSleepID = try await runWhoseBriefFailed(at: sleepStart.addingTimeInterval(-60))

        #expect(await store.markRoutineBriefTurnsAsSpanningSleep(from: sleepStart, to: sleepEnd).isEmpty)
        #expect(await store.record(for: failedDuringSleepID)?.routineRun?.briefTurnSpannedSleep == true)
        #expect(await store.record(for: failedBeforeSleepID)?.routineRun?.briefTurnSpannedSleep == false)
    }

    // A pause planned before the user turned the routine back on is dropped.
    @Test(.timeLimit(.minutes(1)))
    func aStalePauseIsNotSaved() async throws {
        let harness = Harness.make()
        defer { harness.remove() }
        await harness.jobCenter.start()
        let (routineRecord, _) = try await makeHourlyRoutine(on: harness.jobCenter)
        let routineStore = await harness.jobCenter.routineStore
        let stalePause = RoutineRunDecision(routineID: routineRecord.id, action: .pause(consecutiveFailedRunCount: 3, failureStreakResetAt: routineRecord.failureStreakResetAt), deadline: nil)
        try await harness.jobCenter.routineStore.apply(.turnOn(routineRecord.id), at: .now)
        try await routineStore.carryOut(stalePause, at: .now)
        #expect(await routineStore.routine(for: routineRecord.id)?.activation == .enabled)
        await harness.jobCenter.shutDown()
    }

    // The prune re-check: a run picked for pruning is deleted only if, right then, it is
    // still a prunable routine run (`RoutineRunHistory.isPrunable`).
    @Test func pruningDeletesOnlyARunThatIsStillPrunable() async throws {
        let scratchFolderURL = FileManager.default.temporaryDirectory
            .appending(path: "openclicky-routine-prune-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratchFolderURL) }
        let store = JobStore(
            rootDirectoryURL: scratchFolderURL.appending(path: "store", directoryHint: .isDirectory),
            agentFolderURL: scratchFolderURL.appending(path: "agent", directoryHint: .isDirectory)
        )
        _ = try await store.loadRecordsFromDisk()
        func finishedJob(routineRun: JobRoutineRun?) async throws -> JobID {
            var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Run", brief: "brief", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .denyAndCarryOn, createdAt: .now, routineRun: routineRun)
            try jobRecord.applyLifecycleEvent(.cancelRequested, at: .now)
            // Dismissed, so its card no longer offers Resume and it may be pruned.
            jobRecord.isDismissed = true
            try await store.create(jobRecord)
            return jobRecord.id
        }
        let routineRun = JobRoutineRun(routineID: RoutineID(uuid: UUID()), occurrence: nil)
        let finishedRunID = try await finishedJob(routineRun: routineRun)
        let resumedRunID = try await finishedJob(routineRun: routineRun)
        let usersOwnJobID = try await finishedJob(routineRun: nil)
        // A Resume queued it again after the records were read.
        try await store.applyLifecycleEvent(.resumeRequested, to: resumedRunID, at: .now)

        #expect(try await store.deleteRoutineRunIfStillPrunable(finishedRunID))
        #expect(await store.record(for: finishedRunID) == nil)
        #expect(try await !store.deleteRoutineRunIfStillPrunable(resumedRunID))
        #expect(await store.record(for: resumedRunID)?.lifecycleState == .queued)
        #expect(try await !store.deleteRoutineRunIfStillPrunable(usersOwnJobID))
        #expect(await store.record(for: usersOwnJobID) != nil)
    }
}

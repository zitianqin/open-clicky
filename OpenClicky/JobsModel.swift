//
//  JobsModel.swift
//  OpenClicky
//
//  The app's thin, published view of OpenClickyCore's `JobCenter`, which
//  runs every background job. It mirrors the center's events for the job
//  cards and the panel's Jobs list, forwards directives and card actions to
//  the center, finds Claude Code for each job, and keeps the Mac awake while
//  a job runs. It also publishes the routines and carries out
//  `RoutineScheduler`'s calls. All job and routine logic (queueing,
//  recovery, quit, routing, planning) is the package's; nothing here
//  re-derives it.
//

import AppKit
import Combine
import Foundation
import OpenClickyCore
import os

/// Stream-only notes from a job's current turn (`JobCenterEvent`): tools it
/// asked for that Claude Code doesn't have. Not kept in the record, so
/// they're gone after a relaunch. What the turn was refused is on the record
/// (`JobRecord.latestTurnRefusals`).
struct JobTurnNotes: Equatable {
    var unavailableToolNames: [String] = []
}

/// One card's content: the package's presentation plus the app-side lines
/// that come from the event stream rather than the record.
struct JobCardContent: Identifiable, Equatable {
    let presentation: JobCardPresentation
    /// What the agent is doing now; only while the job is running or needs
    /// the user (the last line can arrive after the job finished).
    let activityLine: String?
    let turnNotes: JobTurnNotes
    /// Why the last button pressed on this card didn't work.
    let actionFailureLine: String?

    var id: JobID { presentation.jobID }
}

/// Created once by `CompanionManager`. `start()` at launch, `shutDown()` on quit.
@MainActor
final class JobsModel: ObservableObject {
    /// Whether jobs can be used; while they can't, the panel says why and
    /// every directive is refused by the center.
    @Published private(set) var availability: JobsAvailability = .unavailable(.notStartedYet)
    /// Every job's record, as the store last published it.
    @Published private(set) var jobRecordsByJobID: [JobID: JobRecord] = [:] {
        didSet {
            stackedJobCards = JobCardPresentation.stackedCards(from: Array(jobRecordsByJobID.values))
            listedJobRecordsMostRecentFirst = RoutineRunHistory.keepingOnlyLatestRunPerRoutine(
                jobRecordsByJobID.values.sorted { $0.wasChangedMoreRecently(than: $1) }
            )
        }
    }
    /// The cards that aren't dismissed, most urgent first: the one place the
    /// card order is worked out, read by the card stack and the shelf.
    @Published private(set) var stackedJobCards: [JobCardPresentation] = []
    /// The jobs the panel's Jobs list shows, most recently changed first:
    /// every job, except each routine's older finished runs.
    @Published private(set) var listedJobRecordsMostRecentFirst: [JobRecord] = []
    /// Every routine, as the routine store last published it, oldest first
    /// (`RoutineRecord.sortedOldestFirst`, the store's own order).
    @Published private(set) var routinesOldestFirst: [RoutineRecord] = []
    /// Why routines are off until the next launch (routines.json couldn't be
    /// read or saved), or nil while they work.
    @Published private(set) var routinesTurnedOffReason: RoutineStoreError?
    /// Why the last action on a routine's Settings row (switch, Turn on,
    /// Delete, Run now) didn't work, until its next action there.
    @Published private(set) var routineActionFailureLineByRoutineID: [RoutineID: String] = [:]
    /// Routines whose Run now is being started, from the click until the
    /// center answers, so a second click finds the button disabled rather
    /// than a refusal (`runAlreadyBeingStarted`).
    @Published private(set) var routineIDsWithRunNowBeingStarted: Set<RoutineID> = []
    /// Job folders in the store that couldn't be read at launch.
    @Published private(set) var recordLoadFailures: [JobRecordLoadFailure] = []
    @Published private(set) var activityLineByJobID: [JobID: String] = [:]
    @Published private(set) var turnNotesByJobID: [JobID: JobTurnNotes] = [:]
    @Published private(set) var actionFailureLineByJobID: [JobID: String] = [:]
    /// Whether the card stack shows every card that isn't dismissed rather
    /// than the first `JobCardPresentation.maximumVisibleCardCount`. App-side
    /// only: it's how the stack is shown, not anything about a job.
    @Published private(set) var isCardStackExpanded = false
    /// Settings › Jobs › Autonomy: the level a new job is created with. A job
    /// keeps the level it started with (`JobRecord.autonomyLevel`), so this
    /// never changes a job that already exists.
    @Published private(set) var autonomyLevelForNewJobs: JobAutonomyLevel
    /// A Jobs list click asked to see a job's card: the shelf opens to show it.
    let cardShowRequests = PassthroughSubject<Void, Never>()
    /// A Jobs list click on a dismissed job, until its un-dismissed record arrives.
    private var jobIDWaitingToBeShown: JobID?

    /// Every record change, with its announcement when it's news
    /// (`JobAnnouncement`: only live changes, never the records loaded at
    /// launch or launch recovery's own changes), and every removal, so the
    /// waiting announcements can be withdrawn once untrue.
    /// `CompanionManager` hands them to `JobAnnouncer`.
    var jobAnnouncementFeed: AnyPublisher<JobAnnouncementFeedEvent, Never> {
        jobAnnouncementFeedSubject.eraseToAnyPublisher()
    }
    private let jobAnnouncementFeedSubject = PassthroughSubject<JobAnnouncementFeedEvent, Never>()

    /// What `RoutineScheduler` must plan again for: the routines changed or
    /// were loaded, jobs became available or not, a routine's run finished,
    /// or routines were turned off. Subscribe before `start()`.
    var routineSchedulerEvents: AnyPublisher<RoutineSchedulerState.Event, Never> {
        routineSchedulerEventsSubject.eraseToAnyPublisher()
    }
    private let routineSchedulerEventsSubject = PassthroughSubject<RoutineSchedulerState.Event, Never>()
    /// The routines by id, as last published; `routinesOldestFirst` is their
    /// listed order. Kept to tell what a routine change changed, for its
    /// announcement.
    private var routinesByRoutineID: [RoutineID: RoutineRecord] = [:] {
        didSet {
            routinesOldestFirst = RoutineRecord.sortedOldestFirst(routinesByRoutineID.values)
        }
    }

    /// Where job folders are made: `~/OpenClicky Jobs`, outside Desktop,
    /// Documents and Downloads so creating it asks for no permission.
    let agentFolderURL: URL

    /// The job records, in Application Support: outside every folder a job's
    /// CLI may write (`JobRecord`), so a job can't edit its own record.
    private static let jobsStoreFolderURL = JobStore.defaultStoreFolderURL

    /// Sent back to the job's agent as the reason when the user presses Deny,
    /// so it can carry on another way.
    private static let deniedApprovalMessage = "The user denied this request."
    /// Where the autonomy setting is saved, as `JobAutonomyLevel`'s raw value.
    /// Nothing saved means `JobAutonomyLevel.defaultLevel`.
    private static let autonomyLevelForNewJobsDefaultsKey = "jobAutonomyLevel"
    /// Named in the power assertion, which `pmset -g assertions` lists.
    private static let keepAwakeReason = "Running OpenClicky background jobs"

    private let jobCenter: JobCenter
    /// The enabled skills each new job gets a copy of.
    private let skillsSettings: SkillsSettings
    /// The enabled connectors each new job gets (only one that asks before
    /// each step keeps them, `JobConnector.attachable`).
    private let connectorsSettings: ConnectorsSettings
    /// The center reports "a job holds a slot" changes on its own executor;
    /// they're passed through this stream so the main actor sees them in order.
    private let anyJobRunningChanges: AsyncStream<Bool>
    private var eventsConsumptionTask: Task<Void, Never>?
    private var anyJobRunningConsumptionTask: Task<Void, Never>?
    /// Held while any job holds a slot, so idle sleep and App Nap don't
    /// suspend a job. Closing the lid still sleeps the Mac.
    private var keepAwakeActivity: NSObjectProtocol?
    /// Set by the center's first availability event, which comes once launch
    /// recovery is over (or jobs couldn't start). Until then a chat turn
    /// doesn't wait for the recall block.
    private var hasSeenAvailabilityAfterLaunchRecovery = false

    private nonisolated static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "JobsModel")

    /// `browserTurnTokenIssuer` gives the running browser broker, read when
    /// each job starts, so a turn whose job asked for the browser can reach it.
    init(skillsSettings: SkillsSettings, connectorsSettings: ConnectorsSettings, browserTurnTokenIssuer: @escaping @Sendable () -> (any BrowserTurnTokenIssuing)?) {
        self.skillsSettings = skillsSettings
        self.connectorsSettings = connectorsSettings
        let agentFolderURL = JobWorkspaceLayout.defaultAgentFolderURL(homeDirectoryURL: URL.homeDirectory)
        self.agentFolderURL = agentFolderURL
        autonomyLevelForNewJobs = Self.readSavedAutonomyLevelForNewJobs()
        let (anyJobRunningChanges, anyJobRunningChangesContinuation) = AsyncStream.makeStream(of: Bool.self)
        self.anyJobRunningChanges = anyJobRunningChanges
        jobCenter = JobCenter(
            storeRootDirectoryURL: Self.jobsStoreFolderURL,
            agentFolderURL: agentFolderURL,
            skillsFolderURLs: SkillLibrary.foldersJobsMustNotHold,
            resolveClaudeJobConfiguration: { await Self.resolveClaudeJobConfiguration(browserTurnTokenIssuer: browserTurnTokenIssuer()) },
            anyJobRunningChanged: Self.makeAnyJobRunningChangeHandler(yieldingInto: anyJobRunningChangesContinuation)
        )
    }

    /// Starts consuming the center's events, then its launch recovery.
    func start() {
        guard eventsConsumptionTask == nil else { return }
        let jobCenterEvents = jobCenter.events
        eventsConsumptionTask = Task { [weak self] in
            for await jobCenterEvent in jobCenterEvents {
                self?.apply(jobCenterEvent)
            }
        }
        let anyJobRunningChanges = anyJobRunningChanges
        anyJobRunningConsumptionTask = Task { [weak self] in
            for await isAnyJobRunning in anyJobRunningChanges {
                self?.keepMacAwake(isAnyJobRunning)
            }
        }
        Task {
            await jobCenter.start()
        }
    }

    /// Stops every running job as interrupted (resumable next launch) and
    /// returns once their processes are gone.
    func shutDown() async {
        await jobCenter.shutDown()
        keepMacAwake(false)
    }

    // MARK: - Autonomy

    /// Settings › Jobs › Autonomy. Saved for the next job; running and
    /// earlier jobs keep their own.
    func setAutonomyLevelForNewJobs(_ autonomyLevel: JobAutonomyLevel) {
        autonomyLevelForNewJobs = autonomyLevel
        UserDefaults.standard.set(autonomyLevel.rawValue, forKey: Self.autonomyLevelForNewJobsDefaultsKey)
    }

    /// A saved value this version doesn't know (written by a newer one, or
    /// edited), or one only routines may have, is logged and read as the
    /// default, which asks before anything.
    private static func readSavedAutonomyLevelForNewJobs() -> JobAutonomyLevel {
        guard let savedRawValue = UserDefaults.standard.string(forKey: autonomyLevelForNewJobsDefaultsKey) else {
            return .defaultLevel
        }
        guard let savedAutonomyLevel = JobAutonomyLevel(rawValue: savedRawValue), !savedAutonomyLevel.isRoutineOnly else {
            logger.error("Unknown or routine-only saved job autonomy level \(savedRawValue, privacy: .public); using the default")
            return .defaultLevel
        }
        return savedAutonomyLevel
    }

    // MARK: - Chat

    /// The "your jobs" block for a chat turn on `chatAgentKind`, or nil:
    /// jobs run on Claude Code only, so a Codex turn gets none, and a turn
    /// before launch recovery is over gets none rather than waiting for it
    /// (recovery ends leftover processes, which can take seconds after a
    /// crash). A block that can't be made is logged and the turn goes
    /// without it. Without a block, continue, cancel and pause are refused by the
    /// parser, which is safe.
    func makeRecallBlock(forChatAgentKind chatAgentKind: AgentKind, newJobAutonomyLevel: JobAutonomyLevel) async -> JobRecallBlock? {
        guard chatAgentKind == .claudeCode, hasSeenAvailabilityAfterLaunchRecovery else { return nil }
        do {
            return try await jobCenter.makeRecallBlock(newJobAutonomyLevel: newJobAutonomyLevel)
        } catch {
            Self.logger.error("Couldn't make the jobs recall block: \(String(describing: error), privacy: .private)")
            return nil
        }
    }

    /// What became of a chat reply's JOB directive, for `CompanionManager`:
    /// the line to say afterwards (nil when the chat's own acknowledgement is
    /// enough: a new job, whose card appears) and the routine it created, if
    /// any, which Settings › Routines opens on for the user's review.
    struct JobDirectiveHandling {
        let lineToSay: String?
        let createdRoutineID: RoutineID?
    }

    /// Carries out a chat reply's JOB directive (a new job gets
    /// `autonomyLevel`; a new routine keeps `userWords`, the turn's own text,
    /// for review). Continue, cancel and pause name the job's or routine's
    /// title, read from its record, so the user hears which one the chat
    /// agent picked even if text it read steered it at another one.
    func handle(
        _ parsedJobDirective: Result<JobDirective, JobDirectiveRejection>,
        chatAgentKind: AgentKind,
        modelIdentifier: String,
        autonomyLevel: JobAutonomyLevel,
        userWords: String
    ) async -> JobDirectiveHandling {
        // Only a start makes a new job, so only a start reads the skill folders
        // again (`SkillsSettings.enabledSkillsForNewJob`); a follow-up keeps the
        // job's own copies, and a routine's runs read them when they start.
        // Connectors are attached the same way, by id and name only.
        let skillsForNewJob: [LibrarySkill]
        let connectorsForNewJob: [JobConnector]
        if case .success(.start) = parsedJobDirective {
            skillsForNewJob = await skillsSettings.enabledSkillsForNewJob()
            connectorsForNewJob = connectorsSettings.enabledConnectors
        } else {
            skillsForNewJob = []
            connectorsForNewJob = []
        }
        let jobDirectiveOutcome = await jobCenter.handle(parsedJobDirective, chatAgentKind: chatAgentKind, modelIdentifier: modelIdentifier, autonomyLevel: autonomyLevel, skillsForNewJob: skillsForNewJob, connectorsForNewJob: connectorsForNewJob, userWords: userWords)
        switch jobDirectiveOutcome {
        case .started:
            return JobDirectiveHandling(lineToSay: nil, createdRoutineID: nil)
        case .followUpQueued(let jobID):
            return JobDirectiveHandling(lineToSay: "Sent that to \(spokenTitle(of: jobID)).", createdRoutineID: nil)
        case .cancelRequested(let jobID):
            return JobDirectiveHandling(lineToSay: "Cancelling \(spokenTitle(of: jobID)).", createdRoutineID: nil)
        case .routineCreated(let createdRoutineRecord):
            // Said even though the chat acknowledged it: the user must hear that
            // nothing runs until they turn it on.
            return JobDirectiveHandling(
                lineToSay: "I've added “\(createdRoutineRecord.title)”. It won't run until you turn it on in Settings.",
                createdRoutineID: createdRoutineRecord.id
            )
        case .routinePaused(let pausedRoutineRecord):
            return JobDirectiveHandling(lineToSay: "Paused “\(pausedRoutineRecord.title)”.", createdRoutineID: nil)
        case .refused(let jobDirectiveRefusal):
            return JobDirectiveHandling(lineToSay: jobDirectiveRefusal.spokenLine, createdRoutineID: nil)
        }
    }

    private func spokenTitle(of jobID: JobID) -> String {
        guard let jobTitle = jobRecordsByJobID[jobID]?.title else { return "that job" }
        return "“\(jobTitle)”"
    }

    // MARK: - Routines

    /// `RoutineScheduler`'s plan: starts the due runs and saves the rest
    /// (`JobCenter.runDueRoutines`). The scheduler reads `skillsForNewRuns`
    /// (`enabledSkillsForNewRuns`) before the conditions, so the folder scan
    /// doesn't sit between reading "awake" and starting a run.
    func runDueRoutines(at now: Date, calendar: Calendar, conditions: RoutineRunConditions, modelIdentifier: String, skillsForNewRuns: [LibrarySkill]) async -> RoutineRunPlan {
        await jobCenter.runDueRoutines(at: now, calendar: calendar, conditions: conditions, modelIdentifier: modelIdentifier, skillsForNewRuns: skillsForNewRuns, connectorsForNewRuns: connectorsSettings.enabledConnectors)
    }

    /// The skills a routine run started now gets: a run is a new job, so the
    /// enabled skills are read again from disk like any new job's.
    func enabledSkillsForNewRuns() async -> [LibrarySkill] {
        await skillsSettings.enabledSkillsForNewJob()
    }

    /// Whether any routine is on, so a plan could start a run. With none, a
    /// plan can only spend or pause nothing and start nothing, so it needs no
    /// skills. Safe to read from the published copy, though it can trail the
    /// store by a moment: creating, editing and turning on all spend every
    /// occurrence up to that moment, so a routine just turned on has nothing
    /// due until time passes, by which point this copy has it.
    var isAnyRoutineEnabled: Bool {
        routinesOldestFirst.contains { $0.activation == .enabled }
    }

    /// The Mac slept from `sleepStart` to `sleepEnd`: routine runs whose brief
    /// it broke count as interrupted, not failed.
    func noteSystemSlept(from sleepStart: Date, to sleepEnd: Date) async {
        await jobCenter.noteSystemSlept(from: sleepStart, to: sleepEnd)
    }

    // MARK: - Settings › Routines

    /// The routine's latest run, whatever its state, for its Settings row.
    func latestRun(ofRoutine routineID: RoutineID) -> JobRecord? {
        RoutineRunHistory.latestRun(ofRoutine: routineID, in: Array(jobRecordsByJobID.values))
    }

    /// Why Run now would be refused for the routine now, from the same rule
    /// and records `JobCenter.runRoutineNow` refuses by, so the button can say
    /// so first.
    func runNowRefusal(of routineRecord: RoutineRecord) -> RoutineRunRefusal? {
        RoutineRunHistory.runNowRefusal(of: routineRecord, in: Array(jobRecordsByJobID.values))
    }

    /// Why routines can't be changed or run, as one line for the Routines tab,
    /// or nil while they can: routines.json couldn't be read or saved, or jobs
    /// are off (another copy of OpenClicky, an unreadable jobs folder). Never
    /// a folder path (the store and center log it, privately), as in the
    /// panel's Jobs section. Not before launch recovery has finished or
    /// while quitting: those are moments, not problems.
    var routinesUnavailableLine: String? {
        switch routinesTurnedOffReason {
        case .couldNotReadRoutinesFile?:
            // Its detail can be a decoder's developer dump; it is logged privately when routines turn off.
            return "Routines are off until OpenClicky restarts: the routines file couldn't be read (it may be from a newer OpenClicky or edited by hand)."
        case .saveFailed(let detail)?:
            return "Routines are off until OpenClicky restarts: they couldn't be saved. \(detail)"
        case .routinesNotLoaded?, .routineAlreadyExists?, .unknownRoutine?:
            // The store turns routines off only for a file it can't read or save.
            return "Routines are off until OpenClicky restarts."
        case nil:
            break
        }
        switch availability {
        case .available, .unavailable(.notStartedYet), .unavailable(.quitting):
            return nil
        case .unavailable(.jobsFolderInUseByAnotherOpenClicky):
            return "Routines are off while another copy of OpenClicky is open."
        case .unavailable(.couldNotLockJobsFolder), .unavailable(.couldNotReadJobsFolder):
            // Its detail can name paths; the center has logged it.
            return "Routines are off: the jobs folder couldn't be opened."
        }
    }

    /// Whether the routine store takes changes and runs now: loaded, and not
    /// turned off.
    var canChangeRoutines: Bool {
        availability == .available && routinesTurnedOffReason == nil
    }

    /// Saves a change made in Settings through the routine store
    /// (`RoutineStore.apply`). Returns why it failed, already logged, or nil.
    func applyRoutineChange(_ routineChange: RoutineChange) async -> RoutineStoreError? {
        do {
            try await jobCenter.routineStore.apply(routineChange, at: Date())
            return nil
        } catch {
            Self.logger.error("A routine change failed: \(error.description, privacy: .private)")
            return error
        }
    }

    /// A change from a routine's row (switch, Turn on, Delete); a failure is
    /// shown on that row until its next action.
    func applyRoutineChangeFromRow(_ routineChange: RoutineChange, for routineID: RoutineID) {
        routineActionFailureLineByRoutineID[routineID] = nil
        Task {
            if let changeFailure = await applyRoutineChange(routineChange) {
                routineActionFailureLineByRoutineID[routineID] = changeFailure.description
            }
        }
    }

    /// Run now from a routine's row: a new run now, with the model given and
    /// the skills enabled now, like any new job. A refusal is logged and shown
    /// on the row.
    func runRoutineNow(_ routineID: RoutineID, modelIdentifier: String) {
        guard routineIDsWithRunNowBeingStarted.insert(routineID).inserted else { return }
        routineActionFailureLineByRoutineID[routineID] = nil
        Task {
            defer { routineIDsWithRunNowBeingStarted.remove(routineID) }
            let skillsForNewRun = await skillsSettings.enabledSkillsForNewJob()
            let startOutcome = await jobCenter.runRoutineNow(routineID, modelIdentifier: modelIdentifier, skillsForNewRun: skillsForNewRun, connectorsForNewRun: connectorsSettings.enabledConnectors)
            if case .refused(let refusal) = startOutcome {
                Self.logger.error("Routine \(routineID.shortID.rawValue, privacy: .public)'s Run now was refused: \(refusal.description, privacy: .private)")
                routineActionFailureLineByRoutineID[routineID] = refusal.description
            }
        }
    }

    /// A routine's new run started: its earlier finished cards are dismissed,
    /// so each routine shows one card, its latest run's. Records and folders
    /// stay (pruning is the center's).
    private func dismissEarlierRunCards(whenRunStarts newRunRecord: JobRecord) {
        let earlierRunJobIDs = RoutineRunHistory.earlierRunCardsToDismiss(whenRunStarts: newRunRecord, in: Array(jobRecordsByJobID.values))
        for earlierRunJobID in earlierRunJobIDs {
            setDismissed(true, for: earlierRunJobID)
        }
    }

    private func apply(_ routineStoreChange: RoutineStoreChange) {
        switch routineStoreChange {
        case .routinesLoaded(let loadedRoutines):
            routinesByRoutineID = Dictionary(uniqueKeysWithValues: loadedRoutines.map { ($0.id, $0) })
            routineSchedulerEventsSubject.send(.routinesOrRunsChanged)
        case .routineChanged(let changedRoutineRecord):
            let previousRoutineRecord = routinesByRoutineID[changedRoutineRecord.id]
            routinesByRoutineID[changedRoutineRecord.id] = changedRoutineRecord
            let routineAnnouncement = JobAnnouncement.forRoutineTransition(from: previousRoutineRecord, to: changedRoutineRecord)
            jobAnnouncementFeedSubject.send(.routineChanged(changedRoutineRecord, newAnnouncement: routineAnnouncement))
            routineSchedulerEventsSubject.send(.routinesOrRunsChanged)
        case .routineRemoved(let removedRoutineID):
            routinesByRoutineID[removedRoutineID] = nil
            routineActionFailureLineByRoutineID[removedRoutineID] = nil
            jobAnnouncementFeedSubject.send(.routineRemoved(removedRoutineID))
            routineSchedulerEventsSubject.send(.routinesOrRunsChanged)
        case .routinesTurnedOff(let routineStoreError):
            // The routines stay listed as last known; nothing runs or saves them
            // until the next launch.
            Self.logger.error("Routines are off until the next launch: \(routineStoreError.description, privacy: .private)")
            routinesTurnedOffReason = routineStoreError
            routineSchedulerEventsSubject.send(.routinesTurnedOff)
        }
    }

    // MARK: - Cards and list

    /// The cards to stack, most urgent first, and how many more there are:
    /// every card that isn't dismissed while the stack is expanded.
    var cardStack: (visibleCards: [JobCardContent], hiddenCardCount: Int) {
        if isCardStackExpanded {
            return (stackedJobCards.map(makeCardContent(for:)), 0)
        }
        let (visibleCardPresentations, hiddenCardCount) = JobCardPresentation.cardStack(ofStackedCards: stackedJobCards)
        return (visibleCardPresentations.map(makeCardContent(for:)), hiddenCardCount)
    }

    /// Once every card fits the collapsed stack, "Show fewer" has nothing to
    /// hide, so the stack collapses; the next overflow starts collapsed again
    /// instead of showing every card at once.
    private func collapseCardStackIfEverythingFits() {
        guard isCardStackExpanded else { return }
        if stackedJobCards.count <= JobCardPresentation.maximumVisibleCardCount {
            isCardStackExpanded = false
        }
    }

    /// "Show k more" and "Show fewer" on the card stack.
    func setCardStackExpanded(_ isExpanded: Bool) {
        isCardStackExpanded = isExpanded
    }

    /// A Jobs list row: brings the job's card back if it was dismissed, and
    /// expands the stack if the card would otherwise sit past the collapsed
    /// stack's cards, so the click always shows it.
    func showCard(of jobID: JobID) {
        guard let shownJobRecord = jobRecordsByJobID[jobID] else { return }
        guard shownJobRecord.isDismissed else {
            cardShowRequests.send()
            expandCardStackIfCardIsHidden(jobID)
            return
        }
        // The shelf is asked to show the card, and the stack expanded if
        // needed, when the un-dismissed record arrives (`apply`): asking now
        // would find no card to show (an empty shelf closes again), and other
        // jobs' changes arriving first could collapse the stack again.
        jobIDWaitingToBeShown = jobID
        Task {
            do {
                try await jobCenter.setDismissed(false, for: jobID)
            } catch {
                let failureDescription = String(describing: error)
                Self.logger.error("Job \(jobID.shortID.rawValue, privacy: .public) couldn't be shown: \(failureDescription, privacy: .private)")
                actionFailureLineByJobID[jobID] = failureDescription
                if jobIDWaitingToBeShown == jobID {
                    jobIDWaitingToBeShown = nil
                }
            }
        }
    }

    /// Expands the stack when the job's card sits past the collapsed stack's
    /// cards, so a Jobs list click always shows it.
    private func expandCardStackIfCardIsHidden(_ jobID: JobID) {
        let collapsedCardStack = JobCardPresentation.cardStack(ofStackedCards: stackedJobCards)
        if !collapsedCardStack.visibleCards.contains(where: { $0.jobID == jobID }) {
            isCardStackExpanded = true
        }
    }

    private func makeCardContent(for cardPresentation: JobCardPresentation) -> JobCardContent {
        let jobID = cardPresentation.jobID
        let isWorkingOrWaitingOnUser: Bool
        switch jobRecordsByJobID[jobID]?.lifecycleState {
        case .running?, .awaitingApproval?:
            isWorkingOrWaitingOnUser = true
        default:
            isWorkingOrWaitingOnUser = false
        }
        return JobCardContent(
            presentation: cardPresentation,
            activityLine: isWorkingOrWaitingOnUser ? activityLineByJobID[jobID] : nil,
            turnNotes: turnNotesByJobID[jobID] ?? JobTurnNotes(),
            actionFailureLine: actionFailureLineByJobID[jobID]
        )
    }

    /// A card button. Details and the Resume warning are the card's own;
    /// everything else goes to the center.
    func perform(_ jobCardAction: JobCardAction, on jobID: JobID) {
        actionFailureLineByJobID[jobID] = nil
        switch jobCardAction {
        case .cancel:
            runCenterAction(on: jobID) { jobCenter in try await jobCenter.cancel(jobID) }
        case .allowOnce(let requestID):
            runCenterAction(on: jobID) { jobCenter in try await jobCenter.answerApproval(of: jobID, requestID: requestID, decision: .allowOnce) }
        case .deny(let requestID):
            runCenterAction(on: jobID) { jobCenter in
                try await jobCenter.answerApproval(of: jobID, requestID: requestID, decision: .deny(message: Self.deniedApprovalMessage))
            }
        case .forceStop:
            runCenterAction(on: jobID) { jobCenter in try await jobCenter.forceStop(jobID) }
        case .resume, .resumeAfterConfirming:
            runCenterAction(on: jobID) { jobCenter in try await jobCenter.resume(jobID) }
        case .dismiss:
            setDismissed(true, for: jobID)
        case .openFolder:
            openFolder(of: jobID)
        case .showDetails:
            break
        }
    }

    /// Hides or brings back a job's card.
    private func setDismissed(_ isDismissed: Bool, for jobID: JobID) {
        runCenterAction(on: jobID) { jobCenter in try await jobCenter.setDismissed(isDismissed, for: jobID) }
    }

    /// Shows the job's folder in a Finder window. Never opens anything in it.
    func openFolder(of jobID: JobID) {
        Task {
            guard let jobWorkspace = await workspace(of: jobID) else { return }
            guard jobWorkspace.isFolderPresent else {
                actionFailureLineByJobID[jobID] = "The job folder is gone"
                return
            }
            if !NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: jobWorkspace.folderURL.path) {
                Self.logger.error("Finder didn't show job \(jobID.shortID.rawValue, privacy: .public)'s folder")
                actionFailureLineByJobID[jobID] = "Finder couldn't show the job folder"
            }
        }
    }

    /// Selects an output file the job reported in Finder, only if it is
    /// inside the job's folder. Revealed, never opened: the path came from a
    /// model, and an app or script must not run from one click.
    func revealOutputFile(reportedPath: String, of jobID: JobID) {
        Task {
            guard let jobWorkspace = await workspace(of: jobID) else { return }
            guard let outputFileURL = jobWorkspace.outputFileURL(forReportedPath: reportedPath) else {
                Self.logger.error("Not revealing an output path outside job \(jobID.shortID.rawValue, privacy: .public)'s folder: \(reportedPath, privacy: .private)")
                actionFailureLineByJobID[jobID] = "That file is outside the job folder"
                return
            }
            guard FileManager.default.fileExists(atPath: outputFileURL.path) else {
                actionFailureLineByJobID[jobID] = "That file isn't in the job folder any more"
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([outputFileURL])
        }
    }

    /// Shows the folder that holds every job, if one has been made yet.
    func openAgentFolder() {
        guard FileManager.default.fileExists(atPath: agentFolderURL.path) else { return }
        if !NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: agentFolderURL.path) {
            Self.logger.error("Finder didn't show the jobs folder")
        }
    }

    /// Selects an unreadable record's folder in Finder.
    func revealRecordFolder(of recordLoadFailure: JobRecordLoadFailure) {
        NSWorkspace.shared.activateFileViewerSelecting([recordLoadFailure.recordFolderURL])
    }

    private func workspace(of jobID: JobID) async -> JobWorkspace? {
        do {
            return try await jobCenter.workspace(for: jobID)
        } catch {
            let failureDescription = String(describing: error)
            Self.logger.error("Job \(jobID.shortID.rawValue, privacy: .public)'s folder: \(failureDescription, privacy: .private)")
            actionFailureLineByJobID[jobID] = failureDescription
            return nil
        }
    }

    /// Runs a card action on the center; a failure is logged and shown on
    /// the job's card until its next action.
    private func runCenterAction(on jobID: JobID, _ centerAction: @escaping (JobCenter) async throws -> Void) {
        Task {
            do {
                try await centerAction(jobCenter)
            } catch {
                // `JobCenterError` describes itself in a line the card can show.
                let failureDescription = String(describing: error)
                Self.logger.error("Job \(jobID.shortID.rawValue, privacy: .public) action failed: \(failureDescription, privacy: .private)")
                actionFailureLineByJobID[jobID] = failureDescription
            }
        }
    }

    // MARK: - Events

    private func apply(_ jobCenterEvent: JobCenterEvent) {
        switch jobCenterEvent {
        case .availabilityChanged(let newAvailability):
            hasSeenAvailabilityAfterLaunchRecovery = true
            availability = newAvailability
            routineSchedulerEventsSubject.send(.routinesOrRunsChanged)
        case .storeChanged(.recordsLoaded(let loadedJobRecords)):
            jobRecordsByJobID = Dictionary(uniqueKeysWithValues: loadedJobRecords.map { ($0.id, $0) })
        case .storeChanged(.recordChanged(let changedJobRecord)):
            let previousJobRecord = jobRecordsByJobID[changedJobRecord.id]
            let previousLifecycleState = previousJobRecord?.lifecycleState
            if changedJobRecord.lifecycleState == .starting, previousLifecycleState != .starting {
                // A new turn: the last turn's activity and notes are over.
                activityLineByJobID[changedJobRecord.id] = nil
                turnNotesByJobID[changedJobRecord.id] = nil
            }
            if previousLifecycleState != changedJobRecord.lifecycleState {
                actionFailureLineByJobID[changedJobRecord.id] = nil
            }
            jobRecordsByJobID[changedJobRecord.id] = changedJobRecord
            collapseCardStackIfEverythingFits()
            if changedJobRecord.id == jobIDWaitingToBeShown, !changedJobRecord.isDismissed {
                jobIDWaitingToBeShown = nil
                expandCardStackIfCardIsHidden(changedJobRecord.id)
                cardShowRequests.send()
            }
            // The loaded records and recovery's changes all come before the
            // first availability event (see `JobCenter.start`).
            let jobAnnouncement = JobAnnouncement.forTransition(
                from: previousJobRecord,
                to: changedJobRecord,
                isLaunchRecoveryOver: hasSeenAvailabilityAfterLaunchRecovery
            )
            jobAnnouncementFeedSubject.send(.jobRecordChanged(changedJobRecord, newAnnouncement: jobAnnouncement))
            if changedJobRecord.routineRun != nil {
                if previousJobRecord == nil, hasSeenAvailabilityAfterLaunchRecovery {
                    dismissEarlierRunCards(whenRunStarts: changedJobRecord)
                }
                // A finished run can pause its routine (the failure streak), which
                // only a plan does: plan again now rather than at the next occurrence.
                if case .finished = changedJobRecord.lifecycleState {
                    if case .finished? = previousLifecycleState {} else {
                        routineSchedulerEventsSubject.send(.routinesOrRunsChanged)
                    }
                }
            }
        case .storeChanged(.recordRemoved(let removedJobID)):
            jobRecordsByJobID[removedJobID] = nil
            activityLineByJobID[removedJobID] = nil
            turnNotesByJobID[removedJobID] = nil
            actionFailureLineByJobID[removedJobID] = nil
            if removedJobID == jobIDWaitingToBeShown {
                jobIDWaitingToBeShown = nil
            }
            collapseCardStackIfEverythingFits()
            jobAnnouncementFeedSubject.send(.jobRecordRemoved(removedJobID))
        case .recordsFailedToLoad(let loadFailures):
            recordLoadFailures = loadFailures
        case .activityChanged(let jobID, let activityLine):
            activityLineByJobID[jobID] = activityLine
        case .requestedToolsUnavailable(let jobID, let toolNames):
            turnNotesByJobID[jobID, default: JobTurnNotes()].unavailableToolNames = toolNames
        case .routineStoreChanged(let routineStoreChange):
            apply(routineStoreChange)
        }
    }

    private func keepMacAwake(_ isAnyJobRunning: Bool) {
        if isAnyJobRunning, keepAwakeActivity == nil {
            // `.userInitiated` includes `.idleSystemSleepDisabled`.
            keepAwakeActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: Self.keepAwakeReason)
        } else if !isAnyJobRunning, let keepAwakeActivity {
            ProcessInfo.processInfo.endActivity(keepAwakeActivity)
            self.keepAwakeActivity = nil
        }
    }

    /// The center calls this on its own executor, so it's made outside the
    /// main actor (a closure formed in this class could be taken for a
    /// main-actor one); the stream hands each change to the main actor in order.
    private nonisolated static func makeAnyJobRunningChangeHandler(
        yieldingInto anyJobRunningChangesContinuation: AsyncStream<Bool>.Continuation
    ) -> JobCenter.AnyJobRunningChangeHandler {
        { isAnyJobRunning in
            anyJobRunningChangesContinuation.yield(isAnyJobRunning)
        }
    }

    // MARK: - Claude Code for jobs

    /// Finds Claude Code and checks it can run, each time a job starts, so
    /// installing, signing in or updating needs no relaunch. Off the main
    /// actor: it runs the CLI and the user's login shell. The time it took
    /// is logged, since every job start waits for it.
    @concurrent
    private nonisolated static func resolveClaudeJobConfiguration(browserTurnTokenIssuer: (any BrowserTurnTokenIssuing)?) async -> Result<ClaudeJobSession.Configuration, JobAgentUnavailableError> {
        let resolutionStartInstant = ContinuousClock.now
        defer {
            logger.notice("Finding Claude Code for a job took \(String(describing: ContinuousClock.now - resolutionStartInstant), privacy: .public)")
        }
        let claudeCode = AgentKind.claudeCode
        guard case .found(let executableURL, let environment) = await AgentExecutableLocator().resolve(claudeCode) else {
            return .failure(JobAgentUnavailableError(detail: "\(claudeCode.displayName) isn't installed. \(claudeCode.installHint)"))
        }
        do {
            switch try await claudeCode.checkSetup(executableURL: executableURL, environment: environment) {
            case .ready:
                return .success(ClaudeJobSession.Configuration(executableURL: executableURL, resolvedEnvironment: environment, connectorLookup: SavedConnectorLookup(), connectorSecretReader: ConnectorSecretKeychain(), browserTurnTokenIssuer: browserTurnTokenIssuer))
            case .notLoggedIn:
                return .failure(JobAgentUnavailableError(detail: "\(claudeCode.displayName) isn't logged in. \(claudeCode.loginHint)"))
            case .needsUpdate(let installedVersion, let minimumTestedVersion):
                return .failure(JobAgentUnavailableError(detail: "\(claudeCode.displayName) \(installedVersion) is older than \(minimumTestedVersion). \(claudeCode.updateHint)"))
            }
        } catch {
            return .failure(JobAgentUnavailableError(detail: "Couldn't check \(claudeCode.displayName): \(error)"))
        }
    }
}

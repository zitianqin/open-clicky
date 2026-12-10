//
//  MeetingHeadsUpScheduler.swift
//  OpenClicky
//
//  Gives a heads-up shortly before each meeting while Settings › Context ›
//  Meeting heads-up is on. It owns only what the package can't: the one
//  wall-clock timer, the system and calendar notifications and the EventKit
//  fetch. What each of them means (`MeetingHeadsUpSchedulerState`) and which
//  meetings get a heads-up and a card (`MeetingHeadsUpPlanner`) are
//  OpenClickyCore's.
//

import AppKit
import Combine
import EventKit
import Foundation
import OpenClickyCore
import os

/// Created once by `CompanionManager` and started with it. Nothing polls:
/// - one `WallClockDeadlineTimer`, re-armed to each plan's `nextDeadline`
///   (the next heads-up moment, the start of a card shown, or the fetch
///   horizon);
/// - `NSWorkspace` `willSleep` and `didWake` (nothing plans in between; the
///   wake plans, so a heads-up still due comes late), `NSSystemClockDidChange`
///   and `NSSystemTimeZoneDidChange`, and `.EKEventStoreChanged` for any
///   store (`object: nil`: Apple documents it as posted for any change to the
///   calendar database), a burst of which becomes one more plan;
/// - the switch, the lead time and the calendar access status.
///
/// The fetch uses an `EventKitCalendarEventSource` of its own (its own store
/// and lock) on a queue of its own, so it never waits behind the chat's
/// agenda read and the main actor never waits on EventKit. Nothing is written
/// to disk: which meetings were announced is kept in memory only.
@MainActor
final class MeetingHeadsUpScheduler: ObservableObject {
    /// The cards the shelf shows, soonest first.
    @Published private(set) var cards: [MeetingHeadsUpGroup] = []

    /// Each plan's heads-ups to give now, soonest first, for the announcer
    /// to say. Until it does, each is only logged (privately).
    var headsUpsGiven: AnyPublisher<[MeetingHeadsUpGroup], Never> {
        headsUpsGivenSubject.eraseToAnyPublisher()
    }
    private let headsUpsGivenSubject = PassthroughSubject<[MeetingHeadsUpGroup], Never>()

    private let meetingHeadsUpSettings: MeetingHeadsUpSettings
    private let calendarAccessState: CalendarAccessState
    private let calendarEventSource = EventKitCalendarEventSource()
    private let candidateFetchQueue = DispatchQueue(label: "com.openclicky.OpenClicky.MeetingHeadsUpScheduler.fetch", qos: .utility)

    private var schedulerState = MeetingHeadsUpSchedulerState()
    /// Made in `start()`, which gives it its handler; armed only by a plan.
    private var deadlineTimer: WallClockDeadlineTimer?
    private var notificationObservers: [(center: NotificationCenter, observer: NSObjectProtocol)] = []
    private var settingsCancellables = Set<AnyCancellable>()
    /// The effects of every event, carried out one list after another, so an
    /// older plan's timer is never armed after a newer one's.
    private var latestEffectsTask: Task<Void, Never>?
    private var hasStarted = false

    private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "MeetingHeadsUpScheduler")

    init(meetingHeadsUpSettings: MeetingHeadsUpSettings, calendarAccessState: CalendarAccessState) {
        self.meetingHeadsUpSettings = meetingHeadsUpSettings
        self.calendarAccessState = calendarAccessState
    }

    /// Starts listening. The switch's and the access status's current values
    /// come first, so the first plan comes at once when both allow it.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        deadlineTimer = WallClockDeadlineTimer { [weak self] in
            self?.handle(.deadlineReached)
        }

        // The publishers emit before their properties change, so each sink
        // uses the value it's given. A plan reads the lead time when it runs,
        // which is after the change.
        meetingHeadsUpSettings.$isMeetingHeadsUpEnabled
            .removeDuplicates()
            .sink { [weak self] isMeetingHeadsUpEnabled in
                self?.handle(.switchChanged(isOn: isMeetingHeadsUpEnabled))
            }
            .store(in: &settingsCancellables)
        meetingHeadsUpSettings.$leadTime
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                self?.handle(.leadTimeChanged)
            }
            .store(in: &settingsCancellables)
        calendarAccessState.$calendarAccessStatus
            .map { $0 == .fullAccess }
            .removeDuplicates()
            .sink { [weak self] isFullAccess in
                self?.handle(.accessChanged(isFullAccess: isFullAccess))
            }
            .store(in: &settingsCancellables)

        let workspaceNotificationCenter = NSWorkspace.shared.notificationCenter
        observe(NSWorkspace.willSleepNotification, on: workspaceNotificationCenter, as: .systemWillSleep)
        observe(NSWorkspace.didWakeNotification, on: workspaceNotificationCenter, as: .systemDidWake)
        observe(.NSSystemClockDidChange, on: .default, as: .clockOrTimeZoneChanged)
        observe(.NSSystemTimeZoneDidChange, on: .default, as: .clockOrTimeZoneChanged)
        observe(.EKEventStoreChanged, on: .default, as: .calendarChanged)
    }

    /// Dismiss on a card: it goes and stays gone. Its meetings were already
    /// announced, so nothing is said again.
    func dismissCard(withID cardID: MeetingHeadsUpGroup.ID) {
        schedulerState.dismissCard(withID: cardID)
        publishCards()
    }

    /// Delivered on the main queue whatever thread posts it (EventKit and the
    /// clock notifications don't document theirs), so the handler can say
    /// it's on the main actor.
    private func observe(_ notificationName: Notification.Name, on notificationCenter: NotificationCenter, as schedulerEvent: MeetingHeadsUpSchedulerState.Event) {
        let observer = notificationCenter.addObserver(forName: notificationName, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handle(schedulerEvent)
            }
        }
        notificationObservers.append((notificationCenter, observer))
    }

    deinit {
        for (notificationCenter, observer) in notificationObservers {
            notificationCenter.removeObserver(observer)
        }
    }

    // MARK: - Events and effects

    private func handle(_ schedulerEvent: MeetingHeadsUpSchedulerState.Event) {
        carryOut(schedulerState.handle(schedulerEvent))
        publishCards()
    }

    private func publishCards() {
        if cards != schedulerState.cards {
            cards = schedulerState.cards
        }
    }

    private func carryOut(_ effects: [MeetingHeadsUpSchedulerState.Effect]) {
        guard !effects.isEmpty else { return }
        let previousEffectsTask = latestEffectsTask
        latestEffectsTask = Task { [weak self] in
            await previousEffectsTask?.value
            for effect in effects {
                await self?.carryOut(effect)
            }
        }
    }

    private func carryOut(_ effect: MeetingHeadsUpSchedulerState.Effect) async {
        switch effect {
        case .plan:
            await plan()
        case .giveHeadsUps(let groups):
            for group in groups {
                let spokenLine = MeetingHeadsUpText.spokenLine(for: group, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
                Self.logger.notice("Meeting heads-up: \(spokenLine, privacy: .private)")
            }
            headsUpsGivenSubject.send(groups)
        case .armTimer(let deadline):
            deadlineTimer?.arm(at: deadline)
        case .disarmTimer:
            deadlineTimer?.disarm()
        }
    }

    /// Fetches the planner's window, then plans with the announced set, the
    /// lead time and sleep as they are once the fetch is back, at that
    /// moment, so the deadline it arms is after now however long EventKit
    /// took. `autoupdatingCurrent` follows a time-zone change without a
    /// relaunch.
    private func plan() async {
        let fetchWindow = MeetingHeadsUpPlanner.fetchWindow(at: Date())
        let fetchResult = await Self.fetchCandidates(from: calendarEventSource, in: fetchWindow, on: candidateFetchQueue)
        let planDate = Date()
        let planOutcome: MeetingHeadsUpSchedulerState.PlanOutcome
        switch fetchResult {
        case .success(let candidates):
            let meetingPlan = MeetingHeadsUpPlanner.plan(
                candidates: candidates,
                occurrencesAlreadyAnnounced: schedulerState.occurrencesAlreadyAnnounced,
                now: planDate,
                leadTime: meetingHeadsUpSettings.leadTime,
                isSystemAsleep: schedulerState.isSystemAsleep
            )
            Self.logger.notice("Planned meeting heads-ups: \(candidates.count, privacy: .public) events, \(meetingPlan.headsUpsToGiveNow.count, privacy: .public) to give, \(meetingPlan.cardsToShow.count, privacy: .public) cards; next deadline \(String(describing: meetingPlan.nextDeadline), privacy: .public)")
            planOutcome = .planned(meetingPlan)
        case .failure(.accessNotGranted(let accessStatus)):
            Self.logger.notice("Meeting heads-ups off: calendar access is \(String(describing: accessStatus), privacy: .public)")
            // Keeps the Context tab's line true if access was revoked since
            // the window last read it.
            calendarAccessState.noteAccessStatusFoundByRead(accessStatus)
            planOutcome = .accessNotGranted
        }
        // Queued behind this list (`carryOut` chains every list), so the
        // plan's own arm and any further pass come after it.
        carryOut(schedulerState.planFinished(planOutcome, at: planDate))
        publishCards()
    }

    /// Runs the blocking EventKit fetch on `candidateFetchQueue`, so no
    /// cooperative-pool thread or the main actor is held while it runs.
    private nonisolated static func fetchCandidates(
        from calendarEventSource: EventKitCalendarEventSource,
        in fetchWindow: DateInterval,
        on candidateFetchQueue: DispatchQueue
    ) async -> Result<[UpcomingMeetingCandidate], CalendarEventFetchFailure> {
        await withCheckedContinuation { continuation in
            candidateFetchQueue.async {
                continuation.resume(returning: Result { () throws(CalendarEventFetchFailure) in
                    try calendarEventSource.upcomingMeetingCandidates(in: fetchWindow)
                })
            }
        }
    }
}

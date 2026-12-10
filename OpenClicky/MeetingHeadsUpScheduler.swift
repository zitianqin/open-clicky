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

    /// What `JobAnnouncer` hears: the cards shown after every change (so a
    /// heads-up whose card went is withdrawn), then each heads-up a plan
    /// gives, soonest first. A plan publishes its cards before its heads-ups
    /// are handed over (they're an effect, carried out later), so each
    /// heads-up finds its card shown.
    var jobAnnouncementFeed: AnyPublisher<JobAnnouncementFeedEvent, Never> {
        let cardChanges = $cards
            .map { shownCards in JobAnnouncementFeedEvent.meetingCardsChanged(shownCardIDs: Set(shownCards.map(\.id))) }
        let headsUps = headsUpsGivenSubject
            .flatMap { groups in groups.publisher }
            .map { group in
                JobAnnouncementFeedEvent.meetingHeadsUpGiven(
                    JobAnnouncement.forMeetingHeadsUp(group, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
                )
            }
        return cardChanges.merge(with: headsUps).eraseToAnyPublisher()
    }
    private let headsUpsGivenSubject = PassthroughSubject<[MeetingHeadsUpGroup], Never>()

    private let meetingHeadsUpSettings: MeetingHeadsUpSettings
    private let calendarAccessState: CalendarAccessState
    private let calendarEventSource = EventKitCalendarEventSource()
    private let candidateFetchQueue = DispatchQueue(label: "com.openclicky.OpenClicky.MeetingHeadsUpScheduler.fetch", qos: .utility)

    private var schedulerState = MeetingHeadsUpSchedulerState()
    /// Made in `start()`, which gives it its handler; armed only by a plan.
    private var deadlineTimer: WallClockDeadlineTimer?
    private let notificationObservations = NotificationObservations()
    private var settingsCancellables = Set<AnyCancellable>()
    /// The effects of every event, carried out one list after another, so an
    /// older plan's timer is never armed after a newer one's.
    private let effectChain = SerialEffectChain<MeetingHeadsUpSchedulerState.Effect>()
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
        observe(NSWorkspace.willSleepNotification, on: workspaceNotificationCenter, as: .systemWillSleep, rereadingAccess: false)
        observe(NSWorkspace.didWakeNotification, on: workspaceNotificationCenter, as: .systemDidWake, rereadingAccess: true)
        observe(.NSSystemClockDidChange, on: .default, as: .clockOrTimeZoneChanged, rereadingAccess: true)
        observe(.NSSystemTimeZoneDidChange, on: .default, as: .clockOrTimeZoneChanged, rereadingAccess: true)
        observe(.EKEventStoreChanged, on: .default, as: .calendarChanged, rereadingAccess: true)
    }

    /// Dismiss on a card: it goes and stays gone. Its meetings were already
    /// announced, so nothing is said again.
    func dismissCard(withID cardID: MeetingHeadsUpGroup.ID) {
        schedulerState.dismissCard(withID: cardID)
        publishCards()
    }

    /// `rereadingAccess`: the access status is read again first, since it
    /// can't be observed. Access granted in System Settings then turns
    /// heads-ups on at the next wake, clock change or calendar change, not
    /// only when OpenClicky's Settings or menu panel opens.
    private func observe(
        _ notificationName: Notification.Name,
        on notificationCenter: NotificationCenter,
        as schedulerEvent: MeetingHeadsUpSchedulerState.Event,
        rereadingAccess: Bool
    ) {
        notificationObservations.observe(notificationName, on: notificationCenter) { [weak self] in
            guard let self else { return }
            if rereadingAccess {
                calendarAccessState.refreshCalendarAccessStatus()
            }
            handle(schedulerEvent)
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
        effectChain.carryOut(effects) { [weak self] effect in
            await self?.carryOut(effect)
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
            Self.logger.notice("Meeting heads-ups: next deadline \(String(describing: deadline), privacy: .public)")
            deadlineTimer?.arm(at: deadline)
        case .disarmTimer:
            deadlineTimer?.disarm()
        }
    }

    /// Fetches the planner's window, then hands the events to the state,
    /// which plans with the lead time as it is once the fetch is back, at
    /// that moment, so the deadline it arms is after now however long
    /// EventKit took.
    private func plan() async {
        let fetchWindow = MeetingHeadsUpPlanner.fetchWindow(at: Date())
        let fetchResult = await Self.fetchCandidates(from: calendarEventSource, in: fetchWindow, on: candidateFetchQueue)
        let fetchOutcome: MeetingHeadsUpSchedulerState.FetchOutcome
        switch fetchResult {
        case .success(let candidates):
            Self.logger.notice("Meeting heads-ups: fetched \(candidates.count, privacy: .public) events")
            fetchOutcome = .fetched(candidates)
        case .failure(.accessNotGranted(let accessStatus)):
            Self.logger.notice("Meeting heads-ups off: calendar access is \(String(describing: accessStatus), privacy: .public)")
            // Keeps the Context tab's line true if access was revoked since
            // the window last read it.
            calendarAccessState.noteAccessStatusFoundByRead(accessStatus)
            fetchOutcome = .accessNotGranted
        }
        // Queued behind this list (`carryOut` chains every list), so the
        // plan's own arm and any further pass come after it.
        carryOut(schedulerState.planFinished(fetchOutcome, leadTime: meetingHeadsUpSettings.leadTime, at: Date()))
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

import Foundation

// What the app's meeting heads-up scheduler does about each thing it hears, without its
// timer, notifications or EventKit, so the rules are a table test. The app
// (`MeetingHeadsUpScheduler`) turns its notifications, the settings and its one timer into
// `Event`s, hands each to `handle`, carries out the `Effect`s it gets back in order, and
// hands each fetch's result to `planFinished`, which runs `MeetingHeadsUpPlanner` with
// what it remembers (the announced set, sleep). The app shows `cards`.
//
// - Active only while the switch is on and calendar access is full. Becoming active plans;
//   becoming inactive (the switch turned off, access lost, or a fetch finding it gone)
//   clears the cards and disarms the timer, and nothing plans until it is active again.
//   The announced set is kept, so turning the switch off and on can't repeat a heads-up.
// - Asleep plans nothing: between `willSleep` and `didWake` a deadline or a calendar change
//   is dropped, and the wake plans, which gives a heads-up still due late.
// - One plan at a time (`PlanPassCoalescer`): a burst of calendar change notifications
//   while a plan runs becomes one more pass.
public struct MeetingHeadsUpSchedulerState: Hashable, Sendable {
    public enum Event: Hashable, Sendable {
        // `NSWorkspace.willSleepNotification`.
        case systemWillSleep
        // `NSWorkspace.didWakeNotification`.
        case systemDidWake
        // The wall clock was set or the time zone changed: floating events move, and the
        // armed deadline may be wrong.
        case clockOrTimeZoneChanged
        // `.EKEventStoreChanged`: an event was added, edited or removed somewhere.
        case calendarChanged
        // The Meeting heads-up switch, as it is now.
        case switchChanged(isOn: Bool)
        // The lead time changed: a heads-up may now be due, or due later.
        case leadTimeChanged
        // The calendar access status, read again: only full access reads events.
        case accessChanged(isFullAccess: Bool)
        // The one timer reached the plan's `nextDeadline`.
        case deadlineReached
    }

    public enum Effect: Hashable, Sendable {
        // Fetch the candidates for `MeetingHeadsUpPlanner.fetchWindow(at:)` and hand the
        // result to `planFinished`.
        case plan
        // Give these heads-ups (soonest first).
        case giveHeadsUps([MeetingHeadsUpGroup])
        // Set the one wall-clock timer to fire at this date.
        case armTimer(at: Date)
        // Set the timer to never fire.
        case disarmTimer
    }

    // What one plan's fetch gave.
    public enum FetchOutcome: Hashable, Sendable {
        // Every event in the fetch window; the planner picks the meetings.
        case fetched([UpcomingMeetingCandidate])
        // The source found access gone (revoked since the status was last read).
        case accessNotGranted
    }

    // An announced or dismissed occurrence is forgotten once its start is this far past:
    // the sets stay a day's meetings long, and only a clock set back by more than a day
    // could then repeat a heads-up.
    static let forgetOccurrencesStartedBefore: TimeInterval = 24 * 60 * 60

    // The cards the shelf shows, soonest first: the last plan's, less the dismissed ones,
    // and none while inactive.
    public private(set) var cards: [MeetingHeadsUpGroup] = []
    // Memory only (Revision 1 item 3): a relaunch inside a lead window announces once more.
    private(set) var occurrencesAlreadyAnnounced: Set<UpcomingMeetingOccurrence> = []
    private(set) var isSystemAsleep = false
    private var isSwitchOn = false
    private var hasFullAccess = false
    // A dismissed card stays gone at later plans; one more meeting announced in its minute
    // brings it back, since that meeting wasn't on the card the user dismissed.
    private var dismissedOccurrences: Set<UpcomingMeetingOccurrence> = []
    private var planPasses = PlanPassCoalescer()

    public init() {}

    private var isActive: Bool { isSwitchOn && hasFullAccess }

    public mutating func handle(_ event: Event) -> [Effect] {
        switch event {
        case .systemWillSleep:
            isSystemAsleep = true
            return []
        case .systemDidWake:
            isSystemAsleep = false
            return requestPlan()
        case .switchChanged(let isOn):
            return changeActivity { $0.isSwitchOn = isOn }
        case .accessChanged(let isFullAccess):
            return changeActivity { $0.hasFullAccess = isFullAccess }
        case .clockOrTimeZoneChanged, .calendarChanged, .leadTimeChanged, .deadlineReached:
            return requestPlan()
        }
    }

    // The fetch a `plan` effect made came back at `now`: plan with the lead time as it is
    // now and what this remembers, then remember what the plan announced, show its cards,
    // give its heads-ups and arm its deadline, and plan once more if something changed
    // meanwhile. A fetch finishing after the scheduler went inactive changes nothing: its
    // cards and heads-ups are for a switch that is now off.
    public mutating func planFinished(_ fetchOutcome: FetchOutcome, leadTime: MeetingHeadsUpLeadTime, at now: Date) -> [Effect] {
        var effects: [Effect] = []
        if case .accessNotGranted = fetchOutcome {
            effects = changeActivity { $0.hasFullAccess = false }
        }
        // Inactive or asleep, no further pass may start: asleep plans nothing (the wake
        // plans), and while inactive the coalescer would be left with a plan in flight that
        // nobody runs, so nothing would ever plan again.
        if !isActive || isSystemAsleep {
            planPasses.dropWantedPass()
        }
        let startsAnotherPass = planPasses.planFinished()
        guard isActive, case .fetched(let candidates) = fetchOutcome else { return effects }

        let plan = MeetingHeadsUpPlanner.plan(
            candidates: candidates,
            occurrencesAlreadyAnnounced: occurrencesAlreadyAnnounced,
            now: now,
            leadTime: leadTime,
            isSystemAsleep: isSystemAsleep
        )
        occurrencesAlreadyAnnounced.formUnion(plan.occurrencesToMark)
        forgetOccurrences(startedBefore: now.addingTimeInterval(-Self.forgetOccurrencesStartedBefore))
        cards = plan.cardsToShow.filter(isShown)
        if !plan.headsUpsToGiveNow.isEmpty {
            effects.append(.giveHeadsUps(plan.headsUpsToGiveNow))
        }
        effects.append(.armTimer(at: plan.nextDeadline))
        if startsAnotherPass {
            effects.append(.plan)
        }
        return effects
    }

    // Dismiss on a card: it goes now and at every later plan. Its meetings were announced,
    // so nothing is said again.
    public mutating func dismissCard(withID cardID: MeetingHeadsUpGroup.ID) {
        guard let dismissedCard = cards.first(where: { $0.id == cardID }) else { return }
        dismissedOccurrences.formUnion(dismissedCard.meetings.map(\.occurrence))
        cards.removeAll { $0.id == cardID }
    }

    private func isShown(_ card: MeetingHeadsUpGroup) -> Bool {
        card.meetings.contains { !dismissedOccurrences.contains($0.occurrence) }
    }

    private mutating func forgetOccurrences(startedBefore oldestKeptStart: Date) {
        occurrencesAlreadyAnnounced = occurrencesAlreadyAnnounced.filter { $0.startDate >= oldestKeptStart }
        dismissedOccurrences = dismissedOccurrences.filter { $0.startDate >= oldestKeptStart }
    }

    private mutating func changeActivity(_ change: (inout MeetingHeadsUpSchedulerState) -> Void) -> [Effect] {
        let wasActive = isActive
        change(&self)
        switch (wasActive, isActive) {
        case (false, true):
            return requestPlan()
        case (true, false):
            cards = []
            planPasses.dropWantedPass()
            return [.disarmTimer]
        case (true, true), (false, false):
            return []
        }
    }

    private mutating func requestPlan() -> [Effect] {
        guard isActive, !isSystemAsleep else { return [] }
        return planPasses.requestPlan() ? [.plan] : []
    }
}

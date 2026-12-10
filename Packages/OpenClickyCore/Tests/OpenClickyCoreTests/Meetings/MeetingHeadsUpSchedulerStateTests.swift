import Foundation
import Testing
@testable import OpenClickyCore

// Given the meeting scheduler's events and fetches in order, what it plans, says, shows and
// arms.
struct MeetingHeadsUpSchedulerStateTests {
    private typealias Fixtures = MeetingTestFixtures
    private static let start = Fixtures.designReviewStart
    private static let headsUpMoment = start.addingTimeInterval(-Fixtures.minutes(5))

    private static func activeState() -> MeetingHeadsUpSchedulerState {
        var schedulerState = MeetingHeadsUpSchedulerState()
        _ = schedulerState.handle(.accessChanged(isFullAccess: true))
        #expect(schedulerState.handle(.switchChanged(isOn: true)) == [.plan])
        return schedulerState
    }

    // The fetch the `plan` effect made came back with these events at `now`.
    private static func fetched(
        _ candidates: [UpcomingMeetingCandidate],
        into schedulerState: inout MeetingHeadsUpSchedulerState,
        at now: Date
    ) -> [MeetingHeadsUpSchedulerState.Effect] {
        schedulerState.planFinished(.fetched(candidates), leadTime: .fiveMinutes, at: now)
    }

    private static func heardHeadsUps(_ effects: [MeetingHeadsUpSchedulerState.Effect]) -> [[String?]] {
        effects.flatMap { effect -> [[String?]] in
            guard case .giveHeadsUps(let groups) = effect else { return [] }
            return groups.map { $0.meetings.map(\.title) }
        }
    }

    @Test func itPlansOnlyWithTheSwitchOnAndFullAccess() {
        var schedulerState = MeetingHeadsUpSchedulerState()
        #expect(schedulerState.handle(.switchChanged(isOn: true)).isEmpty)
        #expect(schedulerState.handle(.calendarChanged).isEmpty)
        #expect(schedulerState.handle(.accessChanged(isFullAccess: true)) == [.plan])
    }

    @Test func aHeadsUpIsGivenOnceAndItsCardStaysUntilTheStart() {
        var schedulerState = Self.activeState()
        let designReview = Fixtures.meeting()
        let firstEffects = Self.fetched([designReview], into: &schedulerState, at: Self.headsUpMoment)
        #expect(Self.heardHeadsUps(firstEffects) == [["Design review"]])
        #expect(firstEffects.last == .armTimer(at: Self.start))
        #expect(schedulerState.cards.map(\.meetings) == [[designReview]])

        // The next plan, a minute later, finds it announced: the card, but no second line.
        let laterNow = Self.headsUpMoment.addingTimeInterval(60)
        #expect(schedulerState.handle(.calendarChanged) == [.plan])
        #expect(Self.fetched([designReview], into: &schedulerState, at: laterNow) == [.armTimer(at: Self.start)])
        #expect(schedulerState.cards.count == 1)

        // At the start the card goes.
        #expect(schedulerState.handle(.deadlineReached) == [.plan])
        _ = Self.fetched([designReview], into: &schedulerState, at: Self.start)
        #expect(schedulerState.cards.isEmpty)
    }

    // Asleep plans nothing (a deadline in a dark wake, a calendar sync); the wake plans,
    // and a heads-up still due comes late then.
    @Test func asleepPlansNothingAndTheWakePlans() {
        var schedulerState = Self.activeState()
        _ = Self.fetched([], into: &schedulerState, at: Self.headsUpMoment.addingTimeInterval(-Fixtures.minutes(10)))
        #expect(schedulerState.handle(.systemWillSleep).isEmpty)
        #expect(schedulerState.handle(.deadlineReached).isEmpty)
        #expect(schedulerState.handle(.calendarChanged).isEmpty)
        #expect(schedulerState.handle(.systemDidWake) == [.plan])

        let wakeNow = Self.start.addingTimeInterval(-Fixtures.minutes(2))
        #expect(Self.heardHeadsUps(Self.fetched([Fixtures.meeting()], into: &schedulerState, at: wakeNow)) == [["Design review"]])
    }

    // A change while a plan runs, then sleep before it finishes: no second pass starts
    // asleep, and the wake plans.
    @Test func aPassWantedBeforeSleepWaitsForTheWake() {
        var schedulerState = Self.activeState()
        #expect(schedulerState.handle(.calendarChanged).isEmpty)
        #expect(schedulerState.handle(.systemWillSleep).isEmpty)
        #expect(!Self.fetched([], into: &schedulerState, at: Self.headsUpMoment).contains(.plan))
        #expect(schedulerState.handle(.systemDidWake) == [.plan])
    }

    // A burst of `.EKEventStoreChanged` while a plan runs becomes one more pass.
    @Test func changesWhileAPlanRunsBecomeOneMorePass() {
        var schedulerState = Self.activeState()
        #expect(schedulerState.handle(.calendarChanged).isEmpty)
        #expect(schedulerState.handle(.calendarChanged).isEmpty)
        #expect(schedulerState.handle(.leadTimeChanged).isEmpty)
        #expect(Self.fetched([], into: &schedulerState, at: Self.headsUpMoment).last == .plan)
        #expect(Self.fetched([], into: &schedulerState, at: Self.headsUpMoment).last != .plan)
    }

    // Turning the switch off, a revoke seen in Settings and a fetch finding access gone
    // all clear the cards and disarm; a fetch finishing afterwards changes nothing.
    @Test(arguments: [
        MeetingHeadsUpSchedulerState.Event.switchChanged(isOn: false),
        MeetingHeadsUpSchedulerState.Event.accessChanged(isFullAccess: false),
    ])
    func goingInactiveClearsTheCardsAndDisarms(_ inactivatingEvent: MeetingHeadsUpSchedulerState.Event) {
        var schedulerState = Self.activeState()
        _ = Self.fetched([Fixtures.meeting()], into: &schedulerState, at: Self.headsUpMoment)
        #expect(schedulerState.cards.count == 1)

        #expect(schedulerState.handle(.calendarChanged) == [.plan])
        #expect(schedulerState.handle(inactivatingEvent) == [.disarmTimer])
        #expect(schedulerState.cards.isEmpty)
        #expect(Self.fetched([Fixtures.meeting()], into: &schedulerState, at: Self.headsUpMoment).isEmpty)
        #expect(schedulerState.cards.isEmpty)
        #expect(schedulerState.handle(.deadlineReached).isEmpty)
    }

    // A fetch finding access gone clears the cards; a pass asked for meanwhile is dropped,
    // not left in flight, so access granted again plans at once.
    @Test func aFetchFindingAccessGoneClearsTheCardsAndLeavesNothingInFlight() {
        var schedulerState = Self.activeState()
        _ = Self.fetched([Fixtures.meeting()], into: &schedulerState, at: Self.headsUpMoment)
        #expect(schedulerState.handle(.calendarChanged) == [.plan])
        #expect(schedulerState.handle(.calendarChanged).isEmpty)
        #expect(schedulerState.planFinished(.accessNotGranted, leadTime: .fiveMinutes, at: Self.headsUpMoment) == [.disarmTimer])
        #expect(schedulerState.cards.isEmpty)
        #expect(schedulerState.handle(.accessChanged(isFullAccess: true)) == [.plan])
    }

    // Off and on again keeps what was announced: the card comes back, the line doesn't.
    @Test func turningTheSwitchOffAndOnDoesntRepeatAHeadsUp() {
        var schedulerState = Self.activeState()
        _ = Self.fetched([Fixtures.meeting()], into: &schedulerState, at: Self.headsUpMoment)
        _ = schedulerState.handle(.switchChanged(isOn: false))
        #expect(schedulerState.handle(.switchChanged(isOn: true)) == [.plan])
        let laterNow = Self.headsUpMoment.addingTimeInterval(60)
        #expect(Self.heardHeadsUps(Self.fetched([Fixtures.meeting()], into: &schedulerState, at: laterNow)).isEmpty)
        #expect(schedulerState.cards.count == 1)
    }

    // Dismiss removes the card and says nothing again; a meeting announced later in the
    // same minute brings the card back, since the user never saw it.
    @Test func aDismissedCardStaysGoneUntilItsMinuteGetsANewMeeting() throws {
        var schedulerState = Self.activeState()
        let designReview = Fixtures.meeting()
        _ = Self.fetched([designReview], into: &schedulerState, at: Self.headsUpMoment)
        let cardID = try #require(schedulerState.cards.first?.id)
        schedulerState.dismissCard(withID: cardID)
        #expect(schedulerState.cards.isEmpty)

        _ = schedulerState.handle(.calendarChanged)
        let laterNow = Self.headsUpMoment.addingTimeInterval(60)
        #expect(Self.fetched([designReview], into: &schedulerState, at: laterNow) == [.armTimer(at: Self.start)])
        #expect(schedulerState.cards.isEmpty)

        _ = schedulerState.handle(.calendarChanged)
        let budgetSync = Fixtures.meeting("Budget sync", identifier: "budget-sync@example.com")
        _ = Self.fetched([designReview, budgetSync], into: &schedulerState, at: laterNow)
        #expect(schedulerState.cards.map { $0.meetings.map(\.title) } == [["Budget sync", "Design review"]])
    }

    // The announced set forgets occurrences that started over a day ago.
    @Test func announcedOccurrencesAreForgottenADayAfterTheirStart() {
        var schedulerState = Self.activeState()
        _ = Self.fetched([Fixtures.meeting()], into: &schedulerState, at: Self.headsUpMoment)
        #expect(schedulerState.occurrencesAlreadyAnnounced.count == 1)

        let justUnderADayLater = Self.start.addingTimeInterval(MeetingHeadsUpSchedulerState.forgetOccurrencesStartedBefore - 1)
        _ = schedulerState.handle(.deadlineReached)
        _ = Self.fetched([], into: &schedulerState, at: justUnderADayLater)
        #expect(schedulerState.occurrencesAlreadyAnnounced.count == 1)

        let overADayLater = Self.start.addingTimeInterval(MeetingHeadsUpSchedulerState.forgetOccurrencesStartedBefore + 1)
        _ = schedulerState.handle(.deadlineReached)
        _ = Self.fetched([], into: &schedulerState, at: overADayLater)
        #expect(schedulerState.occurrencesAlreadyAnnounced.isEmpty)
    }
}

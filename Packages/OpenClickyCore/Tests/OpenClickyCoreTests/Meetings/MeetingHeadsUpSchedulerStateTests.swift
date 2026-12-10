import Foundation
import Testing
@testable import OpenClickyCore

// Given the meeting scheduler's events and plans in order, what it plans, says, shows and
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

    // The planner's real answer for these meetings at `now`, as the app makes it.
    private static func plan(_ candidates: [UpcomingMeetingCandidate], with schedulerState: MeetingHeadsUpSchedulerState, at now: Date) -> MeetingHeadsUpPlan {
        MeetingHeadsUpPlanner.plan(
            candidates: candidates,
            occurrencesAlreadyAnnounced: schedulerState.occurrencesAlreadyAnnounced,
            now: now,
            leadTime: .fiveMinutes,
            isSystemAsleep: schedulerState.isSystemAsleep
        )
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
        let firstPlan = Self.plan([designReview], with: schedulerState, at: Self.headsUpMoment)
        let firstEffects = schedulerState.planFinished(.planned(firstPlan), at: Self.headsUpMoment)
        #expect(firstEffects == [.giveHeadsUps(firstPlan.headsUpsToGiveNow), .armTimer(at: Self.start)])
        #expect(schedulerState.cards.map(\.meetings) == [[designReview]])

        // The next plan, a minute later, finds it announced: the card, but no second line.
        let laterNow = Self.headsUpMoment.addingTimeInterval(60)
        #expect(schedulerState.handle(.calendarChanged) == [.plan])
        let secondPlan = Self.plan([designReview], with: schedulerState, at: laterNow)
        #expect(schedulerState.planFinished(.planned(secondPlan), at: laterNow) == [.armTimer(at: Self.start)])
        #expect(schedulerState.cards.count == 1)

        // At the start the card goes.
        #expect(schedulerState.handle(.deadlineReached) == [.plan])
        let startPlan = Self.plan([designReview], with: schedulerState, at: Self.start)
        _ = schedulerState.planFinished(.planned(startPlan), at: Self.start)
        #expect(schedulerState.cards.isEmpty)
    }

    // Asleep plans nothing (a deadline in a dark wake, a calendar sync); the wake plans,
    // and a heads-up still due comes late then.
    @Test func asleepPlansNothingAndTheWakePlans() {
        var schedulerState = Self.activeState()
        let beforeSleep = Self.headsUpMoment.addingTimeInterval(-Fixtures.minutes(10))
        _ = schedulerState.planFinished(.planned(Self.plan([], with: schedulerState, at: beforeSleep)), at: beforeSleep)
        #expect(schedulerState.handle(.systemWillSleep).isEmpty)
        #expect(schedulerState.handle(.deadlineReached).isEmpty)
        #expect(schedulerState.handle(.calendarChanged).isEmpty)
        #expect(schedulerState.handle(.systemDidWake) == [.plan])

        let wakeNow = Self.start.addingTimeInterval(-Fixtures.minutes(2))
        let wakePlan = Self.plan([Fixtures.meeting()], with: schedulerState, at: wakeNow)
        #expect(schedulerState.planFinished(.planned(wakePlan), at: wakeNow).first == .giveHeadsUps(wakePlan.headsUpsToGiveNow))
        #expect(wakePlan.headsUpsToGiveNow.count == 1)
    }

    // A burst of `.EKEventStoreChanged` while a plan runs becomes one more pass.
    @Test func changesWhileAPlanRunsBecomeOneMorePass() {
        var schedulerState = Self.activeState()
        #expect(schedulerState.handle(.calendarChanged).isEmpty)
        #expect(schedulerState.handle(.calendarChanged).isEmpty)
        #expect(schedulerState.handle(.leadTimeChanged).isEmpty)
        let emptyPlan = Self.plan([], with: schedulerState, at: Self.headsUpMoment)
        #expect(schedulerState.planFinished(.planned(emptyPlan), at: Self.headsUpMoment) == [.armTimer(at: emptyPlan.nextDeadline), .plan])
        #expect(schedulerState.planFinished(.planned(emptyPlan), at: Self.headsUpMoment) == [.armTimer(at: emptyPlan.nextDeadline)])
    }

    // Turning the switch off, a revoke seen in Settings and a fetch finding access gone
    // all clear the cards and disarm; a plan finishing afterwards changes nothing.
    @Test(arguments: [
        MeetingHeadsUpSchedulerState.Event.switchChanged(isOn: false),
        MeetingHeadsUpSchedulerState.Event.accessChanged(isFullAccess: false),
    ])
    func goingInactiveClearsTheCardsAndDisarms(_ inactivatingEvent: MeetingHeadsUpSchedulerState.Event) {
        var schedulerState = Self.activeState()
        let firstPlan = Self.plan([Fixtures.meeting()], with: schedulerState, at: Self.headsUpMoment)
        _ = schedulerState.planFinished(.planned(firstPlan), at: Self.headsUpMoment)
        #expect(schedulerState.cards.count == 1)

        #expect(schedulerState.handle(.calendarChanged) == [.plan])
        #expect(schedulerState.handle(inactivatingEvent) == [.disarmTimer])
        #expect(schedulerState.cards.isEmpty)
        #expect(schedulerState.planFinished(.planned(firstPlan), at: Self.headsUpMoment).isEmpty)
        #expect(schedulerState.cards.isEmpty)
        #expect(schedulerState.handle(.deadlineReached).isEmpty)
    }

    @Test func aFetchFindingAccessGoneClearsTheCards() {
        var schedulerState = Self.activeState()
        _ = schedulerState.planFinished(.planned(Self.plan([Fixtures.meeting()], with: schedulerState, at: Self.headsUpMoment)), at: Self.headsUpMoment)
        #expect(schedulerState.handle(.calendarChanged) == [.plan])
        #expect(schedulerState.planFinished(.accessNotGranted, at: Self.headsUpMoment) == [.disarmTimer])
        #expect(schedulerState.cards.isEmpty)
        // Access read again in Settings plans again.
        #expect(schedulerState.handle(.accessChanged(isFullAccess: true)) == [.plan])
    }

    // Off and on again keeps what was announced: the card comes back, the line doesn't.
    @Test func turningTheSwitchOffAndOnDoesntRepeatAHeadsUp() {
        var schedulerState = Self.activeState()
        let firstPlan = Self.plan([Fixtures.meeting()], with: schedulerState, at: Self.headsUpMoment)
        _ = schedulerState.planFinished(.planned(firstPlan), at: Self.headsUpMoment)
        _ = schedulerState.handle(.switchChanged(isOn: false))
        #expect(schedulerState.handle(.switchChanged(isOn: true)) == [.plan])
        let laterNow = Self.headsUpMoment.addingTimeInterval(60)
        let secondPlan = Self.plan([Fixtures.meeting()], with: schedulerState, at: laterNow)
        #expect(secondPlan.headsUpsToGiveNow.isEmpty)
        _ = schedulerState.planFinished(.planned(secondPlan), at: laterNow)
        #expect(schedulerState.cards.count == 1)
    }

    // Dismiss removes the card for good and says nothing again; a meeting announced later
    // in the same minute brings the card back, since the user never saw it.
    @Test func aDismissedCardStaysGoneUntilItsMinuteGetsANewMeeting() throws {
        var schedulerState = Self.activeState()
        let designReview = Fixtures.meeting()
        let firstPlan = Self.plan([designReview], with: schedulerState, at: Self.headsUpMoment)
        _ = schedulerState.planFinished(.planned(firstPlan), at: Self.headsUpMoment)
        let cardID = try #require(schedulerState.cards.first?.id)
        schedulerState.dismissCard(withID: cardID)
        #expect(schedulerState.cards.isEmpty)

        _ = schedulerState.handle(.calendarChanged)
        let laterNow = Self.headsUpMoment.addingTimeInterval(60)
        let secondPlan = Self.plan([designReview], with: schedulerState, at: laterNow)
        #expect(schedulerState.planFinished(.planned(secondPlan), at: laterNow) == [.armTimer(at: Self.start)])
        #expect(schedulerState.cards.isEmpty)

        _ = schedulerState.handle(.calendarChanged)
        let budgetSync = Fixtures.meeting("Budget sync", identifier: "budget-sync@example.com")
        let thirdPlan = Self.plan([designReview, budgetSync], with: schedulerState, at: laterNow)
        _ = schedulerState.planFinished(.planned(thirdPlan), at: laterNow)
        #expect(schedulerState.cards.map { $0.meetings.map(\.title) } == [["Budget sync", "Design review"]])
    }

    // The announced set forgets occurrences that started over a day ago.
    @Test func announcedOccurrencesAreForgottenADayAfterTheirStart() {
        var schedulerState = Self.activeState()
        let firstPlan = Self.plan([Fixtures.meeting()], with: schedulerState, at: Self.headsUpMoment)
        _ = schedulerState.planFinished(.planned(firstPlan), at: Self.headsUpMoment)
        #expect(schedulerState.occurrencesAlreadyAnnounced.count == 1)

        let justUnderADayLater = Self.start.addingTimeInterval(MeetingHeadsUpSchedulerState.forgetOccurrencesStartedBefore - 1)
        _ = schedulerState.handle(.deadlineReached)
        _ = schedulerState.planFinished(.planned(Self.plan([], with: schedulerState, at: justUnderADayLater)), at: justUnderADayLater)
        #expect(schedulerState.occurrencesAlreadyAnnounced.count == 1)

        let overADayLater = Self.start.addingTimeInterval(MeetingHeadsUpSchedulerState.forgetOccurrencesStartedBefore + 1)
        _ = schedulerState.handle(.deadlineReached)
        _ = schedulerState.planFinished(.planned(Self.plan([], with: schedulerState, at: overADayLater)), at: overADayLater)
        #expect(schedulerState.occurrencesAlreadyAnnounced.isEmpty)
    }
}

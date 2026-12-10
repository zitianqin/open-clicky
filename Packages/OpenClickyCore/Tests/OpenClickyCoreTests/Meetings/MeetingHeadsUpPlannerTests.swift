import Foundation
import Testing
@testable import OpenClickyCore

// What the planner announces, shows, marks and arms, given the candidates, the occurrences
// already announced, now, the lead time and sleep.
struct MeetingHeadsUpPlannerTests {
    private typealias Fixtures = MeetingTestFixtures
    private static let start = Fixtures.designReviewStart

    private static func plan(
        _ candidates: [UpcomingMeetingCandidate],
        announced: Set<UpcomingMeetingOccurrence> = [],
        at now: Date,
        leadTime: MeetingHeadsUpLeadTime = .fiveMinutes,
        isSystemAsleep: Bool = false
    ) -> MeetingHeadsUpPlan {
        MeetingHeadsUpPlanner.plan(
            candidates: candidates,
            occurrencesAlreadyAnnounced: announced,
            now: now,
            leadTime: leadTime,
            isSystemAsleep: isSystemAsleep
        )
    }

    private static func announcedTitles(_ meetingPlan: MeetingHeadsUpPlan) -> [[String?]] {
        meetingPlan.headsUpsToGiveNow.map { $0.meetings.map(\.title) }
    }

    // MARK: - When a heads-up is given

    struct TimingCase: CustomTestStringConvertible, Sendable {
        let name: String
        let minutesBeforeStart: Double
        let leadTime: MeetingHeadsUpLeadTime
        let isGiven: Bool
        var testDescription: String { name }
    }

    // The general late rule: given whenever now is in [start − lead, start). Launch, wake,
    // the switch turned on and a longer lead time all arrive here as a plan at some now.
    static let timingCases: [TimingCase] = [
        TimingCase(name: "a second before the moment", minutesBeforeStart: 5 + 1.0 / 60, leadTime: .fiveMinutes, isGiven: false),
        TimingCase(name: "exactly at start minus lead", minutesBeforeStart: 5, leadTime: .fiveMinutes, isGiven: true),
        TimingCase(name: "late, on launch or wake inside the window", minutesBeforeStart: 2, leadTime: .fiveMinutes, isGiven: true),
        TimingCase(name: "a second before the start", minutesBeforeStart: 1.0 / 60, leadTime: .fiveMinutes, isGiven: true),
        TimingCase(name: "at the start", minutesBeforeStart: 0, leadTime: .fiveMinutes, isGiven: false),
        TimingCase(name: "already started", minutesBeforeStart: -3, leadTime: .fiveMinutes, isGiven: false),
        TimingCase(name: "lead time made longer", minutesBeforeStart: 12, leadTime: .fifteenMinutes, isGiven: true),
        TimingCase(name: "the same moment under a shorter lead", minutesBeforeStart: 12, leadTime: .tenMinutes, isGiven: false),
    ]

    @Test(arguments: timingCases)
    func aHeadsUpComesOnlyInsideTheLeadWindow(_ timingCase: TimingCase) {
        let now = Self.start.addingTimeInterval(-Fixtures.minutes(timingCase.minutesBeforeStart))
        let meetingPlan = Self.plan([Fixtures.meeting()], at: now, leadTime: timingCase.leadTime)
        #expect(meetingPlan.headsUpsToGiveNow.isEmpty == !timingCase.isGiven)
        #expect(meetingPlan.occurrencesToMark == (timingCase.isGiven ? [Fixtures.meeting().occurrence] : []))
        // A meeting that has started gets no card either.
        #expect(meetingPlan.cardsToShow.isEmpty == !timingCase.isGiven)
        #expect(meetingPlan.nextDeadline > now)
    }

    @Test func aHeadsUpIsNeverGivenTwiceButItsCardStaysUntilTheStart() {
        let now = Self.start.addingTimeInterval(-Fixtures.minutes(3))
        let firstPlan = Self.plan([Fixtures.meeting()], at: now)
        #expect(Self.announcedTitles(firstPlan) == [["Design review"]])

        let secondPlan = Self.plan([Fixtures.meeting()], announced: firstPlan.occurrencesToMark, at: now.addingTimeInterval(60))
        #expect(secondPlan.headsUpsToGiveNow.isEmpty)
        #expect(secondPlan.occurrencesToMark.isEmpty)
        #expect(secondPlan.cardsToShow.map { $0.meetings.map(\.title) } == [["Design review"]])
        // The card goes at the start: that is the next deadline.
        #expect(secondPlan.nextDeadline == Self.start)

        let atStartPlan = Self.plan([Fixtures.meeting()], announced: firstPlan.occurrencesToMark, at: Self.start)
        #expect(atStartPlan.cardsToShow.isEmpty)
        #expect(atStartPlan.headsUpsToGiveNow.isEmpty)
    }

    @Test func aMeetingMovedEarlierIntoItsWindowIsAnnouncedLate() {
        let now = Self.start.addingTimeInterval(-Fixtures.minutes(30))
        let originalPlan = Self.plan([Fixtures.meeting()], at: now)
        #expect(originalPlan.headsUpsToGiveNow.isEmpty)
        #expect(originalPlan.nextDeadline == Self.start.addingTimeInterval(-Fixtures.minutes(5)))

        // Moved to start in 3 minutes: a new occurrence, inside its window.
        let movedMeeting = Fixtures.meeting(startingAt: now.addingTimeInterval(Fixtures.minutes(3)))
        let movedPlan = Self.plan([movedMeeting], at: now.addingTimeInterval(1))
        #expect(Self.announcedTitles(movedPlan) == [["Design review"]])
        #expect(movedPlan.occurrencesToMark == [movedMeeting.occurrence])
    }

    @Test func aMeetingCreatedInsideItsWindowIsAnnouncedAloneBesideOnesAlreadyAnnounced() {
        let now = Self.start.addingTimeInterval(-Fixtures.minutes(4))
        let designReview = Fixtures.meeting()
        let firstPlan = Self.plan([designReview], at: now)

        let budget = Fixtures.meeting("Budget", identifier: "budget@example.com")
        let laterPlan = Self.plan([designReview, budget], announced: firstPlan.occurrencesToMark, at: now.addingTimeInterval(30))
        #expect(Self.announcedTitles(laterPlan) == [["Budget"]])
        #expect(laterPlan.cardsToShow.map { $0.meetings.map(\.title) } == [["Budget", "Design review"]])
    }

    @Test func anAnnouncedMeetingThatStopsQualifyingLosesItsCard() {
        let now = Self.start.addingTimeInterval(-Fixtures.minutes(4))
        let firstPlan = Self.plan([Fixtures.meeting()], at: now)
        let declinedPlan = Self.plan([Fixtures.meeting(isDeclinedByUser: true)], announced: firstPlan.occurrencesToMark, at: now.addingTimeInterval(10))
        #expect(declinedPlan.cardsToShow.isEmpty)
        #expect(declinedPlan.headsUpsToGiveNow.isEmpty)
    }

    @Test func asleepNothingIsGivenAndTheWakeGivesItLate() {
        let now = Self.start.addingTimeInterval(-Fixtures.minutes(2))
        let asleepPlan = Self.plan([Fixtures.meeting()], at: now, isSystemAsleep: true)
        #expect(asleepPlan.headsUpsToGiveNow.isEmpty)
        #expect(asleepPlan.occurrencesToMark.isEmpty)
        #expect(asleepPlan.cardsToShow.isEmpty)
        #expect(asleepPlan.nextDeadline > now)

        let wakePlan = Self.plan([Fixtures.meeting()], at: now.addingTimeInterval(30))
        #expect(Self.announcedTitles(wakePlan) == [["Design review"]])
    }

    @Test func ineligibleMeetingsAreNeitherAnnouncedNorArmed() {
        let now = Self.start.addingTimeInterval(-Fixtures.minutes(30))
        let meetingPlan = Self.plan([Fixtures.meeting(isFree: true), Fixtures.meeting(isAllDay: true)], at: now)
        #expect(meetingPlan.nextDeadline == now.addingTimeInterval(MeetingHeadsUpPlanner.fetchLookahead - Fixtures.minutes(5)))
    }

    // MARK: - Deadlines

    struct DeadlineCase: CustomTestStringConvertible, Sendable {
        let name: String
        let minutesBeforeStart: Double
        let isAnnounced: Bool
        let expectedDeadlineMinutesBeforeStart: Double?
        var testDescription: String { name }
    }

    // nil expected deadline: the fetch horizon.
    static let deadlineCases: [DeadlineCase] = [
        DeadlineCase(name: "before the moment: the moment", minutesBeforeStart: 60, isAnnounced: false, expectedDeadlineMinutesBeforeStart: 5),
        DeadlineCase(name: "announced: the card's start", minutesBeforeStart: 3, isAnnounced: true, expectedDeadlineMinutesBeforeStart: 0),
        DeadlineCase(name: "announced now: the card's start", minutesBeforeStart: 3, isAnnounced: false, expectedDeadlineMinutesBeforeStart: 0),
        DeadlineCase(name: "started: the horizon", minutesBeforeStart: -1, isAnnounced: true, expectedDeadlineMinutesBeforeStart: nil),
        DeadlineCase(name: "beyond the horizon: the horizon", minutesBeforeStart: 25 * 60, isAnnounced: false, expectedDeadlineMinutesBeforeStart: nil),
    ]

    @Test(arguments: deadlineCases)
    func theNextDeadlineIsTheEarliestMomentAndAlwaysAfterNow(_ deadlineCase: DeadlineCase) {
        let now = Self.start.addingTimeInterval(-Fixtures.minutes(deadlineCase.minutesBeforeStart))
        let meeting = Fixtures.meeting()
        let meetingPlan = Self.plan([meeting], announced: deadlineCase.isAnnounced ? [meeting.occurrence] : [], at: now)
        let expectedDeadline = deadlineCase.expectedDeadlineMinutesBeforeStart.map { Self.start.addingTimeInterval(-Fixtures.minutes($0)) }
            ?? now.addingTimeInterval(MeetingHeadsUpPlanner.fetchLookahead - Fixtures.minutes(5))
        #expect(meetingPlan.nextDeadline == expectedDeadline)
        #expect(meetingPlan.nextDeadline > now)
    }

    // Sweeps now across a busy hour, minute by minute and with every lead time, feeding each
    // plan's marks into the next: every deadline is after now, and every meeting is
    // announced exactly once.
    @Test func sweepingNowEveryDeadlineIsAfterNowAndEachMeetingIsAnnouncedOnce() {
        let meetings = [
            Fixtures.meeting("Design review", identifier: "a"),
            Fixtures.meeting("Budget", identifier: "b"),
            Fixtures.meeting("Standup", identifier: "c", startingAt: Self.start.addingTimeInterval(Fixtures.minutes(7))),
            Fixtures.meeting("Retro", identifier: "d", startingAt: Self.start.addingTimeInterval(Fixtures.minutes(16))),
        ]
        for leadTime in MeetingHeadsUpLeadTime.allCases {
            var announced: Set<UpcomingMeetingOccurrence> = []
            var announcementCountByIdentifier: [String: Int] = [:]
            for minuteOffset in stride(from: -30.0, through: 30, by: 0.5) {
                let now = Self.start.addingTimeInterval(Fixtures.minutes(minuteOffset))
                let meetingPlan = Self.plan(meetings, announced: announced, at: now, leadTime: leadTime)
                #expect(meetingPlan.nextDeadline > now)
                for group in meetingPlan.headsUpsToGiveNow {
                    for meeting in group.meetings {
                        announcementCountByIdentifier[meeting.occurrence.eventIdentifier, default: 0] += 1
                    }
                }
                announced.formUnion(meetingPlan.occurrencesToMark)
            }
            #expect(announcementCountByIdentifier == ["a": 1, "b": 1, "c": 1, "d": 1], "lead time \(leadTime.rawValue)")
        }
    }

    @Test func theFetchWindowIsADayFromNow() {
        let window = MeetingHeadsUpPlanner.fetchWindow(at: Self.start)
        #expect(window.start == Self.start)
        #expect(window.duration == MeetingHeadsUpPlanner.fetchLookahead)
    }
}

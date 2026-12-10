import Foundation
import Testing
@testable import OpenClickyCore

// Which events get a heads-up, and how meetings starting together are grouped.
struct MeetingEligibilityTests {
    private typealias Fixtures = MeetingTestFixtures

    struct EligibilityCase: CustomTestStringConvertible, Sendable {
        let name: String
        let meeting: UpcomingMeetingCandidate
        let qualifies: Bool
        var testDescription: String { name }
    }

    static let eligibilityCases: [EligibilityCase] = [
        EligibilityCase(name: "a timed meeting with others", meeting: Fixtures.meeting(), qualifies: true),
        EligibilityCase(name: "all-day", meeting: Fixtures.meeting(isAllDay: true), qualifies: false),
        EligibilityCase(name: "cancelled", meeting: Fixtures.meeting(isCancelled: true), qualifies: false),
        EligibilityCase(name: "declined by the user", meeting: Fixtures.meeting(isDeclinedByUser: true), qualifies: false),
        EligibilityCase(name: "marked free", meeting: Fixtures.meeting(isFree: true), qualifies: false),
        EligibilityCase(name: "no other attendee", meeting: Fixtures.meeting("Gym", hasOtherAttendees: false), qualifies: false),
        EligibilityCase(name: "a colleague's meeting on a shared calendar", meeting: Fixtures.meeting(isUserTakingPart: false), qualifies: false),
        EligibilityCase(name: "no title", meeting: Fixtures.meeting(nil), qualifies: true),
    ]

    @Test(arguments: eligibilityCases)
    func eachRuleDecides(_ eligibilityCase: EligibilityCase) {
        #expect(MeetingHeadsUpEligibility.qualifies(eligibilityCase.meeting) == eligibilityCase.qualifies)
    }

    @Test func meetingsInTheSameMinuteFormOneGroupInAStableOrder() {
        let start = Fixtures.designReviewStart
        let groups = MeetingHeadsUpGroup.groups(of: [
            Fixtures.meeting("Later", identifier: "later", startingAt: start.addingTimeInterval(Fixtures.minutes(30))),
            Fixtures.meeting("Standup", identifier: "standup", startingAt: start.addingTimeInterval(20)),
            Fixtures.meeting("Design review", identifier: "design", startingAt: start),
            Fixtures.meeting("Budget", identifier: "budget", startingAt: start),
            // The same invitation seen through a second account.
            Fixtures.meeting("Budget", identifier: "budget", startingAt: start),
        ])
        #expect(groups.map { $0.meetings.map(\.occurrence.eventIdentifier) } == [
            ["budget", "design", "standup"],
            ["later"],
        ])
        #expect(groups[0].startDate == start)
    }

    @Test func aMinuteBoundarySplitsGroups() {
        let start = Fixtures.designReviewStart
        let groups = MeetingHeadsUpGroup.groups(of: [
            Fixtures.meeting(identifier: "on-the-minute", startingAt: start),
            Fixtures.meeting(identifier: "a-second-before", startingAt: start.addingTimeInterval(-1)),
        ])
        #expect(groups.count == 2)
    }

    @Test func anUnknownSavedLeadTimeReadsAsTheDefault() {
        #expect(MeetingHeadsUpLeadTime(savedMinutes: nil) == .fiveMinutes)
        #expect(MeetingHeadsUpLeadTime(savedMinutes: 0) == .fiveMinutes)
        #expect(MeetingHeadsUpLeadTime(savedMinutes: 600) == .fiveMinutes)
        #expect(MeetingHeadsUpLeadTime(savedMinutes: 10) == .tenMinutes)
        #expect(MeetingHeadsUpLeadTime.allCases.map(\.rawValue) == [1, 2, 5, 10, 15])
    }
}

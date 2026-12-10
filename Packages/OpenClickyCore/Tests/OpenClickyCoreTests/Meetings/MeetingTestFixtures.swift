import Foundation
@testable import OpenClickyCore

// Synthetic meetings for the Meetings tests: a qualifying meeting by default, each field
// overridable, all at fixed absolute dates.
enum MeetingTestFixtures {
    // 2027-01-12 10:30:00 UTC, a Tuesday.
    static let designReviewStart = Date(timeIntervalSince1970: 1_799_749_800)

    static func meeting(
        _ title: String? = "Design review",
        identifier: String = "design-review@example.com",
        startingAt startDate: Date = designReviewStart,
        lastingMinutes durationInMinutes: Double = 30,
        isAllDay: Bool = false,
        location: String? = "Room 4, example.com HQ",
        hasOtherAttendees: Bool = true,
        isUserTakingPart: Bool = true,
        isFree: Bool = false,
        isCancelled: Bool = false,
        isDeclinedByUser: Bool = false
    ) -> UpcomingMeetingCandidate {
        UpcomingMeetingCandidate(
            eventIdentifier: identifier,
            title: title,
            startDate: startDate,
            endDate: startDate.addingTimeInterval(durationInMinutes * 60),
            isAllDay: isAllDay,
            location: location,
            hasOtherAttendees: hasOtherAttendees,
            isUserTakingPart: isUserTakingPart,
            isFree: isFree,
            isCancelled: isCancelled,
            isDeclinedByUser: isDeclinedByUser
        )
    }

    static func minutes(_ minuteCount: Double) -> TimeInterval { minuteCount * 60 }
}

import Foundation

// One occurrence of a calendar event: the event's identity plus the start of this
// occurrence. A repeating event's occurrences differ by start; the same invitation in two
// accounts shares an external identifier, so it is one occurrence; a meeting moved to
// another time is a new occurrence, which gets its own heads-up. The source (S2) picks the
// identifier: `calendarItemExternalIdentifier`, else `calendarItemIdentifier`. Kept only
// in memory (the set of heads-ups given), never written to disk.
public struct UpcomingMeetingOccurrence: Hashable, Sendable {
    public let eventIdentifier: String
    public let startDate: Date

    init(eventIdentifier: String, startDate: Date) {
        self.eventIdentifier = eventIdentifier
        self.startDate = startDate
    }
}

// One calendar event occurrence as the upcoming-meeting source gives it: the fields the
// eligibility rules and the heads-up text need, and nothing else (no notes, no URL, no
// attendee names). Title and location are third-party text (anyone who can send the user
// an invitation writes them) and are only ever shown through `MeetingHeadsUpText`.
public struct UpcomingMeetingCandidate: Hashable, Sendable {
    public let occurrence: UpcomingMeetingOccurrence
    public let title: String?
    public let endDate: Date
    public let isAllDay: Bool
    public let location: String?
    // At least one attendee who isn't the user: a solo block ("Gym") isn't a meeting.
    public let hasOtherAttendees: Bool
    // The user is an attendee or the organiser: a colleague's meeting seen on a shared or
    // delegated calendar has other attendees too, but isn't the user's to go to.
    public let isUserTakingPart: Bool
    // The event's availability is "free": holds and FYIs, not something to be at.
    public let isFree: Bool
    // The same two flags `CalendarEvent` carries: not happening for the user.
    public let isCancelled: Bool
    public let isDeclinedByUser: Bool

    public var startDate: Date { occurrence.startDate }

    public init(
        eventIdentifier: String,
        title: String?,
        startDate: Date,
        endDate: Date,
        isAllDay: Bool,
        location: String?,
        hasOtherAttendees: Bool,
        isUserTakingPart: Bool,
        isFree: Bool,
        isCancelled: Bool,
        isDeclinedByUser: Bool
    ) {
        self.occurrence = UpcomingMeetingOccurrence(eventIdentifier: eventIdentifier, startDate: startDate)
        self.title = title
        self.endDate = endDate
        self.isAllDay = isAllDay
        self.location = location
        self.hasOtherAttendees = hasOtherAttendees
        self.isUserTakingPart = isUserTakingPart
        self.isFree = isFree
        self.isCancelled = isCancelled
        self.isDeclinedByUser = isDeclinedByUser
    }
}

// Which events get a heads-up (plan D3, without the join-link clause: Join is cut). Every
// rule must hold, so a field the source can't read and reports as the safe value (no other
// attendees, the user not taking part, free) means no heads-up rather than a wrong one.
// Tentative and unanswered
// invitations still qualify: the user may well go.
enum MeetingHeadsUpEligibility {
    static func qualifies(_ candidate: UpcomingMeetingCandidate) -> Bool {
        !candidate.isAllDay
            && !candidate.isCancelled
            && !candidate.isDeclinedByUser
            && !candidate.isFree
            && candidate.hasOtherAttendees
            && candidate.isUserTakingPart
    }
}

// The qualifying meetings that start in the same minute: one heads-up and one card, since
// two cards and two lines for 10:30 would say the same thing twice. Members are ordered by
// start, then title, then identifier, so the same meetings always give the same text.
public struct MeetingHeadsUpGroup: Hashable, Sendable, Identifiable {
    // Never empty.
    public let meetings: [UpcomingMeetingCandidate]

    // The earliest member's start: when the card goes and what the line says.
    public var startDate: Date { meetings[0].startDate }

    // The start minute the group is made of: the same for every plan's copy of the group,
    // even when a meeting starting earlier in that minute joins it, so the shelf tells a
    // new group from one it already shows, and Dismiss names the card it was clicked on.
    public var id: Date { Self.startMinute(of: startDate) }

    fileprivate init(sortedMeetings: [UpcomingMeetingCandidate]) {
        meetings = sortedMeetings
    }

    // Minutes are counted from 1970 in whole minutes: every time zone in use today is a
    // whole number of minutes from UTC, so this is the same minute the user's clock shows.
    private static let secondsInMinute: TimeInterval = 60

    // `meetings` grouped by start minute, soonest group first. An occurrence listed twice
    // (one invitation seen through two accounts) is kept once.
    static func groups(of meetings: [UpcomingMeetingCandidate]) -> [MeetingHeadsUpGroup] {
        var seenOccurrences: Set<UpcomingMeetingOccurrence> = []
        let uniqueSortedMeetings = meetings
            .sorted(by: isOrderedBefore)
            .filter { seenOccurrences.insert($0.occurrence).inserted }
        let meetingsByStartMinute = Dictionary(grouping: uniqueSortedMeetings) { meeting in
            startMinute(of: meeting.startDate)
        }
        return meetingsByStartMinute.keys.sorted().compactMap { startMinute in
            meetingsByStartMinute[startMinute].map { MeetingHeadsUpGroup(sortedMeetings: $0.sorted(by: isOrderedBefore)) }
        }
    }

    private static func startMinute(of date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / secondsInMinute).rounded(.down) * secondsInMinute)
    }

    // The same group with only some of its members (those not yet announced), or nil when
    // none of them is left.
    func keepingOnly(_ isKept: (UpcomingMeetingCandidate) -> Bool) -> MeetingHeadsUpGroup? {
        let keptMeetings = meetings.filter(isKept)
        return keptMeetings.isEmpty ? nil : MeetingHeadsUpGroup(sortedMeetings: keptMeetings)
    }

    private static func isOrderedBefore(_ firstMeeting: UpcomingMeetingCandidate, _ secondMeeting: UpcomingMeetingCandidate) -> Bool {
        if firstMeeting.startDate != secondMeeting.startDate { return firstMeeting.startDate < secondMeeting.startDate }
        let firstTitle = firstMeeting.title ?? ""
        let secondTitle = secondMeeting.title ?? ""
        if firstTitle != secondTitle { return firstTitle < secondTitle }
        return firstMeeting.occurrence.eventIdentifier < secondMeeting.occurrence.eventIdentifier
    }
}

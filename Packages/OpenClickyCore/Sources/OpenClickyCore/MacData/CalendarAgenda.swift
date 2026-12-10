import Foundation

// One calendar event as EventKit (or a test's fake) gives it: the fields the chat's agenda
// shows (D10) and nothing else, so no notes, attendees or URLs are ever read into memory
// for a turn. Every text field is third-party text (an invitation's title can be written
// by anyone who can send the user one) and is only ever shown through
// `CalendarAgendaQuoting`.
public struct CalendarEvent: Hashable, Sendable {
    public let title: String?
    public let startDate: Date
    public let endDate: Date
    public let isAllDay: Bool
    public let location: String?
    // The organiser cancelled it, or the user declined it: either way it isn't happening
    // for them, so `CalendarAgenda` leaves it out.
    public let isCancelled: Bool
    public let isDeclinedByUser: Bool

    public init(title: String?, startDate: Date, endDate: Date, isAllDay: Bool, location: String?, isCancelled: Bool = false, isDeclinedByUser: Bool = false) {
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.isAllDay = isAllDay
        self.location = location
        self.isCancelled = isCancelled
        self.isDeclinedByUser = isDeclinedByUser
    }
}

// Whether OpenClicky may read the user's calendars, as EventKit reports it (macOS 14's
// full-access model). Only `fullAccess` lets anything be read.
public enum CalendarAccessStatus: Hashable, Sendable {
    case notDetermined
    case restricted
    case denied
    // Can add events but not read them, so for reading it is the same as denied.
    case writeOnly
    case fullAccess
}

// The next events in a window, sorted and capped: what a chat turn (and later the Mac
// apps helper) is given. `leftOutEventCount` says how many more the window
// held, so the chat can say there are more rather than imply the list is complete.
public struct CalendarAgenda: Hashable, Sendable {
    // The moment the agenda was read for ("now"); events still going on at it are included.
    public let windowStart: Date
    public let windowEnd: Date
    // The time zone the times are written in: the user's, when it was read.
    public let timeZone: TimeZone
    public let events: [CalendarEvent]
    public let leftOutEventCount: Int

    // The events overlapping [windowStart, windowEnd) that are still happening for the
    // user (not cancelled, not declined), earliest start first (then earliest
    // end, then title, so the same events always give the same list), at most
    // `maximumEventCount` of them. EventKit's predicate already returns overlapping
    // events, but the window is applied again here so a fake or a changed framework can't
    // widen it. Cancelled and declined events are dropped before the cap, so a flood of
    // declined invitations can't push real meetings out of the list.
    public init(events unsortedEvents: [CalendarEvent], windowStart: Date, windowEnd: Date, timeZone: TimeZone, maximumEventCount: Int) {
        let eventsInWindow = unsortedEvents
            .filter { $0.endDate > windowStart && $0.startDate < windowEnd && !$0.isCancelled && !$0.isDeclinedByUser }
            .sorted { firstEvent, secondEvent in
                if firstEvent.startDate != secondEvent.startDate { return firstEvent.startDate < secondEvent.startDate }
                if firstEvent.endDate != secondEvent.endDate { return firstEvent.endDate < secondEvent.endDate }
                return (firstEvent.title ?? "") < (secondEvent.title ?? "")
            }
        let keptEventCount = max(0, maximumEventCount)
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.timeZone = timeZone
        self.events = Array(eventsInWindow.prefix(keptEventCount))
        self.leftOutEventCount = max(0, eventsInWindow.count - keptEventCount)
    }
}

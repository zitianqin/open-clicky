import EventKit
import Foundation

// `calendar_create_event` through EventKit, for the Mac apps helper. Like the reminders
// access, it reads the authorization status on every call and works only with full access
// (write-only access can't look a calendar up by name, and the switch in Settings asks for
// full access); it never calls `requestFullAccessToEvents`, so a job's tool call can't
// show a prompt (plan D5). The helper uses OpenClicky's grant (spike R1).
//
// EventKit blocks, so the save runs on `eventKitQueue` within
// `MacToolBlockingCall.maximumFrameworkCallWait`. A save that outlasts the wait can't be
// stopped and may still land, so the timeout says the event may still be created
// (`MacDataAccessError.didNotAnswerInTime(.calendar, isChange: true)`): a job retrying
// blindly would add it twice.
public final class EventKitCalendarEventWriter: CalendarEventWriting, @unchecked Sendable {
    private let eventKitQueue = DispatchQueue(label: "OpenClicky Mac apps calendar writes")
    // Only read or written on `eventKitQueue`. Made on the first call with full access and
    // dropped when access goes, as `EventKitCalendarEventSource` does: a store made before
    // access was granted can keep seeing no calendars.
    private var eventStore: EKEventStore?
    private let timeZone: TimeZone

    public init(timeZone: TimeZone) {
        self.timeZone = timeZone
    }

    public func createEvent(_ creationRequest: CalendarEventCreationRequest) async throws(MacDataAccessError) -> CalendarEvent {
        let timeZone = timeZone
        let callResult = await MacToolBlockingCall.value(on: eventKitQueue, waitingAtMost: MacToolBlockingCall.maximumFrameworkCallWait) { () -> Result<CalendarEvent, MacDataAccessError> in
            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                self.eventStore = nil
                return .failure(.accessNotGranted(.calendar))
            }
            let eventStore = self.eventStore ?? EKEventStore()
            self.eventStore = eventStore
            return Result { () throws(MacDataAccessError) in try Self.saveEvent(creationRequest, in: eventStore, timeZone: timeZone) }
        }
        guard let callResult else { throw .didNotAnswerInTime(.calendar, isChange: true) }
        return try callResult.get()
    }

    private static func saveEvent(_ creationRequest: CalendarEventCreationRequest, in eventStore: EKEventStore, timeZone: TimeZone) throws(MacDataAccessError) -> CalendarEvent {
        let event = EKEvent(eventStore: eventStore)
        event.title = creationRequest.title
        event.location = creationRequest.location
        event.notes = creationRequest.notes
        event.calendar = try calendar(named: creationRequest.calendarName, in: eventStore)
        switch creationRequest.timing {
        case .timed(let startDate, let endDate):
            event.startDate = startDate
            event.endDate = endDate
            event.timeZone = timeZone
        case .allDay(let firstDay, let lastDay):
            // EventKit keeps an all-day event's days as they fall in the user's calendar:
            // start at the first day's start, end on the last day (it moves the end to
            // that day's end itself).
            let gregorianCalendar = MacToolInput.gregorianCalendar(in: timeZone)
            guard let firstDayStart = gregorianCalendar.date(from: firstDay.dateComponents),
                  let lastDayStart = gregorianCalendar.date(from: lastDay.dateComponents) else {
                throw .failed(detail: "the days couldn't be placed in the calendar")
            }
            event.isAllDay = true
            event.startDate = firstDayStart
            event.endDate = lastDayStart
        }
        do {
            try eventStore.save(event, span: .thisEvent, commit: true)
        } catch {
            throw .failed(detail: error.localizedDescription)
        }
        return CalendarEvent(
            title: event.title,
            startDate: event.startDate,
            endDate: event.endDate,
            isAllDay: event.isAllDay,
            location: event.location)
    }

    // The calendar with that title (ignoring case) that can take new events, or the user's
    // default calendar for new events when no name is given.
    private static func calendar(named calendarName: String?, in eventStore: EKEventStore) throws(MacDataAccessError) -> EKCalendar {
        let writableCalendars = eventStore.calendars(for: .event).filter(\.allowsContentModifications)
        guard let calendarName else {
            guard let defaultCalendar = eventStore.defaultCalendarForNewEvents else {
                throw .failed(detail: "the user has no default calendar for new events; name a calendar")
            }
            return defaultCalendar
        }
        guard let namedCalendar = writableCalendars.first(where: { $0.title.compare(calendarName, options: [.caseInsensitive]) == .orderedSame }) else {
            throw .calendarNotFound(name: calendarName, availableNames: writableCalendars.map(\.title).sorted())
        }
        return namedCalendar
    }
}

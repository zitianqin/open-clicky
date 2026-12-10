import Foundation

// A `CalendarAgenda` as JSON lines for the screen context block: one line saying which
// window was read and how many events it held, then one line per event. Titles and
// locations come from whoever sent the invitation, so each goes through
// `UntrustedTextQuoting` (tags removed, invisible characters shown, capped, "<" escaped)
// like any other third-party text in a chat that can start jobs.
enum CalendarAgendaQuoting {
    // A meeting title is a line; past this it is someone writing a message into it.
    static let maximumEventTitleUnicodeScalarCount = 200
    // The location's first line only (D10): a room, an address or a meeting link. A link
    // with its query string fits; a pasted dial-in block doesn't need to.
    static let maximumEventLocationUnicodeScalarCount = 200

    struct QuotedAgendaWindow: Codable, Equatable {
        // Both in the user's time zone with its offset, so "now" and the times below
        // read the same way.
        let calendarEventsFrom: String
        let calendarEventsUntil: String
        let eventCount: Int
        var moreEventsLeftOut: Int? = nil
    }

    struct QuotedEvent: Codable, Equatable {
        // Nil when the event has no title, or when its title was left out for hiding tags.
        var calendarEvent: String?
        // ISO 8601 with the offset for a timed event; the day only for an all-day event,
        // whose `end` is its last day.
        let start: String
        let end: String
        var allDay: Bool? = nil
        var location: String? = nil
        var truncated: Bool? = nil
        var leftOut: String? = nil
    }

    // Throws only if a line can't be encoded as JSON.
    static func quotedLines(of calendarAgenda: CalendarAgenda) throws -> [String] {
        let timedFormat = Date.ISO8601FormatStyle(timeSeparator: .colon, timeZoneSeparator: .colon, timeZone: calendarAgenda.timeZone)
        var windowLine = QuotedAgendaWindow(
            calendarEventsFrom: calendarAgenda.windowStart.formatted(timedFormat),
            calendarEventsUntil: calendarAgenda.windowEnd.formatted(timedFormat),
            eventCount: calendarAgenda.events.count
        )
        if calendarAgenda.leftOutEventCount > 0 {
            windowLine.moreEventsLeftOut = calendarAgenda.leftOutEventCount
        }
        var quotedLines = [try UntrustedTextQuoting.quotedLine(windowLine)]
        for calendarEvent in calendarAgenda.events {
            quotedLines.append(try UntrustedTextQuoting.quotedLine(quotedEvent(of: calendarEvent, timeZone: calendarAgenda.timeZone)))
        }
        return quotedLines
    }

    static func quotedEvent(of calendarEvent: CalendarEvent, timeZone: TimeZone) -> QuotedEvent {
        let start: String
        let end: String
        if calendarEvent.isAllDay {
            let dayFormat = Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()
            start = calendarEvent.startDate.formatted(dayFormat)
            // EventKit ends an all-day event either at the last second of its last day or
            // at the next midnight; a second earlier is its last day in both cases.
            end = max(calendarEvent.startDate, calendarEvent.endDate.addingTimeInterval(-1)).formatted(dayFormat)
        } else {
            let timedFormat = Date.ISO8601FormatStyle(timeSeparator: .colon, timeZoneSeparator: .colon, timeZone: timeZone)
            start = calendarEvent.startDate.formatted(timedFormat)
            end = calendarEvent.endDate.formatted(timedFormat)
        }

        var quotedEvent = QuotedEvent(start: start, end: end, allDay: calendarEvent.isAllDay ? true : nil)
        var isTruncated = false
        if let title = calendarEvent.title {
            let quotedTitle = UntrustedTextQuoting.quotedPart(title, maximumUnicodeScalarCount: maximumEventTitleUnicodeScalarCount)
            if quotedTitle.isLeftOut {
                quotedEvent.leftOut = UntrustedTextQuoting.leftOutForNestedTagsReason
            } else if !quotedTitle.text.isEmpty {
                quotedEvent.calendarEvent = quotedTitle.text
                isTruncated = isTruncated || quotedTitle.isTruncated
            }
        }
        if let location = calendarEvent.location, let locationFirstLine = firstLine(of: location) {
            let quotedLocation = UntrustedTextQuoting.quotedPart(locationFirstLine, maximumUnicodeScalarCount: maximumEventLocationUnicodeScalarCount)
            // A location hiding tags is simply left out: the title line already says
            // when something was, and a location adds little.
            if !quotedLocation.isLeftOut && !quotedLocation.text.isEmpty {
                quotedEvent.location = quotedLocation.text
                isTruncated = isTruncated || quotedLocation.isTruncated
            }
        }
        quotedEvent.truncated = isTruncated ? true : nil
        return quotedEvent
    }

    // The text before the first line break of any kind (including U+2028, U+2029 and NEL),
    // trimmed; nil when that is empty.
    static func firstLine(of text: String) -> String? {
        let firstLine = text.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmedFirstLine = firstLine.trimmingCharacters(in: .whitespaces)
        return trimmedFirstLine.isEmpty ? nil : trimmedFirstLine
    }
}

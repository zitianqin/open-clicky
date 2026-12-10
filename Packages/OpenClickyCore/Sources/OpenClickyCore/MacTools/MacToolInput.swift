import Foundation

// Why a tool call's arguments were refused, before any framework was called. The text is
// the tool's error result, written for the model so it can correct the call.
public struct MacToolInputError: Error, Hashable, Sendable, CustomStringConvertible {
    public let description: String

    init(_ description: String) {
        self.description = description
    }
}

// One tool call's arguments, checked and turned into the request its framework gets.
public enum MacToolRequest: Hashable, Sendable {
    case calendarListEvents(CalendarEventListRequest)
    case calendarCreateEvent(CalendarEventCreationRequest)
    case remindersList(RemindersListRequest)
    case remindersCreate(ReminderCreationRequest)
    case remindersComplete(identifier: String)
    case contactsSearch(name: String)
    case spotlightSearch(SpotlightQuery)
    case copyFileIntoJob(path: String)
}

// Checks each tool's arguments (plan D11): only the names the tool's schema lists, each of
// the right JSON type; strings trimmed, non-empty and capped; dates in one of two ISO 8601
// forms and existing in the calendar; ranges the right way round and bounded. Anything
// else is refused with a reason, never coerced or guessed.
public struct MacToolInput: Sendable {
    // Result counts: enough to answer a question about a day, week or list, small enough
    // to keep the reply far below the model's context.
    public static let maximumCalendarEventCount = 100
    public static let maximumReminderCount = 100
    public static let maximumContactCount = 25

    // A year, both for a listed range and an event's length: any reasonable "what's on
    // in …" question, while a typo'd year (2062) or an event that long is a mistaken date.
    public static let maximumDaySpan = 366

    // String caps: titles and names as long as any the apps show in full, notes long
    // enough for an agenda, all short enough to read on the approval card.
    public static let maximumTitleCharacterCount = 255
    public static let maximumNameCharacterCount = 255
    public static let maximumLocationCharacterCount = 500
    public static let maximumNotesCharacterCount = 4000
    public static let maximumSearchTextCharacterCount = 200
    // EventKit identifiers are UUID-like strings, well under this.
    public static let maximumReminderIdentifierCharacterCount = 256
    // macOS's `PATH_MAX`, the longest path `open` accepts.
    public static let maximumPathUTF8ByteCount = Int(PATH_MAX)

    // Wider than any real calendar question; keeps date arithmetic far from overflow.
    static let allowedYears = 1900...2200

    // The user's time zone, for date-times written without an offset and for days.
    let timeZone: TimeZone

    public init(timeZone: TimeZone) {
        self.timeZone = timeZone
    }

    public func request(for toolName: MacToolName, arguments: [String: JobJSONValue]) throws(MacToolInputError) -> MacToolRequest {
        let reader = ArgumentReader(arguments: arguments)
        let request: MacToolRequest
        switch toolName {
        case .calendarListEvents:
            let startDate = try startOfRange(try reader.requiredString("from"), field: "from")
            let endDate = try startOfRange(try reader.requiredString("to"), field: "to")
            guard endDate > startDate else { throw MacToolInputError("to must be after from") }
            guard endDate.timeIntervalSince(startDate) <= Double(Self.maximumDaySpan) * Self.secondsPerDay else {
                throw MacToolInputError("from and to can be at most \(Self.maximumDaySpan) days apart")
            }
            let matchingText = try reader.optionalText("query", maximumCharacterCount: Self.maximumSearchTextCharacterCount)
            request = .calendarListEvents(CalendarEventListRequest(startDate: startDate, endDate: endDate, matchingText: matchingText, maximumEventCount: Self.maximumCalendarEventCount))
        case .calendarCreateEvent:
            let title = try reader.requiredText("title", maximumCharacterCount: Self.maximumTitleCharacterCount)
            let timing = try eventTiming(start: try date(try reader.requiredString("start"), field: "start"), end: try date(try reader.requiredString("end"), field: "end"))
            request = .calendarCreateEvent(CalendarEventCreationRequest(
                title: title,
                timing: timing,
                calendarName: try reader.optionalText("calendar", maximumCharacterCount: Self.maximumNameCharacterCount),
                location: try reader.optionalText("location", maximumCharacterCount: Self.maximumLocationCharacterCount),
                notes: try reader.optionalText("notes", maximumCharacterCount: Self.maximumNotesCharacterCount)))
        case .remindersList:
            let dueBefore = try reader.optionalString("dueBefore").map { dueBeforeText throws(MacToolInputError) in
                try startOfRange(dueBeforeText, field: "dueBefore")
            }
            request = .remindersList(RemindersListRequest(
                listName: try reader.optionalText("list", maximumCharacterCount: Self.maximumNameCharacterCount),
                includesCompleted: try reader.optionalBool("includeCompleted") ?? false,
                dueBefore: dueBefore,
                maximumReminderCount: Self.maximumReminderCount))
        case .remindersCreate:
            let title = try reader.requiredText("title", maximumCharacterCount: Self.maximumTitleCharacterCount)
            let due = try reader.optionalString("due").map { dueText throws(MacToolInputError) in
                try date(dueText, field: "due")
            }
            request = .remindersCreate(ReminderCreationRequest(
                title: title,
                due: due,
                listName: try reader.optionalText("list", maximumCharacterCount: Self.maximumNameCharacterCount),
                notes: try reader.optionalText("notes", maximumCharacterCount: Self.maximumNotesCharacterCount)))
        case .remindersComplete:
            request = .remindersComplete(identifier: try reader.requiredText("id", maximumCharacterCount: Self.maximumReminderIdentifierCharacterCount))
        case .contactsSearch:
            let name = try reader.requiredText("name", maximumCharacterCount: Self.maximumSearchTextCharacterCount)
            guard SpotlightQueryText.containsLetterOrDigit(name) else {
                throw MacToolInputError("name needs at least one letter or digit")
            }
            request = .contactsSearch(name: name)
        case .spotlightSearch:
            let words = try reader.requiredString("query")
            let kind = try reader.optionalString("kind").map { kindText throws(MacToolInputError) in
                guard let kind = SpotlightFileKind(rawValue: kindText) else {
                    throw MacToolInputError("kind must be one of \(SpotlightFileKind.allCases.map(\.rawValue).joined(separator: ", "))")
                }
                return kind
            }
            do {
                request = .spotlightSearch(try SpotlightQueryText.query(words: words, kind: kind))
            } catch {
                throw MacToolInputError(error.description)
            }
        case .copyFileIntoJob:
            // Not trimmed: a path is matched exactly against the ones Spotlight returned.
            let path = try reader.requiredString("path")
            guard !path.isEmpty, path.utf8.count <= Self.maximumPathUTF8ByteCount else {
                throw MacToolInputError("path must be a file path of at most \(Self.maximumPathUTF8ByteCount) bytes")
            }
            request = .copyFileIntoJob(path: path)
        }
        try reader.refuseUnreadArguments()
        return request
    }

    private static let secondsPerDay: Double = 24 * 60 * 60

    // MARK: Dates

    // `YYYY-MM-DD`, or `YYYY-MM-DDTHH:MM[:SS[.fraction]]` with an optional `Z` or `±HH:MM`
    // (the user's time zone without one). Each part must exist: no 30 February, no 24:00.
    func date(_ text: String, field: String) throws(MacToolInputError) -> MacToolDate {
        let invalid = MacToolInputError("\(field) must be a date (YYYY-MM-DD) or a date-time (YYYY-MM-DDTHH:MM[:SS], optionally ending in Z or ±HH:MM)")
        let pattern = /^(\d{4})-(\d{2})-(\d{2})(?:T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d{1,9})?)?(Z|[+-]\d{2}:\d{2})?)?$/
        guard let match = text.wholeMatch(of: pattern),
              let year = Int(match.1), let month = Int(match.2), let day = Int(match.3),
              Self.allowedYears.contains(year) else {
            throw invalid
        }
        guard let hourText = match.4 else {
            let calendarDay = MacToolDay(year: year, month: month, day: day)
            guard dateExists(calendarDay.dateComponents, in: timeZone) else { throw invalid }
            return .day(calendarDay)
        }
        guard let hour = Int(hourText), let minute = Int(match.5 ?? "") else { throw invalid }
        let second = match.6.flatMap { Int($0) } ?? 0
        var dateTimeZone = timeZone
        if let offsetText = match.7 {
            guard let offsetTimeZone = Self.timeZone(forOffset: String(offsetText)) else { throw invalid }
            dateTimeZone = offsetTimeZone
        }
        let dateComponents = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard dateExists(dateComponents, in: dateTimeZone), let momentDate = Self.gregorianCalendar(in: dateTimeZone).date(from: dateComponents) else {
            throw invalid
        }
        return .moment(momentDate)
    }

    // A day counts from its first moment, so a day-only `to` or `dueBefore` excludes that day.
    func startOfRange(_ text: String, field: String) throws(MacToolInputError) -> Date {
        switch try date(text, field: field) {
        case .moment(let momentDate):
            return momentDate
        case .day(let calendarDay):
            guard let dayStartDate = Self.gregorianCalendar(in: timeZone).date(from: calendarDay.dateComponents) else {
                throw MacToolInputError("\(field) isn't a day that exists")
            }
            return dayStartDate
        }
    }

    private func eventTiming(start: MacToolDate, end: MacToolDate) throws(MacToolInputError) -> CalendarEventCreationRequest.Timing {
        switch (start, end) {
        case (.moment(let startDate), .moment(let endDate)):
            guard endDate > startDate else { throw MacToolInputError("end must be after start") }
            guard endDate.timeIntervalSince(startDate) <= Double(Self.maximumDaySpan) * Self.secondsPerDay else {
                throw MacToolInputError("an event can last at most \(Self.maximumDaySpan) days")
            }
            return .timed(startDate: startDate, endDate: endDate)
        case (.day(let firstDay), .day(let lastDay)):
            let calendar = Self.gregorianCalendar(in: timeZone)
            guard let firstDate = calendar.date(from: firstDay.dateComponents),
                  let lastDate = calendar.date(from: lastDay.dateComponents),
                  let dayCount = calendar.dateComponents([.day], from: firstDate, to: lastDate).day else {
                throw MacToolInputError("start and end must be days that exist")
            }
            guard dayCount >= 0 else { throw MacToolInputError("end must be on or after start") }
            guard dayCount < Self.maximumDaySpan else {
                throw MacToolInputError("an event can last at most \(Self.maximumDaySpan) days")
            }
            return .allDay(firstDay: firstDay, lastDay: lastDay)
        default:
            throw MacToolInputError("start and end must both be dates (an all-day event) or both be date-times")
        }
    }

    // Foundation rolls impossible dates over (30 February becomes 2 March), so a date
    // exists only if it reads back as the same parts. A time skipped by a daylight-saving
    // change reads back differently too and is refused the same way. A day is compared by
    // year, month and day only: where the clocks change at midnight (Santiago, Havana,
    // Beirut) the day's first moment is 01:00, and the day still exists.
    private func dateExists(_ dateComponents: DateComponents, in dateTimeZone: TimeZone) -> Bool {
        let calendar = Self.gregorianCalendar(in: dateTimeZone)
        guard let date = calendar.date(from: dateComponents) else { return false }
        let readBackComponents = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let isSameDay = readBackComponents.year == dateComponents.year
            && readBackComponents.month == dateComponents.month
            && readBackComponents.day == dateComponents.day
        guard dateComponents.hour != nil else { return isSameDay }
        return isSameDay
            && readBackComponents.hour == dateComponents.hour
            && readBackComponents.minute == dateComponents.minute
            && readBackComponents.second == (dateComponents.second ?? 0)
    }

    static func gregorianCalendar(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    // `Z` or `±HH:MM`, at most ±18:00 (ISO 8601's range).
    private static func timeZone(forOffset offsetText: String) -> TimeZone? {
        if offsetText == "Z" { return TimeZone(secondsFromGMT: 0) }
        let sign = offsetText.hasPrefix("-") ? -1 : 1
        let offsetParts = offsetText.dropFirst().split(separator: ":")
        guard offsetParts.count == 2, let offsetHours = Int(offsetParts[0]), let offsetMinutes = Int(offsetParts[1]),
              offsetMinutes < 60, offsetHours * 60 + offsetMinutes <= 18 * 60 else {
            return nil
        }
        return TimeZone(secondsFromGMT: sign * (offsetHours * 3600 + offsetMinutes * 60))
    }
}

// Reads one call's arguments by name, remembering which it read, so any argument the
// tool doesn't take can be refused afterwards. Shared with `BrowserToolInput`, whose tools
// the same helper serves.
final class ArgumentReader {
    private let arguments: [String: JobJSONValue]
    private var readArgumentNames: Set<String> = []

    init(arguments: [String: JobJSONValue]) {
        self.arguments = arguments
    }

    func optionalString(_ argumentName: String) throws(MacToolInputError) -> String? {
        readArgumentNames.insert(argumentName)
        switch arguments[argumentName] {
        case nil, .null:
            return nil
        case .string(let stringValue):
            return stringValue
        default:
            throw MacToolInputError("\(argumentName) must be a string")
        }
    }

    func requiredString(_ argumentName: String) throws(MacToolInputError) -> String {
        guard let stringValue = try optionalString(argumentName) else {
            throw MacToolInputError("\(argumentName) is required")
        }
        return stringValue
    }

    // Trimmed; nil when absent, refused when present but empty or longer than the cap.
    func optionalText(_ argumentName: String, maximumCharacterCount: Int) throws(MacToolInputError) -> String? {
        guard let stringValue = try optionalString(argumentName) else { return nil }
        let trimmedText = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { throw MacToolInputError("\(argumentName) is empty") }
        guard trimmedText.count <= maximumCharacterCount else {
            throw MacToolInputError("\(argumentName) is longer than \(maximumCharacterCount) characters")
        }
        // NUL can't be stored by the frameworks' C layers and has no use in any field here.
        guard !trimmedText.unicodeScalars.contains("\u{0}") else {
            throw MacToolInputError("\(argumentName) contains a NUL character")
        }
        return trimmedText
    }

    func requiredText(_ argumentName: String, maximumCharacterCount: Int) throws(MacToolInputError) -> String {
        guard let text = try optionalText(argumentName, maximumCharacterCount: maximumCharacterCount) else {
            throw MacToolInputError("\(argumentName) is required")
        }
        return text
    }

    func optionalBool(_ argumentName: String) throws(MacToolInputError) -> Bool? {
        readArgumentNames.insert(argumentName)
        switch arguments[argumentName] {
        case nil, .null:
            return nil
        case .bool(let boolValue):
            return boolValue
        default:
            throw MacToolInputError("\(argumentName) must be true or false")
        }
    }

    // A whole number within `allowedRange`; a fraction, a string or a number outside it is refused.
    func requiredInteger(_ argumentName: String, allowedRange: ClosedRange<Int64>) throws(MacToolInputError) -> Int64 {
        readArgumentNames.insert(argumentName)
        switch arguments[argumentName] {
        case nil, .null:
            throw MacToolInputError("\(argumentName) is required")
        case .integer(let integerValue) where allowedRange.contains(integerValue):
            return integerValue
        default:
            throw MacToolInputError("\(argumentName) must be a whole number from \(allowedRange.lowerBound) to \(allowedRange.upperBound)")
        }
    }

    func refuseUnreadArguments() throws(MacToolInputError) {
        let unknownArgumentNames = Set(arguments.keys).subtracting(readArgumentNames).sorted()
        guard unknownArgumentNames.isEmpty else {
            throw MacToolInputError("unknown argument\(unknownArgumentNames.count == 1 ? "" : "s"): \(unknownArgumentNames.joined(separator: ", "))")
        }
    }
}

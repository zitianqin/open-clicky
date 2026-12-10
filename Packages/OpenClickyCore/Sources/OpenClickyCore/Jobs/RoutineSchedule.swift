import Foundation

// A wall-clock time of day for a routine's runs, in the user's calendar and time zone at
// planning time (not stored with a zone: "8:00" means 8:00 wherever the Mac is).
// Validated on creation and on decoding, so an edited routines.json can't hold a time
// the calendar would have to guess at.
public struct RoutineTimeOfDay: Codable, Hashable, Sendable {
    static let hoursInDay = 0...23
    static let minutesInHour = 0...59

    public let hour: Int
    public let minute: Int

    public init?(hour: Int, minute: Int) {
        guard Self.hoursInDay.contains(hour), Self.minutesInHour.contains(minute) else {
            return nil
        }
        self.hour = hour
        self.minute = minute
    }

    // The hour and minute `date` shows in `calendar` (its time zone), for the editor's
    // time picker. Seconds are dropped: routines run on the minute.
    public init?(hourAndMinuteOf date: Date, calendar: Calendar) {
        let dateComponents = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = dateComponents.hour, let minute = dateComponents.minute else {
            return nil
        }
        self.init(hour: hour, minute: minute)
    }

    // This time of day on a day that has every time of day (no daylight-saving change in
    // any time zone), so it always exists: for showing the time (`displayText`) and for
    // the editor's time picker, which shows only the hour and minute. Nil only if the
    // calendar can't place it at all.
    public func dateOnDayWithEveryTimeOfDay(calendar: Calendar) -> Date? {
        let dayWithEveryTimeOfDay = Date(timeIntervalSinceReferenceDate: Self.secondsFromReferenceDateToMidJanuary)
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: dayWithEveryTimeOfDay)
    }

    // The time as the user writes it ("8:00 AM", "08:00"): an hour and minute format
    // style, whose hour follows the locale's hour cycle. Pass `Locale.autoupdatingCurrent`,
    // which carries the system's 24-hour setting as that hour cycle (a 12-hour locale with
    // the setting on reads "08:00").
    public func displayText(calendar: Calendar, locale: Locale) -> String {
        guard let dateAtThisTime = dateOnDayWithEveryTimeOfDay(calendar: calendar) else {
            return Self.twentyFourHourText(hour: hour, minute: minute)
        }
        let hourAndMinuteFormatStyle = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute()
        return dateAtThisTime.formatted(hourAndMinuteFormatStyle)
    }

    // "08:00": the directive text's form, also the fallback when the calendar can't place
    // the time.
    static func twentyFourHourText(hour: Int, minute: Int) -> String {
        String(format: "%02d:%02d", hour, minute)
    }

    // 14 days after 1 January 2001 00:00 UTC: 14 or 15 January in every time zone, midwinter
    // or midsummer, weeks away from any daylight-saving change.
    private static let secondsFromReferenceDateToMidJanuary: TimeInterval = 14 * 24 * 60 * 60

    private enum CodingKeys: String, CodingKey {
        case hour
        case minute
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedHour = try container.decode(Int.self, forKey: .hour)
        let decodedMinute = try container.decode(Int.self, forKey: .minute)
        guard let validTimeOfDay = RoutineTimeOfDay(hour: decodedHour, minute: decodedMinute) else {
            throw DecodingError.dataCorruptedError(forKey: .hour, in: container, debugDescription: "\(decodedHour):\(decodedMinute) isn't a time of day")
        }
        self = validTimeOfDay
    }
}

// How many hours apart an "every N hours" routine runs. Validated like
// `RoutineTimeOfDay`, so no stored value can make the schedule run more often than the
// cap or never.
public struct RoutineHourInterval: Codable, Hashable, Sendable {
    // At least an hour apart: the frequency cap, so a routine can't turn into a stream of
    // paid runs. At most a day: anything longer is a daily routine. Public so the
    // editor's stepper offers exactly these.
    public static let allowedHours = 1...24

    public let hours: Int

    public init?(hours: Int) {
        guard Self.allowedHours.contains(hours) else {
            return nil
        }
        self.hours = hours
    }

    var timeInterval: TimeInterval {
        TimeInterval(hours) * RoutineSchedule.secondsPerHour
    }

    public init(from decoder: any Decoder) throws {
        let decodedHours = try decoder.singleValueContainer().decode(Int.self)
        guard let validInterval = RoutineHourInterval(hours: decodedHours) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Every \(decodedHours) hours isn't an allowed interval"))
        }
        self = validInterval
    }

    public func encode(to encoder: any Encoder) throws {
        var singleValueContainer = encoder.singleValueContainer()
        try singleValueContainer.encode(hours)
    }
}

// When a routine runs. Three forms only; the chat agent writes them as directive text
// (`daily 08:00`, `weekdays 08:00`, `every 3h`) and anything else is rejected, never
// guessed at.
public enum RoutineSchedule: Codable, Hashable, Sendable {
    case daily(at: RoutineTimeOfDay)
    // The days the user's calendar doesn't count as weekend (`Calendar.isDateInWeekend`,
    // from its locale), so a Friday–Saturday weekend skips Friday and Saturday.
    case weekdays(at: RoutineTimeOfDay)
    // Anchored to an occurrence (the last consumed one, else the routine's creation),
    // counted in elapsed hours, so a daylight-saving change never shortens or doubles an
    // interval.
    case everyHours(RoutineHourInterval)

    static let secondsPerHour: TimeInterval = 60 * 60

    // Half of a day, the interval of a daily routine: an 8:00 run missed while the Mac
    // slept still runs at 9:30, but not at 23:00, when it's closer to the next one than
    // to its own. Weekdays use the same window (plan Revision 1): a Friday run missed
    // until Monday is far past it either way.
    static let catchUpWindowForTimeOfDaySchedules: TimeInterval = 12 * secondsPerHour

    // Today, whose occurrence may already be past, then a week: a week holds at least
    // one weekday in every calendar that has weekdays at all. A calendar that counts every
    // day as weekend has none, and the routine never runs rather than running on a weekend.
    static let maximumDaysSearchedForNextOccurrence = 8

    // How long after a missed occurrence a single catch-up run may still start: half the
    // interval, so a late run is always closer to its own occurrence than to the next.
    public var catchUpWindow: TimeInterval {
        switch self {
        case .daily, .weekdays:
            return Self.catchUpWindowForTimeOfDaySchedules
        case .everyHours(let hourInterval):
            return hourInterval.timeInterval / 2
        }
    }

    // The first occurrence strictly after `date`, or nil if the calendar has none (no
    // weekday at all). `intervalAnchor` is only read by `everyHours`: the occurrence the
    // interval counts from.
    //
    // Time-of-day forms work out each day's one occurrence from the start of that day
    // and walk forward a day at a time, rather than asking for the next matching time
    // after `date`: when the clocks go back, a date between the two 1:30s would
    // otherwise match the second one and run that day twice. A time that happens twice
    // runs at the first. A time that doesn't exist that day (the spring-forward gap) runs
    // at the end of the gap, the first time after it (see `occurrence(on:at:calendar:)`).
    // So a day never has more than one occurrence, and has none only if the calendar
    // can't place one on it at all.
    public func nextOccurrence(after date: Date, intervalAnchor: Date, calendar: Calendar) -> Date? {
        switch self {
        case .daily(let timeOfDay):
            return Self.firstDailyOccurrence(after: date, at: timeOfDay, calendar: calendar) { _ in true }
        case .weekdays(let timeOfDay):
            return Self.firstDailyOccurrence(after: date, at: timeOfDay, calendar: calendar) { occurrence in
                !calendar.isDateInWeekend(occurrence)
            }
        case .everyHours(let hourInterval):
            let intervalLength = hourInterval.timeInterval
            let intervalsSinceAnchor = ((date.timeIntervalSince(intervalAnchor)) / intervalLength).rounded(.down)
            return intervalAnchor.addingTimeInterval((intervalsSinceAnchor + 1) * intervalLength)
        }
    }

    // The first day's occurrence, from the day `date` falls on, that is after `date` and
    // on a day `isRunDay` accepts.
    private static func firstDailyOccurrence(
        after date: Date,
        at timeOfDay: RoutineTimeOfDay,
        calendar: Calendar,
        isRunDay: (Date) -> Bool
    ) -> Date? {
        let startOfFirstDay = calendar.startOfDay(for: date)
        for dayOffset in 0..<maximumDaysSearchedForNextOccurrence {
            guard let dayInSearch = calendar.date(byAdding: .day, value: dayOffset, to: startOfFirstDay) else {
                return nil
            }
            if let occurrence = occurrence(on: dayInSearch, at: timeOfDay, calendar: calendar), occurrence > date, isRunDay(occurrence) {
                return occurrence
            }
        }
        return nil
    }

    // The day's one occurrence of `timeOfDay`, or nil if the calendar can't place it on
    // that day. `.nextTime` moves a time in a spring-forward gap past the gap, but when
    // the gap doesn't end on the hour (Lord Howe goes from 2:00 to 2:30) it overshoots
    // to the same time the next day, which would skip this day entirely. Then the
    // occurrence is the end of the gap: the day's daylight-saving transition.
    private static func occurrence(on dayInSearch: Date, at timeOfDay: RoutineTimeOfDay, calendar: Calendar) -> Date? {
        guard let settledOccurrence = calendar.date(
            bySettingHour: timeOfDay.hour,
            minute: timeOfDay.minute,
            second: 0,
            of: dayInSearch,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first,
            direction: .forward
        ) else {
            return nil
        }
        if calendar.isDate(settledOccurrence, inSameDayAs: dayInSearch) {
            return settledOccurrence
        }
        let startOfDayInSearch = calendar.startOfDay(for: dayInSearch)
        guard let daylightSavingTransition = calendar.timeZone.nextDaylightSavingTimeTransition(after: startOfDayInSearch),
              calendar.isDate(daylightSavingTransition, inSameDayAs: dayInSearch) else {
            return nil
        }
        return daylightSavingTransition
    }

    // MARK: Words

    // The schedule as the Routines tab shows it: "Every day at 8:00 AM", "Weekdays at
    // 08:00", "Every hour", "Every 3 hours", with the time in the user's locale.
    public func displayText(calendar: Calendar, locale: Locale) -> String {
        switch self {
        case .daily(let timeOfDay):
            return "Every day at " + timeOfDay.displayText(calendar: calendar, locale: locale)
        case .weekdays(let timeOfDay):
            return "Weekdays at " + timeOfDay.displayText(calendar: calendar, locale: locale)
        case .everyHours(let hourInterval):
            return hourInterval.hours == 1 ? "Every hour" : "Every \(hourInterval.hours) hours"
        }
    }

    // MARK: Directive text

    // The form the chat agent writes and the recall block quotes. Round-trips through
    // `init?(directiveText:)`.
    public var directiveText: String {
        switch self {
        case .daily(let timeOfDay):
            return "daily " + Self.directiveText(of: timeOfDay)
        case .weekdays(let timeOfDay):
            return "weekdays " + Self.directiveText(of: timeOfDay)
        case .everyHours(let hourInterval):
            return "every \(hourInterval.hours)h"
        }
    }

    // Reads `daily HH:MM`, `weekdays HH:MM` (24-hour, two digits each) or `every Nh`
    // (1 to 24). Letter case and the whitespace around it are ignored, since the agent may
    // change them; any other spelling, an out-of-range time or interval, or extra words
    // return nil.
    public init?(directiveText: String) {
        let trimmedDirectiveText = directiveText.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeOfDayPattern = /(daily|weekdays) ([0-9]{2}):([0-9]{2})/.ignoresCase()
        let hourIntervalPattern = /every ([0-9]{1,2})h/.ignoresCase()
        if let timeOfDayMatch = trimmedDirectiveText.wholeMatch(of: timeOfDayPattern) {
            guard let hour = Int(timeOfDayMatch.output.2),
                  let minute = Int(timeOfDayMatch.output.3),
                  let timeOfDay = RoutineTimeOfDay(hour: hour, minute: minute) else {
                return nil
            }
            self = timeOfDayMatch.output.1.lowercased() == "daily" ? .daily(at: timeOfDay) : .weekdays(at: timeOfDay)
            return
        }
        if let hourIntervalMatch = trimmedDirectiveText.wholeMatch(of: hourIntervalPattern) {
            guard let hours = Int(hourIntervalMatch.output.1),
                  let hourInterval = RoutineHourInterval(hours: hours) else {
                return nil
            }
            self = .everyHours(hourInterval)
            return
        }
        return nil
    }

    private static func directiveText(of timeOfDay: RoutineTimeOfDay) -> String {
        RoutineTimeOfDay.twentyFourHourText(hour: timeOfDay.hour, minute: timeOfDay.minute)
    }
}

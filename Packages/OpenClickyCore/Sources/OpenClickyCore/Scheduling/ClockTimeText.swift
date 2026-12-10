import Foundation

// A time of day as the user writes it ("8:00 AM", "08:00"): an hour and minute format
// style, whose hour follows the locale's hour cycle. Pass `Locale.autoupdatingCurrent`,
// which carries the system's 24-hour setting as that hour cycle (a 12-hour locale with the
// setting on reads "08:00"), and a calendar whose time zone places the date. The one
// format routines' schedules and meeting heads-ups both show.
enum ClockTimeText {
    static func hourAndMinute(of date: Date, calendar: Calendar, locale: Locale) -> String {
        date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute())
    }
}

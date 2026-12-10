import Foundation
import Testing
@testable import OpenClickyCore

struct RoutineScheduleTests {
    private func calendar(timeZoneIdentifier: String, localeIdentifier: String = "en_US") throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: timeZoneIdentifier))
        calendar.locale = Locale(identifier: localeIdentifier)
        return calendar
    }

    private func date(_ iso8601Text: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: iso8601Text))
    }

    private func timeOfDay(_ hour: Int, _ minute: Int) throws -> RoutineTimeOfDay {
        try #require(RoutineTimeOfDay(hour: hour, minute: minute))
    }

    // The occurrences after `startDate`, one after another.
    private func occurrences(of schedule: RoutineSchedule, after startDate: Date, count: Int, intervalAnchor: Date? = nil, calendar: Calendar) throws -> [Date] {
        var occurrences: [Date] = []
        var searchStartDate = startDate
        for _ in 0..<count {
            let occurrence = try #require(schedule.nextOccurrence(after: searchStartDate, intervalAnchor: intervalAnchor ?? startDate, calendar: calendar))
            occurrences.append(occurrence)
            searchStartDate = occurrence
        }
        return occurrences
    }

    // New York springs forward on 8 March 2026 (2:00 → 3:00): 2:30 doesn't exist that day,
    // so it runs once, at the next time that does, and at 2:30 again after.
    @Test func dailyRunsOnceOnTheDayDaylightSavingStarts() throws {
        let newYorkCalendar = try calendar(timeZoneIdentifier: "America/New_York")
        let schedule = RoutineSchedule.daily(at: try timeOfDay(2, 30))
        #expect(try occurrences(of: schedule, after: date("2026-03-07T12:00:00-05:00"), count: 3, calendar: newYorkCalendar) == [
            try date("2026-03-08T03:00:00-04:00"),
            try date("2026-03-09T02:30:00-04:00"),
            try date("2026-03-10T02:30:00-04:00"),
        ])
    }

    // New York falls back on 1 November 2026 (1:00–2:00 happens twice): 1:30 runs at the
    // first one only.
    @Test func dailyRunsOnceOnTheDayDaylightSavingEnds() throws {
        let newYorkCalendar = try calendar(timeZoneIdentifier: "America/New_York")
        let schedule = RoutineSchedule.daily(at: try timeOfDay(1, 30))
        #expect(try occurrences(of: schedule, after: date("2026-10-31T12:00:00-04:00"), count: 3, calendar: newYorkCalendar) == [
            try date("2026-11-01T01:30:00-04:00"),
            try date("2026-11-02T01:30:00-05:00"),
            try date("2026-11-03T01:30:00-05:00"),
        ])
    }

    // Starting between the two 1:30s of the night the clocks go back, the day's run has
    // already happened at the first one, so the next is the following day's.
    @Test func noSecondRunInTheRepeatedHour() throws {
        let newYorkCalendar = try calendar(timeZoneIdentifier: "America/New_York")
        let betweenTheTwoRepeatedTimes = try date("2026-11-01T01:45:00-04:00")
        let expectedNextOccurrence = try date("2026-11-02T01:30:00-05:00")
        for schedule in [RoutineSchedule.daily(at: try timeOfDay(1, 30)), .weekdays(at: try timeOfDay(1, 30))] {
            #expect(schedule.nextOccurrence(after: betweenTheTwoRepeatedTimes, intervalAnchor: betweenTheTwoRepeatedTimes, calendar: newYorkCalendar) == expectedNextOccurrence)
        }
    }

    // Regression: Lord Howe springs forward from 2:00 to 2:30 on 3 October 2027, and
    // `.nextTime` put 2:15 on the next day, so that day had no run. It runs once, at the
    // gap's end.
    @Test func aTimeInAHalfHourGapRunsOnceAtTheGapsEnd() throws {
        let lordHoweCalendar = try calendar(timeZoneIdentifier: "Australia/Lord_Howe")
        for schedule in [RoutineSchedule.daily(at: try timeOfDay(2, 15)), .weekdays(at: try timeOfDay(2, 15))] {
            let startDate = try date("2027-10-02T12:00:00+10:30")
            let occurrencesAfterStart = try occurrences(of: schedule, after: startDate, count: 2, calendar: lordHoweCalendar)
            // 3 October 2027 is a Sunday, so the weekday schedule's next run is Monday's.
            if case .daily = schedule {
                #expect(occurrencesAfterStart == [try date("2027-10-03T02:30:00+11:00"), try date("2027-10-04T02:15:00+11:00")])
            } else {
                #expect(occurrencesAfterStart == [try date("2027-10-04T02:15:00+11:00"), try date("2027-10-05T02:15:00+11:00")])
            }
        }
    }

    // Santiago springs forward at midnight (0:00 to 1:00): 0:30 runs once, at 1:00.
    @Test func aTimeInAMidnightGapRunsOnceAtTheGapsEnd() throws {
        let santiagoCalendar = try calendar(timeZoneIdentifier: "America/Santiago")
        let schedule = RoutineSchedule.daily(at: try timeOfDay(0, 30))
        #expect(try occurrences(of: schedule, after: date("2026-09-05T12:00:00-04:00"), count: 2, calendar: santiagoCalendar) == [
            try date("2026-09-06T01:00:00-03:00"),
            try date("2026-09-07T00:30:00-03:00"),
        ])
    }

    // The weekend comes from the calendar's locale: in Israel it's Friday and Saturday.
    @Test func weekdaysSkipTheCalendarsOwnWeekend() throws {
        let israelCalendar = try calendar(timeZoneIdentifier: "Asia/Jerusalem", localeIdentifier: "he_IL")
        let schedule = RoutineSchedule.weekdays(at: try timeOfDay(8, 0))
        // Thursday 10 December 2026, after 8:00.
        let thursdayEvening = try date("2026-12-10T18:00:00+02:00")
        #expect(try occurrences(of: schedule, after: thursdayEvening, count: 2, calendar: israelCalendar) == [
            try date("2026-12-13T08:00:00+02:00"),
            try date("2026-12-14T08:00:00+02:00"),
        ])

        let unitedStatesCalendar = try calendar(timeZoneIdentifier: "Asia/Jerusalem", localeIdentifier: "en_US")
        #expect(try occurrences(of: schedule, after: thursdayEvening, count: 2, calendar: unitedStatesCalendar) == [
            try date("2026-12-11T08:00:00+02:00"),
            try date("2026-12-14T08:00:00+02:00"),
        ])
    }

    // Counted from the anchor in elapsed hours, so the night the clocks spring forward
    // still has its runs three real hours apart (23:10 EST, then 3:10 EDT on the wall
    // clock, then 6:10 EDT).
    @Test func everyHoursCountsFromTheAnchorInElapsedHours() throws {
        let newYorkCalendar = try calendar(timeZoneIdentifier: "America/New_York")
        let schedule = RoutineSchedule.everyHours(try #require(RoutineHourInterval(hours: 3)))
        let anchor = try date("2026-03-07T23:10:00-05:00")
        // Strictly after: an occurrence exactly at `after` isn't the next one.
        #expect(schedule.nextOccurrence(after: anchor, intervalAnchor: anchor, calendar: newYorkCalendar) == anchor.addingTimeInterval(3 * 3600))
        #expect(schedule.nextOccurrence(after: anchor.addingTimeInterval(7 * 3600), intervalAnchor: anchor, calendar: newYorkCalendar) == anchor.addingTimeInterval(9 * 3600))
        #expect(try occurrences(of: schedule, after: anchor, count: 2, intervalAnchor: anchor, calendar: newYorkCalendar) == [
            try date("2026-03-08T03:10:00-04:00"),
            try date("2026-03-08T06:10:00-04:00"),
        ])
    }

    @Test func catchUpWindowIsHalfTheInterval() throws {
        #expect(RoutineSchedule.daily(at: try timeOfDay(8, 0)).catchUpWindow == 12 * 3600)
        #expect(RoutineSchedule.weekdays(at: try timeOfDay(8, 0)).catchUpWindow == 12 * 3600)
        #expect(RoutineSchedule.everyHours(try #require(RoutineHourInterval(hours: 1))).catchUpWindow == 30 * 60)
    }

    @Test func directiveTextAcceptsTheThreeFormsAndRoundTrips() throws {
        #expect(RoutineSchedule(directiveText: "daily 08:00") == .daily(at: try timeOfDay(8, 0)))
        #expect(RoutineSchedule(directiveText: " Weekdays 23:59\n") == .weekdays(at: try timeOfDay(23, 59)))
        #expect(RoutineSchedule(directiveText: "every 3h") == .everyHours(try #require(RoutineHourInterval(hours: 3))))
        #expect(RoutineSchedule(directiveText: "EVERY 24H") == .everyHours(try #require(RoutineHourInterval(hours: 24))))
        for directiveText in ["daily 08:00", "weekdays 00:05", "every 1h", "every 24h"] {
            #expect(RoutineSchedule(directiveText: directiveText)?.directiveText == directiveText)
        }
    }

    @Test func directiveTextRejectsEverythingElse() {
        let rejectedDirectiveTexts = [
            "", "daily", "daily 8:00", "daily 24:00", "daily 08:60", "daily 08:00 please",
            "weekly 08:00", "weekends 08:00", "every 0h", "every 25h", "every 3 h", "every 3",
            "every 30m", "every -1h", "daily  08:00", "every 3h daily 08:00", "08:00",
        ]
        for rejectedDirectiveText in rejectedDirectiveTexts {
            #expect(RoutineSchedule(directiveText: rejectedDirectiveText) == nil, "\(rejectedDirectiveText)")
        }
    }

    // A hand-edited file can't hold a time or interval the constructors refuse.
    @Test func decodingRefusesInvalidTimesAndIntervals() throws {
        let decoder = JSONDecoder()
        let validSchedule = RoutineSchedule.daily(at: try timeOfDay(8, 0))
        #expect(try decoder.decode(RoutineSchedule.self, from: JSONEncoder().encode(validSchedule)) == validSchedule)
        #expect(throws: DecodingError.self) {
            try decoder.decode(RoutineTimeOfDay.self, from: Data(#"{"hour":25,"minute":0}"#.utf8))
        }
        #expect(throws: DecodingError.self) {
            try decoder.decode(RoutineHourInterval.self, from: Data("0".utf8))
        }
    }
}

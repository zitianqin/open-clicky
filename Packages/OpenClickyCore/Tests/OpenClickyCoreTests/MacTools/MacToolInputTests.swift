import Foundation
import Testing
@testable import OpenClickyCore

// Each tool's input validation (plan D11), before any framework is called.
struct MacToolInputTests {
    private let timeZone = TimeZone(identifier: "Europe/Berlin")!
    private var input: MacToolInput { MacToolInput(timeZone: timeZone) }

    private func request(_ toolName: MacToolName, _ arguments: [String: JobJSONValue]) throws(MacToolInputError) -> MacToolRequest {
        try input.request(for: toolName, arguments: arguments)
    }

    private func refusal(_ toolName: MacToolName, _ arguments: [String: JobJSONValue]) -> String? {
        do {
            _ = try input.request(for: toolName, arguments: arguments)
            return nil
        } catch {
            return error.description
        }
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, in dateTimeZone: TimeZone? = nil) -> Date {
        MacToolInput.gregorianCalendar(in: dateTimeZone ?? timeZone).date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    // MARK: Dates

    @Test func readsDaysAndDateTimesWithAndWithoutOffsets() throws {
        #expect(try input.date("2026-12-11", field: "x") == .day(MacToolDay(year: 2026, month: 12, day: 11)))
        #expect(try input.date("2026-12-11T09:30", field: "x") == .moment(date(2026, 12, 11, 9, 30)))
        #expect(try input.date("2026-12-11T09:30:15.250", field: "x") == .moment(date(2026, 12, 11, 9, 30).addingTimeInterval(15)))
        #expect(try input.date("2026-12-11T08:30:00Z", field: "x") == .moment(date(2026, 12, 11, 9, 30)))
        #expect(try input.date("2026-12-11T19:30:00+11:00", field: "x") == .moment(date(2026, 12, 11, 9, 30)))
    }

    // Where the clocks change at midnight the day starts at 01:00, but the day exists.
    @Test(arguments: [
        ("America/Santiago", "2026-09-06"),
        ("America/Havana", "2026-03-08"),
        ("Asia/Beirut", "2026-03-29"),
    ])
    func acceptsADayWhoseMidnightIsSkipped(timeZoneIdentifier: String, dayText: String) throws {
        let midnightInput = MacToolInput(timeZone: TimeZone(identifier: timeZoneIdentifier)!)
        let dayParts = dayText.split(separator: "-").compactMap { Int($0) }
        #expect(try midnightInput.date(dayText, field: "x") == .day(MacToolDay(year: dayParts[0], month: dayParts[1], day: dayParts[2])))
        // The skipped midnight itself doesn't exist.
        #expect(throws: MacToolInputError.self) { try midnightInput.date("\(dayText)T00:30", field: "x") }
        #expect(try midnightInput.startOfRange(dayText, field: "x") < midnightInput.startOfRange("\(dayText)T12:00", field: "x"))
    }

    @Test(arguments: [
        "2026-02-30", "2026-13-01", "2026-12-11T24:00", "2026-12-11T09:60", "2026-12-11T09:30:60",
        "26-12-11", "2026-12-11 09:30", "2026-12-11T09", "2026-12-11T09:30+11", "2026-12-11T09:30+19:00",
        "1899-12-31", "2201-01-01", "next tuesday", "", "2026-12-11T09:30Z ",
        // Skipped by the spring daylight-saving change in Berlin.
        "2026-03-29T02:30",
    ])
    func refusesDatesThatDontExistOrArentInTheForm(text: String) {
        #expect(throws: MacToolInputError.self) { try input.date(text, field: "from") }
    }

    // MARK: calendar_list_events

    @Test func calendarListTakesARangeAndOptionalQuery() throws {
        let listRequest = try request(.calendarListEvents, ["from": .string("2026-12-11"), "to": .string("2026-12-12"), "query": .string("  standup ")])
        #expect(listRequest == .calendarListEvents(CalendarEventListRequest(startDate: date(2026, 12, 11), endDate: date(2026, 12, 12), matchingText: "standup", maximumEventCount: MacToolInput.maximumCalendarEventCount)))
    }

    @Test func calendarListRefusesBadRanges() {
        #expect(refusal(.calendarListEvents, ["from": .string("2026-12-12"), "to": .string("2026-12-11")]) == "to must be after from")
        #expect(refusal(.calendarListEvents, ["from": .string("2026-12-11"), "to": .string("2026-12-11")]) == "to must be after from")
        #expect(refusal(.calendarListEvents, ["from": .string("2026-01-01"), "to": .string("2027-01-03")]) == "from and to can be at most 366 days apart")
        #expect(refusal(.calendarListEvents, ["from": .string("2026-12-11")]) == "to is required")
        #expect(refusal(.calendarListEvents, ["from": .integer(1), "to": .string("2026-12-11")]) == "from must be a string")
        #expect(refusal(.calendarListEvents, ["from": .string("2026-12-11"), "to": .string("2026-12-12"), "query": .string("  ")]) == "query is empty")
        #expect(refusal(.calendarListEvents, ["from": .string("2026-12-11"), "to": .string("2026-12-12"), "calendar": .string("Work")]) == "unknown argument: calendar")
    }

    // MARK: calendar_create_event

    @Test func calendarCreateTakesTimedAndAllDayEvents() throws {
        let timedRequest = try request(.calendarCreateEvent, [
            "title": .string("Prep"), "start": .string("2026-12-11T09:00"), "end": .string("2026-12-11T10:00"),
            "calendar": .string("Work"), "location": .string("Room 1"), "notes": .string("Agenda"),
        ])
        #expect(timedRequest == .calendarCreateEvent(CalendarEventCreationRequest(title: "Prep", timing: .timed(startDate: date(2026, 12, 11, 9), endDate: date(2026, 12, 11, 10)), calendarName: "Work", location: "Room 1", notes: "Agenda")))
        let allDayRequest = try request(.calendarCreateEvent, ["title": .string("Trip"), "start": .string("2026-12-11"), "end": .string("2026-12-11")])
        #expect(allDayRequest == .calendarCreateEvent(CalendarEventCreationRequest(title: "Trip", timing: .allDay(firstDay: MacToolDay(year: 2026, month: 12, day: 11), lastDay: MacToolDay(year: 2026, month: 12, day: 11)), calendarName: nil, location: nil, notes: nil)))
    }

    @Test func calendarCreateRefusesBadEvents() {
        let start = JobJSONValue.string("2026-12-11T09:00")
        #expect(refusal(.calendarCreateEvent, ["title": .string("Prep"), "start": start, "end": .string("2026-12-11")]) == "start and end must both be dates (an all-day event) or both be date-times")
        #expect(refusal(.calendarCreateEvent, ["title": .string("Prep"), "start": start, "end": start]) == "end must be after start")
        #expect(refusal(.calendarCreateEvent, ["title": .string("Trip"), "start": .string("2026-12-11"), "end": .string("2026-12-10")]) == "end must be on or after start")
        #expect(refusal(.calendarCreateEvent, ["title": .string("Prep"), "start": start, "end": .string("2028-12-11T09:00")]) == "an event can last at most 366 days")
        #expect(refusal(.calendarCreateEvent, ["start": start, "end": .string("2026-12-11T10:00")]) == "title is required")
        #expect(refusal(.calendarCreateEvent, ["title": .string(String(repeating: "a", count: 256)), "start": start, "end": .string("2026-12-11T10:00")]) == "title is longer than 255 characters")
        #expect(refusal(.calendarCreateEvent, ["title": .string("a\u{0}b"), "start": start, "end": .string("2026-12-11T10:00")]) == "title contains a NUL character")
        #expect(refusal(.calendarCreateEvent, ["title": .string("Prep"), "start": start, "end": .string("2026-12-11T10:00"), "notes": .string(String(repeating: "n", count: 4001))]) == "notes is longer than 4000 characters")
    }

    // MARK: Reminders

    @Test func remindersListDefaultsAndDueBefore() throws {
        #expect(try request(.remindersList, [:]) == .remindersList(RemindersListRequest(listName: nil, includesCompleted: false, dueBefore: nil, maximumReminderCount: MacToolInput.maximumReminderCount)))
        #expect(try request(.remindersList, ["list": .string("Groceries"), "includeCompleted": .bool(true), "dueBefore": .string("2026-12-12")])
            == .remindersList(RemindersListRequest(listName: "Groceries", includesCompleted: true, dueBefore: date(2026, 12, 12), maximumReminderCount: MacToolInput.maximumReminderCount)))
        #expect(refusal(.remindersList, ["includeCompleted": .string("yes")]) == "includeCompleted must be true or false")
        #expect(refusal(.remindersList, ["dueBefore": .string("soon")]) != nil)
    }

    @Test func remindersCreateAndComplete() throws {
        #expect(try request(.remindersCreate, ["title": .string("Prep slides"), "due": .string("2026-12-11")])
            == .remindersCreate(ReminderCreationRequest(title: "Prep slides", due: .day(MacToolDay(year: 2026, month: 12, day: 11)), listName: nil, notes: nil)))
        #expect(refusal(.remindersCreate, ["due": .string("2026-12-11")]) == "title is required")
        #expect(refusal(.remindersCreate, ["title": .string("x"), "due": .string("2026-02-30")]) != nil)
        #expect(try request(.remindersComplete, ["id": .string(" ABC-123 ")]) == .remindersComplete(identifier: "ABC-123"))
        #expect(refusal(.remindersComplete, ["id": .string(String(repeating: "x", count: 257))]) == "id is longer than 256 characters")
        #expect(refusal(.remindersComplete, [:]) == "id is required")
    }

    // MARK: contacts_search

    @Test func contactsSearchNeedsALetterOrDigit() throws {
        #expect(try request(.contactsSearch, ["name": .string(" Ada ")]) == .contactsSearch(name: "Ada"))
        #expect(refusal(.contactsSearch, ["name": .string("***")]) == "name needs at least one letter or digit")
        #expect(refusal(.contactsSearch, ["name": .string(String(repeating: "a", count: 201))]) == "name is longer than 200 characters")
        #expect(refusal(.contactsSearch, ["name": .string("Ada"), "notes": .bool(true)]) == "unknown argument: notes")
    }

    // MARK: Files

    @Test func spotlightSearchBuildsAnEscapedQuery() throws {
        guard case .spotlightSearch(let spotlightQuery) = try request(.spotlightSearch, ["query": .string("lease"), "kind": .string("pdf")]) else {
            Issue.record("not a spotlight search")
            return
        }
        #expect(spotlightQuery.queryString.contains("com.adobe.pdf"))
        #expect(refusal(.spotlightSearch, ["query": .string("lease"), "kind": .string("folder")]) == "kind must be one of pdf, image, presentation, spreadsheet, text, audio, movie")
        #expect(refusal(.spotlightSearch, ["query": .string("*")]) == "query needs at least one letter or digit")
    }

    @Test func copyFileTakesThePathExactly() throws {
        #expect(try request(.copyFileIntoJob, ["path": .string("/Users/someone/a b.pdf ")]) == .copyFileIntoJob(path: "/Users/someone/a b.pdf "))
        #expect(refusal(.copyFileIntoJob, ["path": .string("")]) != nil)
        #expect(refusal(.copyFileIntoJob, ["path": .string("/" + String(repeating: "a", count: Int(PATH_MAX)))]) != nil)
    }

    // The schema and the validator can't drift: every property a schema lists is accepted
    // with a valid value, and leaving out any field it marks required is refused.
    @Test(arguments: MacToolName.allCases)
    func schemaAndValidatorAgree(toolName: MacToolName) throws {
        let validValuesByArgumentName: [String: JobJSONValue] = [
            "from": .string("2026-12-11"), "to": .string("2026-12-12"), "query": .string("lease"),
            "title": .string("Prep"), "start": .string("2026-12-11T09:00"), "end": .string("2026-12-11T10:00"),
            "calendar": .string("Work"), "location": .string("Room 1"), "notes": .string("Agenda"),
            "list": .string("Reminders"), "includeCompleted": .bool(true), "dueBefore": .string("2026-12-12"),
            "due": .string("2026-12-11"), "id": .string("ABC"), "name": .string("Ada"),
            "kind": .string("pdf"), "path": .string("/Users/someone/a.pdf"),
        ]
        let inputSchema = MacToolCatalog.definition(of: toolName).inputSchema
        guard case .object(let propertySchemas) = inputSchema["properties"] else {
            Issue.record("no properties")
            return
        }
        let everyArgument = try propertySchemas.keys.reduce(into: [String: JobJSONValue]()) { arguments, argumentName in
            arguments[argumentName] = try #require(validValuesByArgumentName[argumentName], "no test value for \(argumentName)")
        }
        #expect(refusal(toolName, everyArgument) == nil)
        for requiredArgument in inputSchema["required"]?.arrayValue ?? [] {
            let requiredName = try #require(requiredArgument.stringValue)
            var argumentsWithoutIt = everyArgument
            argumentsWithoutIt[requiredName] = nil
            #expect(refusal(toolName, argumentsWithoutIt) == "\(requiredName) is required")
        }
    }

    // Every tool refuses an argument its schema doesn't name, and every schema says so.
    @Test(arguments: MacToolName.allCases)
    func everyToolRefusesUnknownArgumentsAndItsSchemaAgrees(toolName: MacToolName) {
        #expect(refusal(toolName, ["unexpected": .bool(true)]) != nil)
        #expect(MacToolCatalog.definition(of: toolName).inputSchema["additionalProperties"] == .bool(false))
    }
}

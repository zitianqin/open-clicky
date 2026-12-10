import Foundation
import Testing
@testable import OpenClickyCore

// What the card shows and what is said: escaped or dropped invisible characters, caps on
// whole characters, the user's clock, grouping and the line without details.
struct MeetingHeadsUpTextTests {
    private typealias Fixtures = MeetingTestFixtures

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private static let britishLocale = Locale(identifier: "en_GB")

    private static func group(_ meetings: [UpcomingMeetingCandidate]) throws -> MeetingHeadsUpGroup {
        let groups = MeetingHeadsUpGroup.groups(of: meetings)
        try #require(groups.count == 1)
        return groups[0]
    }

    private static func meetings(titled titles: [String]) -> [UpcomingMeetingCandidate] {
        titles.map { Fixtures.meeting($0, identifier: "\($0)@example.com") }
    }

    // MARK: - Grouping

    struct GroupingCase: CustomTestStringConvertible, Sendable {
        let titles: [String]
        let spokenLine: String
        let lineWithoutDetails: String
        let cardTitles: [String]
        let moreMeetingsText: String?
        var testDescription: String { "\(titles.count) meetings" }
    }

    static let groupingCases: [GroupingCase] = [
        GroupingCase(
            titles: ["Design review"],
            spokenLine: "“Design review” starts at 10:30.",
            lineWithoutDetails: "A meeting starts at 10:30.",
            cardTitles: ["Design review"],
            moreMeetingsText: nil
        ),
        GroupingCase(
            titles: ["Design review", "Budget", "Standup"],
            spokenLine: "“Budget” and 2 other meetings start at 10:30.",
            lineWithoutDetails: "3 meetings start at 10:30.",
            cardTitles: ["Budget", "Design review", "Standup"],
            moreMeetingsText: nil
        ),
        GroupingCase(
            titles: ["Design review", "Budget", "Standup", "Retro", "Hiring"],
            spokenLine: "“Budget” and 4 other meetings start at 10:30.",
            lineWithoutDetails: "5 meetings start at 10:30.",
            cardTitles: ["Budget", "Design review", "Hiring"],
            moreMeetingsText: "and 2 more"
        ),
    ]

    @Test(arguments: groupingCases)
    func groupsAreNamedByTheirFirstMeetingAndCounted(_ groupingCase: GroupingCase) throws {
        let group = try Self.group(Self.meetings(titled: groupingCase.titles))
        #expect(MeetingHeadsUpText.spokenLine(for: group, calendar: Self.utcCalendar, locale: Self.britishLocale) == groupingCase.spokenLine)
        #expect(MeetingHeadsUpText.lineWithoutDetails(for: group, calendar: Self.utcCalendar, locale: Self.britishLocale) == groupingCase.lineWithoutDetails)
        let card = MeetingHeadsUpText.card(for: group, calendar: Self.utcCalendar, locale: Self.britishLocale)
        #expect(card.meetings.map(\.title) == groupingCase.cardTitles)
        #expect(card.moreMeetingsText == groupingCase.moreMeetingsText)
    }

    @Test func twoMeetingsSayOneOtherMeeting() throws {
        let group = try Self.group(Self.meetings(titled: ["Design review", "Budget"]))
        #expect(MeetingHeadsUpText.spokenLine(for: group, calendar: Self.utcCalendar, locale: Self.britishLocale) == "“Budget” and 1 other meeting start at 10:30.")
    }

    // MARK: - The line without details

    @Test func theLineWithoutDetailsCarriesNoTitleOrLocation() throws {
        let group = try Self.group([Fixtures.meeting("Secret acquisition talks", location: "Board room")])
        let line = MeetingHeadsUpText.lineWithoutDetails(for: group, calendar: Self.utcCalendar, locale: Self.britishLocale)
        #expect(!line.contains("Secret"))
        #expect(!line.contains("Board"))
        #expect(line == "A meeting starts at 10:30.")
    }

    // MARK: - Untrusted titles

    @Test func bidiOverridesAreShownEscapedOnTheCardAndDroppedFromSpeech() throws {
        let title = "Design \u{202E}weiver\u{202C} review"
        let group = try Self.group([Fixtures.meeting(title, location: "Room\u{2066} 4")])
        let card = MeetingHeadsUpText.card(for: group, calendar: Self.utcCalendar, locale: Self.britishLocale)
        #expect(card.meetings[0].title == "Design \\u{202E}weiver\\u{202C} review")
        #expect(card.meetings[0].location == "Room\\u{2066} 4")
        #expect(MeetingHeadsUpText.spokenLine(for: group, calendar: Self.utcCalendar, locale: Self.britishLocale) == "“Design weiver review” starts at 10:30.")
    }

    // The joiners spell emoji and some scripts: escaping them would break both on the card.
    @Test func joinersSurviveOnTheCardAndInSpeech() {
        let title = "👩\u{200D}💻 and a ZWNJ: می\u{200C}خواهم"
        #expect(MeetingHeadsUpText.cardTitle(of: title) == title)
        #expect(MeetingHeadsUpText.spokenTitle(of: title) == title)
    }

    @Test func lineBreaksInASpokenTitleBecomeOneSpace() {
        #expect(MeetingHeadsUpText.spokenTitle(of: "Design\n\n review\u{2028}sync") == "Design review sync")
    }

    struct UntitledCase: CustomTestStringConvertible, Sendable {
        let title: String?
        let cardTitle: String
        let spokenTitle: String
        var testDescription: String { String(describing: title) }
    }

    static let untitledCases: [UntitledCase] = [
        UntitledCase(title: nil, cardTitle: "A meeting", spokenTitle: "A meeting"),
        UntitledCase(title: "", cardTitle: "A meeting", spokenTitle: "A meeting"),
        UntitledCase(title: "  \n ", cardTitle: "A meeting", spokenTitle: "A meeting"),
        // Nothing to say, but the card shows what is there.
        UntitledCase(title: "\u{202E}", cardTitle: "\\u{202E}", spokenTitle: "A meeting"),
    ]

    @Test(arguments: untitledCases)
    func anEmptyTitleBecomesAMeeting(_ untitledCase: UntitledCase) {
        #expect(MeetingHeadsUpText.cardTitle(of: untitledCase.title) == untitledCase.cardTitle)
        #expect(MeetingHeadsUpText.spokenTitle(of: untitledCase.title) == untitledCase.spokenTitle)
    }

    @Test func capsCutWholeCharactersOnly() {
        // "e" plus a combining acute is one character of two scalars.
        let accentedE = "e\u{0301}"
        let cardTitle = MeetingHeadsUpText.cardTitle(of: String(repeating: accentedE, count: 150))
        #expect(cardTitle == String(repeating: accentedE, count: 100) + "…")

        let spokenTitle = MeetingHeadsUpText.spokenTitle(of: String(repeating: accentedE, count: 50))
        #expect(spokenTitle == String(repeating: accentedE, count: 40))

        // A family emoji is one character of seven scalars, kept whole or not at all.
        let family = "👨‍👩‍👧‍👦"
        let spokenFamilies = MeetingHeadsUpText.spokenTitle(of: String(repeating: family, count: 20))
        #expect(spokenFamilies == String(repeating: family, count: 11))

        let shortTitle = String(repeating: "a", count: 200)
        #expect(MeetingHeadsUpText.cardTitle(of: shortTitle) == shortTitle)
    }

    @Test func onlyTheLocationsFirstLineIsShown() throws {
        let group = try Self.group([Fixtures.meeting(location: "Room 4\nDial-in: 555 0100")])
        #expect(MeetingHeadsUpText.card(for: group, calendar: Self.utcCalendar, locale: Self.britishLocale).meetings[0].location == "Room 4")
        let noLocationGroup = try Self.group([Fixtures.meeting(location: " \n")])
        #expect(MeetingHeadsUpText.card(for: noLocationGroup, calendar: Self.utcCalendar, locale: Self.britishLocale).meetings[0].location == nil)
    }

    // MARK: - Times

    struct ClockCase: CustomTestStringConvertible, Sendable {
        let localeIdentifier: String
        let timeRange: String
        let spokenLine: String
        var testDescription: String { localeIdentifier }
    }

    // 14:30 UTC: a 12-hour locale writes the afternoon, a 24-hour one doesn't.
    static let clockCases: [ClockCase] = [
        ClockCase(localeIdentifier: "en_US", timeRange: "2:30\u{202F}PM – 3:00\u{202F}PM", spokenLine: "“Design review” starts at 2:30\u{202F}PM."),
        ClockCase(localeIdentifier: "en_GB", timeRange: "14:30 – 15:00", spokenLine: "“Design review” starts at 14:30."),
    ]

    @Test(arguments: clockCases)
    func timesFollowTheLocalesClock(_ clockCase: ClockCase) throws {
        let afternoonStart = Fixtures.designReviewStart.addingTimeInterval(Fixtures.minutes(4 * 60))
        let group = try Self.group([Fixtures.meeting(startingAt: afternoonStart)])
        let locale = Locale(identifier: clockCase.localeIdentifier)
        #expect(MeetingHeadsUpText.card(for: group, calendar: Self.utcCalendar, locale: locale).meetings[0].timeRange == clockCase.timeRange)
        #expect(MeetingHeadsUpText.spokenLine(for: group, calendar: Self.utcCalendar, locale: locale) == clockCase.spokenLine)
    }

    @Test func timesAreInTheCalendarsTimeZone() throws {
        var sydneyCalendar = Calendar(identifier: .gregorian)
        sydneyCalendar.timeZone = TimeZone(identifier: "Australia/Sydney")!
        let group = try Self.group([Fixtures.meeting()])
        // 10:30 UTC in January is 21:30 in Sydney (daylight time, UTC+11).
        #expect(MeetingHeadsUpText.spokenLine(for: group, calendar: sydneyCalendar, locale: Self.britishLocale) == "“Design review” starts at 21:30.")
    }
}

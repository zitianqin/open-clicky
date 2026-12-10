import Foundation
import Testing
@testable import OpenClickyCore

// The pure parts of Settings › Routines: the morning briefing template, a schedule in
// words, and the editor's draft validation.
struct RoutineSettingsTests {
    private func calendar(timeZoneIdentifier: String) throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: timeZoneIdentifier))
        return calendar
    }

    private func timeOfDay(_ hour: Int, _ minute: Int) throws -> RoutineTimeOfDay {
        try #require(RoutineTimeOfDay(hour: hour, minute: minute))
    }

    // MARK: Template

    // Added off, weekdays at 8:00, searching without asking, with no limit: it never runs
    // until the user switches it on, and isn't held for a chat routine's Turn on review.
    @Test func theMorningBriefingIsAddedSwitchedOff() async throws {
        let storeFolderURL = FileManager.default.temporaryDirectory.appending(path: "openclicky-routine-template-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: storeFolderURL) }
        let store = RoutineStore(rootDirectoryURL: storeFolderURL)
        try await store.loadRoutinesFromDisk()

        let creationDate = Date(timeIntervalSince1970: 1_800_000_000)
        let createdRoutine = try #require(try await store.apply(RoutineTemplate.morningBriefing.creationChange, at: creationDate))

        #expect(createdRoutine.activation == .paused(reason: .byUser))
        #expect(createdRoutine.schedule == .weekdays(at: try timeOfDay(8, 0)))
        #expect(createdRoutine.autonomyLevel == .searchWithoutAsking)
        #expect(createdRoutine.spendLimitPerTurnUSD == nil)
        #expect(createdRoutine.title == RoutineTemplate.morningBriefing.title)
        #expect(createdRoutine.brief == RoutineTemplate.morningBriefing.brief)
    }

    // The template's brief must run without the user's edits: no directive tag a recall
    // block would strip, and a placeholder city the brief says to skip.
    @Test func theMorningBriefingBriefHasNoDirectiveTags() {
        let brief = RoutineTemplate.morningBriefing.brief
        #expect(JobRecallBlock.removingDirectiveTags(from: brief) == brief)
        #expect(!brief.contains("["))
    }

    // MARK: Schedule in words

    @Test func schedulesReadInTheUsersLocale() throws {
        let sydneyCalendar = try calendar(timeZoneIdentifier: "Australia/Sydney")
        let unitedStatesLocale = Locale(identifier: "en_US")
        let britishLocale = Locale(identifier: "en_GB")

        #expect(RoutineSchedule.weekdays(at: try timeOfDay(8, 0)).displayText(calendar: sydneyCalendar, locale: unitedStatesLocale) == "Weekdays at 8:00\u{202F}AM")
        #expect(RoutineSchedule.weekdays(at: try timeOfDay(8, 0)).displayText(calendar: sydneyCalendar, locale: britishLocale) == "Weekdays at 8:00")
        #expect(RoutineSchedule.daily(at: try timeOfDay(17, 30)).displayText(calendar: sydneyCalendar, locale: britishLocale) == "Every day at 17:30")
        #expect(RoutineSchedule.everyHours(try #require(RoutineHourInterval(hours: 1))).displayText(calendar: sydneyCalendar, locale: britishLocale) == "Every hour")
        #expect(RoutineSchedule.everyHours(try #require(RoutineHourInterval(hours: 3))).displayText(calendar: sydneyCalendar, locale: britishLocale) == "Every 3 hours")
    }

    // A time that doesn't exist on the day the clocks go forward still reads as itself:
    // it's shown on a day with every time of day, whatever today is.
    @Test func aTimeInADaylightSavingGapReadsAsItself() throws {
        let newYorkCalendar = try calendar(timeZoneIdentifier: "America/New_York")
        #expect(RoutineSchedule.daily(at: try timeOfDay(2, 30)).displayText(calendar: newYorkCalendar, locale: Locale(identifier: "en_GB")) == "Every day at 2:30")
    }

    // The editor's time picker round-trips through a date.
    @Test func timeOfDayRoundTripsThroughThePickersDate() throws {
        let tokyoCalendar = try calendar(timeZoneIdentifier: "Asia/Tokyo")
        let originalTimeOfDay = try timeOfDay(23, 59)
        let pickerDate = try #require(originalTimeOfDay.dateOnDayWithEveryTimeOfDay(calendar: tokyoCalendar))
        #expect(RoutineTimeOfDay(hourAndMinuteOf: pickerDate, calendar: tokyoCalendar) == originalTimeOfDay)
    }

    // MARK: Editor draft

    private func filledDraft(spendLimitText: String = "") -> RoutineDraft {
        var draft = RoutineDraft.newRoutine
        draft.title = "  Inbox digest "
        draft.brief = "\nSummarise today's tech news.\n"
        draft.spendLimitText = spendLimitText
        return draft
    }

    @Test func aNewRoutineRunsWithNoWebUntilChosen() {
        #expect(RoutineDraft.newRoutine.autonomyLevel == .denyAndCarryOn)
        #expect(Set(JobAutonomyLevel.levelsForRoutines) == Set(JobAutonomyLevel.allCases))
        #expect(JobAutonomyLevel.levelsForRoutines.count == JobAutonomyLevel.allCases.count)
    }

    @Test func aValidDraftIsTrimmedAndCreatedEnabled() throws {
        let validatedDraft = try filledDraft().validated(locale: Locale(identifier: "en_US")).get()
        #expect(validatedDraft.title == "Inbox digest")
        #expect(validatedDraft.brief == "Summarise today's tech news.")
        #expect(validatedDraft.spendLimitPerTurnUSD == nil)
        guard case .create(_, _, _, _, _, let activation) = validatedDraft.creationChange else {
            Issue.record("Expected a create change")
            return
        }
        #expect(activation == .enabled)
    }

    @Test func emptyTitleOrBriefIsRefused() {
        var draftWithoutTitle = filledDraft()
        draftWithoutTitle.title = " \n "
        #expect(draftWithoutTitle.validated(locale: Locale(identifier: "en_US")) == .failure(.titleMissing))

        var draftWithoutBrief = filledDraft()
        draftWithoutBrief.brief = "\t"
        #expect(draftWithoutBrief.validated(locale: Locale(identifier: "en_US")) == .failure(.briefMissing))
    }

    @Test func theSpendLimitIsReadInTheUsersLocale() throws {
        let unitedStatesDraft = try filledDraft(spendLimitText: "2.50").validated(locale: Locale(identifier: "en_US")).get()
        #expect(unitedStatesDraft.spendLimitPerTurnUSD?.maximumUSD == Decimal(string: "2.5"))

        let germanDraft = try filledDraft(spendLimitText: "2,50").validated(locale: Locale(identifier: "de_DE")).get()
        #expect(germanDraft.spendLimitPerTurnUSD?.maximumUSD == Decimal(string: "2.5"))
    }

    @Test func aSpendLimitThatIsntAPositiveNumberIsRefused() {
        let unitedStatesLocale = Locale(identifier: "en_US")
        #expect(filledDraft(spendLimitText: "two").validated(locale: unitedStatesLocale) == .failure(.spendLimitUnreadable))
        #expect(filledDraft(spendLimitText: "2.5 dollars").validated(locale: unitedStatesLocale) == .failure(.spendLimitUnreadable))
        #expect(filledDraft(spendLimitText: "2.5x").validated(locale: unitedStatesLocale) == .failure(.spendLimitUnreadable))
        #expect(filledDraft(spendLimitText: "0").validated(locale: unitedStatesLocale) == .failure(.spendLimitNotMoreThanZero))
        #expect(filledDraft(spendLimitText: "-1").validated(locale: unitedStatesLocale) == .failure(.spendLimitNotMoreThanZero))
    }

    // Editing shows the routine as saved, and saving it unchanged gives back the same
    // definition, the spend limit included, in a locale with a decimal comma.
    @Test func editingARoutineRoundTripsItsDefinition() throws {
        let germanLocale = Locale(identifier: "de_DE")
        let maximumUSD = try #require(Decimal(string: "1250.75"))
        let spendLimit = try #require(JobSpendLimit(maximumUSD: maximumUSD))
        let routineRecord = RoutineRecord(
            id: RoutineID(uuid: UUID()),
            title: "Hourly check",
            brief: "Look for new releases.",
            schedule: .everyHours(try #require(RoutineHourInterval(hours: 4))),
            autonomyLevel: .searchWithoutAsking,
            spendLimitPerTurnUSD: spendLimit,
            activation: .enabled,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let draft = RoutineDraft(editing: routineRecord, locale: germanLocale)
        #expect(draft.repeatKind == .everyHours)
        #expect(draft.spendLimitText == "1250,75")

        let validatedDraft = try draft.validated(locale: germanLocale).get()
        #expect(validatedDraft.editChange(of: routineRecord.id) == .edit(
            routineRecord.id,
            title: routineRecord.title,
            brief: routineRecord.brief,
            schedule: routineRecord.schedule,
            autonomyLevel: routineRecord.autonomyLevel,
            spendLimitPerTurnUSD: routineRecord.spendLimitPerTurnUSD
        ))
    }

    // Switching Repeat back and forth keeps the time and the hours.
    @Test func switchingRepeatKeepsTheOtherFields() throws {
        var draft = RoutineDraft.newRoutine
        draft.timeOfDay = try timeOfDay(6, 15)
        draft.repeatKind = .everyHours
        #expect(draft.schedule == .everyHours(RoutineDraft.defaultHourInterval))
        draft.repeatKind = .weekdays
        #expect(draft.schedule == .weekdays(at: try timeOfDay(6, 15)))
    }
}

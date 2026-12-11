import Foundation
import Testing
@testable import OpenClickyCore

// A meeting heads-up in the announcement queue, fed the way the app feeds it: the
// meetings on the scheduler's cards after every change, then the heads-ups a plan gave.
// A heads-up waits only while every meeting it names is on a card and hasn't started,
// and waits while nobody is there; the user's own jobs still play past it.
struct MeetingHeadsUpAnnouncementTests {
    private typealias Fixtures = MeetingTestFixtures
    private static let start = Fixtures.designReviewStart
    private static let headsUpMoment = start.addingTimeInterval(-Fixtures.minutes(5))
    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private static let britishLocale = Locale(identifier: "en_GB")
    private static let usersJobDone = JobAnnouncement(kind: .done, jobID: JobID(uuid: UUID()), spokenLine: "“Trip plan” is done.")
    private static let budget = Fixtures.meeting("Budget", identifier: "budget@example.com")

    // What `MeetingHeadsUpScheduler` and `CompanionManager` do with a plan's effects: the
    // cards are published first, then the heads-ups are handed over.
    private static func deliver(
        _ effects: [MeetingHeadsUpSchedulerState.Effect],
        from schedulerState: MeetingHeadsUpSchedulerState,
        to announcementQueue: inout JobAnnouncementQueue
    ) {
        publishCards(of: schedulerState, to: &announcementQueue)
        for effect in effects {
            guard case .giveHeadsUps(let groups) = effect else { continue }
            for group in groups {
                announcementQueue.apply(.meetingHeadsUpGiven(JobAnnouncement.forMeetingHeadsUp(group, calendar: utcCalendar, locale: britishLocale)))
            }
        }
    }

    private static func publishCards(of schedulerState: MeetingHeadsUpSchedulerState, to announcementQueue: inout JobAnnouncementQueue) {
        announcementQueue.apply(.forShownMeetingCards(schedulerState.cards))
    }

    private static func activeState() -> MeetingHeadsUpSchedulerState {
        var schedulerState = MeetingHeadsUpSchedulerState()
        _ = schedulerState.handle(.accessChanged(isFullAccess: true))
        _ = schedulerState.handle(.switchChanged(isOn: true))
        return schedulerState
    }

    // An active scheduler that has just announced `meetings` at the heads-up moment, with
    // the user's own job's news queued behind them.
    private static func announced(_ meetings: [UpcomingMeetingCandidate] = [Fixtures.meeting()]) -> (MeetingHeadsUpSchedulerState, JobAnnouncementQueue) {
        var schedulerState = activeState()
        var announcementQueue = JobAnnouncementQueue()
        let effects = schedulerState.planFinished(.fetched(meetings), leadTime: .fiveMinutes, at: headsUpMoment)
        deliver(effects, from: schedulerState, to: &announcementQueue)
        announcementQueue.add(usersJobDone)
        return (schedulerState, announcementQueue)
    }

    // A calendar change while the heads-ups wait: the next fetch finds `meetings`.
    private static func refetch(
        _ meetings: [UpcomingMeetingCandidate],
        into schedulerState: inout MeetingHeadsUpSchedulerState,
        announcementQueue: inout JobAnnouncementQueue
    ) {
        _ = schedulerState.handle(.calendarChanged)
        let effects = schedulerState.planFinished(.fetched(meetings), leadTime: .fiveMinutes, at: headsUpMoment.addingTimeInterval(60))
        deliver(effects, from: schedulerState, to: &announcementQueue)
    }

    // Every way a card goes before its line was said.
    enum CardRemovalCause: CaseIterable, CustomTestStringConvertible, Sendable {
        case dismissed
        case meetingStarted
        case meetingCancelled
        case accessLost
        case switchTurnedOff

        var testDescription: String { String(describing: self) }

        func happen(to schedulerState: inout MeetingHeadsUpSchedulerState) -> [MeetingHeadsUpSchedulerState.Effect] {
            switch self {
            case .dismissed:
                let cardID = schedulerState.cards[0].id
                schedulerState.dismissCard(withID: cardID)
                return []
            case .meetingStarted:
                _ = schedulerState.handle(.deadlineReached)
                return schedulerState.planFinished(.fetched([Fixtures.meeting()]), leadTime: .fiveMinutes, at: start)
            case .meetingCancelled:
                _ = schedulerState.handle(.calendarChanged)
                return schedulerState.planFinished(.fetched([Fixtures.meeting(isCancelled: true)]), leadTime: .fiveMinutes, at: headsUpMoment.addingTimeInterval(60))
            case .accessLost:
                return schedulerState.handle(.accessChanged(isFullAccess: false))
            case .switchTurnedOff:
                return schedulerState.handle(.switchChanged(isOn: false))
            }
        }
    }

    // Taken before the start, so only the card's going can withdraw it.
    @Test(arguments: CardRemovalCause.allCases)
    func aWaitingHeadsUpGoesWithItsCard(_ cardRemovalCause: CardRemovalCause) throws {
        var (schedulerState, announcementQueue) = Self.announced()
        let heardHeadsUp = try #require(announcementQueue.waitingAnnouncements.first)
        #expect(heardHeadsUp.kind == .meetingStartingSoon)
        #expect(announcementQueue.waitingAnnouncements == [heardHeadsUp, Self.usersJobDone])

        Self.deliver(cardRemovalCause.happen(to: &schedulerState), from: schedulerState, to: &announcementQueue)

        #expect(schedulerState.cards.isEmpty)
        #expect(announcementQueue.waitingAnnouncements == [Self.usersJobDone])
        #expect(announcementQueue.takeNext(at: Self.headsUpMoment) == Self.usersJobDone)
    }

    // The card goes while the heads-up's sound plays: no line.
    @Test(arguments: CardRemovalCause.allCases)
    func aHeadsUpWhoseCardGoesDuringItsSoundSaysNothing(_ cardRemovalCause: CardRemovalCause) {
        var (schedulerState, announcementQueue) = Self.announced()
        #expect(announcementQueue.takeNext(at: Self.headsUpMoment)?.kind == .meetingStartingSoon)

        Self.deliver(cardRemovalCause.happen(to: &schedulerState), from: schedulerState, to: &announcementQueue)

        #expect(announcementQueue.finishPlaying(at: Self.headsUpMoment) == nil)
        #expect(announcementQueue.takeNext(at: Self.headsUpMoment) == Self.usersJobDone)
    }

    // The app hands the heads-up over after publishing the cards, on a later main-queue
    // turn; a Dismiss in between leaves it nothing to be about.
    @Test func aHeadsUpForACardAlreadyGoneIsDropped() throws {
        var schedulerState = Self.activeState()
        var announcementQueue = JobAnnouncementQueue()
        let effects = schedulerState.planFinished(.fetched([Fixtures.meeting()]), leadTime: .fiveMinutes, at: Self.headsUpMoment)
        Self.publishCards(of: schedulerState, to: &announcementQueue)
        schedulerState.dismissCard(withID: try #require(schedulerState.cards.first).id)
        Self.publishCards(of: schedulerState, to: &announcementQueue)

        Self.deliver(effects, from: schedulerState, to: &announcementQueue)

        #expect(announcementQueue.isEmpty)
    }

    // After a sleep the cards only change once the wake's fetch is back, so a held line
    // could otherwise be said after its meeting started. Regression test.
    @Test func aHeadsUpIsDroppedOnceItsMeetingStartsEvenWithItsCardStillShown() throws {
        var (schedulerState, announcementQueue) = Self.announced()
        let afterTheStart = Self.start.addingTimeInterval(60)
        _ = schedulerState.handle(.systemWillSleep)
        // The wake after the start, before its fetch is back: the card is still shown.
        #expect(schedulerState.cards.count == 1)

        #expect(announcementQueue.takeNext(at: afterTheStart, isUserAway: true) == Self.usersJobDone)
        _ = announcementQueue.finishPlaying(at: afterTheStart)
        #expect(announcementQueue.takeNext(at: afterTheStart) == nil)

        // Its sound began before the start and ended after it: no line either.
        var (_, otherQueue) = Self.announced()
        #expect(otherQueue.takeNext(at: Self.headsUpMoment)?.kind == .meetingStartingSoon)
        #expect(otherQueue.finishPlaying(at: Self.start) == nil)
    }

    // Two meetings at 10:30 announced together, then one declined while the line is
    // held: the card stays for the other, but the line names the declined one, so it goes.
    @Test func aHeadsUpGoesWhenAnyMeetingItNamesLeavesTheCard() {
        var (schedulerState, announcementQueue) = Self.announced([Fixtures.meeting(), Self.budget])
        #expect(announcementQueue.waitingAnnouncements.first?.spokenLine == "“Budget” and 1 other meeting start at 10:30.")

        Self.refetch([Fixtures.meeting(), Fixtures.meeting("Budget", identifier: "budget@example.com", isDeclinedByUser: true)], into: &schedulerState, announcementQueue: &announcementQueue)

        #expect(schedulerState.cards.count == 1)
        #expect(announcementQueue.waitingAnnouncements == [Self.usersJobDone])
    }

    // A meeting added later to a minute already announced gets its own line; declining it
    // withdraws only that line, and the first one, still waiting, stays.
    @Test func aMeetingAddedToAnAnnouncedMinuteHasItsOwnLine() {
        var (schedulerState, announcementQueue) = Self.announced()
        Self.refetch([Fixtures.meeting(), Self.budget], into: &schedulerState, announcementQueue: &announcementQueue)
        #expect(announcementQueue.waitingAnnouncements.compactMap(\.spokenLine) == [
            "“Design review” starts at 10:30.",
            "“Trip plan” is done.",
            "“Budget” starts at 10:30.",
        ])

        Self.refetch([Fixtures.meeting(), Fixtures.meeting("Budget", identifier: "budget@example.com", isDeclinedByUser: true)], into: &schedulerState, announcementQueue: &announcementQueue)

        #expect(announcementQueue.waitingAnnouncements.compactMap(\.spokenLine) == [
            "“Design review” starts at 10:30.",
            "“Trip plan” is done.",
        ])
    }

    // The calendar made this news, not the user: it waits while the displays sleep, and the
    // user's own job plays past it.
    @Test func whileNobodyIsThereTheHeadsUpWaitsAndTheUsersJobsStillPlay() {
        var (_, announcementQueue) = Self.announced()
        let heardHeadsUp = announcementQueue.waitingAnnouncements[0]
        #expect(heardHeadsUp.isHeldWhileUserIsAway)
        #expect(!Self.usersJobDone.isHeldWhileUserIsAway)

        #expect(announcementQueue.takeNext(at: Self.headsUpMoment, isUserAway: true) == Self.usersJobDone)
        _ = announcementQueue.finishPlaying(at: Self.headsUpMoment)
        #expect(announcementQueue.takeNext(at: Self.headsUpMoment, isUserAway: true) == nil)
        #expect(announcementQueue.takeNext(at: Self.headsUpMoment) == heardHeadsUp)
    }

    // The line for while another app may hear carries neither the title nor the location,
    // and never falls back to the titled line.
    @Test func theLineForACallHasNoTitleOrLocation() throws {
        let designReview = Fixtures.meeting("Design review", location: "Room 4, example.com HQ")
        let group = try #require(MeetingHeadsUpGroup.groups(of: [designReview]).first)
        let headsUp = JobAnnouncement.forMeetingHeadsUp(group, calendar: Self.utcCalendar, locale: Self.britishLocale)

        #expect(headsUp.spokenLine == "“Design review” starts at 10:30.")
        let lineForACall = try #require(headsUp.lineWhileAnotherAppMayHear)
        #expect(lineForACall == "A meeting starts at 10:30.")
        #expect(!lineForACall.contains("Design review"))
        #expect(!lineForACall.contains("Room 4"))
        #expect(headsUp.meetingStartDate == Self.start)

        for missingLine in [nil, "", "  "] {
            let headsUpWithoutItsLine = JobAnnouncement(
                kind: .meetingStartingSoon,
                subject: headsUp.subject,
                spokenLine: headsUp.spokenLine,
                lineWithoutDetails: missingLine,
                isHeldWhileUserIsAway: true
            )
            #expect(headsUpWithoutItsLine.lineWhileAnotherAppMayHear == "A meeting starts soon.")
        }
        // A job's line names only the user's own job: the same line.
        #expect(Self.usersJobDone.lineWhileAnotherAppMayHear == "“Trip plan” is done.")
    }
}

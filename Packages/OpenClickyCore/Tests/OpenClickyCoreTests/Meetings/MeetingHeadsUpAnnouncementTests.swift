import Foundation
import Testing
@testable import OpenClickyCore

// A meeting heads-up in the announcement queue, fed the way the app feeds it: the
// scheduler's cards after every change, then the heads-ups a plan gave. A heads-up waits
// only while its card is shown, and waits while nobody is there; the user's own jobs
// still play past it.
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
        announcementQueue.apply(.meetingCardsChanged(shownCardIDs: Set(schedulerState.cards.map(\.id))))
    }

    // An active scheduler that has just announced the design review, with the user's own
    // job's news queued behind it.
    private static func designReviewAnnounced() -> (MeetingHeadsUpSchedulerState, JobAnnouncementQueue) {
        var schedulerState = MeetingHeadsUpSchedulerState()
        _ = schedulerState.handle(.accessChanged(isFullAccess: true))
        _ = schedulerState.handle(.switchChanged(isOn: true))
        var announcementQueue = JobAnnouncementQueue()
        let effects = schedulerState.planFinished(.fetched([Fixtures.meeting()]), leadTime: .fiveMinutes, at: headsUpMoment)
        deliver(effects, from: schedulerState, to: &announcementQueue)
        announcementQueue.add(usersJobDone)
        return (schedulerState, announcementQueue)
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

    @Test(arguments: CardRemovalCause.allCases)
    func aWaitingHeadsUpGoesWithItsCard(_ cardRemovalCause: CardRemovalCause) throws {
        var (schedulerState, announcementQueue) = Self.designReviewAnnounced()
        let heardHeadsUp = try #require(announcementQueue.waitingAnnouncements.first)
        #expect(heardHeadsUp.kind == .meetingStartingSoon)
        #expect(announcementQueue.waitingAnnouncements == [heardHeadsUp, Self.usersJobDone])

        let effects = cardRemovalCause.happen(to: &schedulerState)
        Self.deliver(effects, from: schedulerState, to: &announcementQueue)

        #expect(schedulerState.cards.isEmpty)
        #expect(announcementQueue.waitingAnnouncements == [Self.usersJobDone])
        #expect(announcementQueue.takeNext() == Self.usersJobDone)
    }

    // Dismissed while its sound plays: no line.
    @Test(arguments: CardRemovalCause.allCases)
    func aHeadsUpWhoseCardGoesDuringItsSoundSaysNothing(_ cardRemovalCause: CardRemovalCause) {
        var (schedulerState, announcementQueue) = Self.designReviewAnnounced()
        #expect(announcementQueue.takeNext()?.kind == .meetingStartingSoon)

        Self.deliver(cardRemovalCause.happen(to: &schedulerState), from: schedulerState, to: &announcementQueue)

        #expect(announcementQueue.finishPlaying() == nil)
        #expect(announcementQueue.takeNext() == Self.usersJobDone)
    }

    // The app hands the heads-up over after publishing the cards, on a later main-queue
    // turn; a Dismiss in between leaves it nothing to be about.
    @Test func aHeadsUpForACardAlreadyGoneIsDropped() throws {
        var schedulerState = MeetingHeadsUpSchedulerState()
        _ = schedulerState.handle(.accessChanged(isFullAccess: true))
        _ = schedulerState.handle(.switchChanged(isOn: true))
        var announcementQueue = JobAnnouncementQueue()
        let effects = schedulerState.planFinished(.fetched([Fixtures.meeting()]), leadTime: .fiveMinutes, at: Self.headsUpMoment)
        Self.publishCards(of: schedulerState, to: &announcementQueue)
        schedulerState.dismissCard(withID: try #require(schedulerState.cards.first).id)
        Self.publishCards(of: schedulerState, to: &announcementQueue)

        Self.deliver(effects, from: schedulerState, to: &announcementQueue)

        #expect(announcementQueue.isEmpty)
    }

    // A meeting added later to a minute already announced gets its own line; the first
    // one, still waiting, names a different meeting and stays.
    @Test func twoHeadsUpsForOneMinuteAreBothSaid() {
        var (schedulerState, announcementQueue) = Self.designReviewAnnounced()
        let budget = Fixtures.meeting("Budget", identifier: "budget@example.com")
        _ = schedulerState.handle(.calendarChanged)
        let effects = schedulerState.planFinished(.fetched([Fixtures.meeting(), budget]), leadTime: .fiveMinutes, at: Self.headsUpMoment.addingTimeInterval(60))
        Self.deliver(effects, from: schedulerState, to: &announcementQueue)

        #expect(announcementQueue.waitingAnnouncements.compactMap(\.spokenLine) == [
            "“Design review” starts at 10:30.",
            "“Trip plan” is done.",
            "“Budget” starts at 10:30.",
        ])
    }

    // The calendar made this news, not the user: it waits while the displays sleep, and the
    // user's own job plays past it.
    @Test func whileNobodyIsThereTheHeadsUpWaitsAndTheUsersJobsStillPlay() {
        var (_, announcementQueue) = Self.designReviewAnnounced()
        let heardHeadsUp = announcementQueue.waitingAnnouncements[0]
        #expect(heardHeadsUp.isHeldWhileUserIsAway)
        #expect(!Self.usersJobDone.isHeldWhileUserIsAway)

        #expect(announcementQueue.takeNext(isUserAway: true) == Self.usersJobDone)
        _ = announcementQueue.finishPlaying()
        #expect(announcementQueue.takeNext(isUserAway: true) == nil)
        #expect(announcementQueue.takeNext() == heardHeadsUp)
    }

    // The line for a call carries neither the title nor the location.
    @Test func theLineForACallHasNoTitleOrLocation() throws {
        let designReview = Fixtures.meeting("Design review", location: "Room 4, example.com HQ")
        let group = try #require(MeetingHeadsUpGroup.groups(of: [designReview]).first)
        let headsUp = JobAnnouncement.forMeetingHeadsUp(group, calendar: Self.utcCalendar, locale: Self.britishLocale)

        #expect(headsUp.spokenLine == "“Design review” starts at 10:30.")
        let lineWithoutDetails = try #require(headsUp.lineWithoutDetails)
        #expect(lineWithoutDetails == "A meeting starts at 10:30.")
        #expect(!lineWithoutDetails.contains("Design review"))
        #expect(!lineWithoutDetails.contains("Room 4"))
        #expect(headsUp.subject == .upcomingMeeting(group.id))
    }
}

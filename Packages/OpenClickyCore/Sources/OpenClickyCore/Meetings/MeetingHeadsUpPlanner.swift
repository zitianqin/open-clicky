import Foundation

// How long before a meeting's start its heads-up comes: a fixed menu (plan D2), since a
// free-form field would invite 0 or 600 minutes. Saved as the number of minutes.
public enum MeetingHeadsUpLeadTime: Int, CaseIterable, Sendable {
    case oneMinute = 1
    case twoMinutes = 2
    case fiveMinutes = 5
    case tenMinutes = 10
    case fifteenMinutes = 15

    // Enough to finish a sentence and find the meeting's window, short enough that the
    // heads-up still feels like "now".
    public static let defaultLeadTime = MeetingHeadsUpLeadTime.fiveMinutes

    private static let secondsInMinute: TimeInterval = 60

    // The saved number of minutes, or the default when nothing is saved or the value isn't
    // on the menu (a hand-edited or newer value): a heads-up at an unchosen time beats
    // none. The caller logs when `rawValue` differs from what was saved.
    public init(savedMinutes: Int?) {
        self = savedMinutes.flatMap(MeetingHeadsUpLeadTime.init(rawValue:)) ?? Self.defaultLeadTime
    }

    public var duration: TimeInterval { TimeInterval(rawValue) * Self.secondsInMinute }

    // The menu item: "1 minute", "5 minutes".
    public var displayText: String { rawValue == 1 ? "1 minute" : "\(rawValue) minutes" }
}

// What one plan found: what to say now, what to show, what to remember and when to plan
// again.
public struct MeetingHeadsUpPlan: Hashable, Sendable {
    // Each group holds only its meetings not announced before, so a meeting added to an
    // already announced minute is announced alone. Soonest first.
    public let headsUpsToGiveNow: [MeetingHeadsUpGroup]
    // Every group that has been announced and hasn't started, with all its qualifying
    // meetings, soonest first. A card goes at its start (with no Join, a card for a meeting
    // under way offers nothing) and when its meetings stop qualifying (cancelled, declined).
    public let cardsToShow: [MeetingHeadsUpGroup]
    // Add these to the in-memory set of announced occurrences before the next plan.
    public let occurrencesToMark: Set<UpcomingMeetingOccurrence>
    // Always after `now`, so the timer armed to it can't fire in a loop.
    public let nextDeadline: Date
}

// The pure planner behind the meeting heads-up scheduler: from the candidates fetched for
// `fetchWindow(at:)`, the occurrences already announced (memory only, so a relaunch inside
// a lead window announces once more; accepted, Revision 1 item 3), now, the lead time and
// whether the Mac is asleep, it decides what the scheduler does. It never loops or waits.
//
// The one rule (Revision 1 item 4): an occurrence not yet announced gets its heads-up when
// now is in [start − lead time, start). That one rule covers the heads-up on time, and late
// ones after a launch or a wake, for a meeting moved earlier or created inside its window,
// for the switch turned on and for a longer lead time. A meeting that has started gets
// nothing: the user is in it or has missed it.
public enum MeetingHeadsUpPlanner {
    // How far ahead the scheduler fetches: a day covers tomorrow morning's first meeting
    // from tonight, while the fetch stays one small EventKit query.
    public static let fetchLookahead: TimeInterval = 24 * 60 * 60

    // The window to fetch candidates for when planning at `now`.
    public static func fetchWindow(at now: Date) -> DateInterval {
        DateInterval(start: now, duration: fetchLookahead)
    }

    // While `isSystemAsleep` (between `willSleep` and `didWake`, including a dark wake)
    // nothing is announced or marked: the wake plans again, and a heads-up still due is
    // given late then.
    public static func plan(
        candidates: [UpcomingMeetingCandidate],
        occurrencesAlreadyAnnounced: Set<UpcomingMeetingOccurrence>,
        now: Date,
        leadTime: MeetingHeadsUpLeadTime,
        isSystemAsleep: Bool
    ) -> MeetingHeadsUpPlan {
        let meetingsNotYetStarted = candidates.filter { candidate in
            MeetingHeadsUpEligibility.qualifies(candidate) && candidate.startDate > now
        }

        var headsUpsToGiveNow: [MeetingHeadsUpGroup] = []
        var cardsToShow: [MeetingHeadsUpGroup] = []
        var occurrencesToMark: Set<UpcomingMeetingOccurrence> = []
        // A new fetch before the lead window of a meeting just past the fetched window
        // opens, so it isn't missed. Always after now: the longest lead time is far shorter
        // than the lookahead.
        let fetchHorizon = now.addingTimeInterval(fetchLookahead - leadTime.duration)
        var possibleDeadlines = [fetchHorizon]

        for group in MeetingHeadsUpGroup.groups(of: meetingsNotYetStarted) {
            let headsUpMoment = group.startDate.addingTimeInterval(-leadTime.duration)
            let meetingsNotYetAnnounced = group.keepingOnly { !occurrencesAlreadyAnnounced.contains($0.occurrence) }
            if let meetingsNotYetAnnounced {
                if now < headsUpMoment {
                    possibleDeadlines.append(headsUpMoment)
                } else if !isSystemAsleep {
                    headsUpsToGiveNow.append(meetingsNotYetAnnounced)
                    occurrencesToMark.formUnion(meetingsNotYetAnnounced.meetings.map(\.occurrence))
                }
            }
            // A group with any meeting announced has a card listing every meeting of its
            // minute; the rest are announced alone as their moment comes.
            let hasAnnouncedMeeting = group.meetings.contains { meeting in
                occurrencesAlreadyAnnounced.contains(meeting.occurrence) || occurrencesToMark.contains(meeting.occurrence)
            }
            if hasAnnouncedMeeting {
                cardsToShow.append(group)
                possibleDeadlines.append(group.startDate)
            }
        }

        // Every date gathered is after now: heads-up moments are only gathered while ahead,
        // starts are filtered above and the horizon is a lookahead away.
        let nextDeadline = possibleDeadlines.min() ?? fetchHorizon
        return MeetingHeadsUpPlan(
            headsUpsToGiveNow: headsUpsToGiveNow,
            cardsToShow: cardsToShow,
            occurrencesToMark: occurrencesToMark,
            nextDeadline: nextDeadline
        )
    }
}

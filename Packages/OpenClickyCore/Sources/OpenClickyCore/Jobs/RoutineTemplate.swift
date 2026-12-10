import Foundation

// A ready-made routine the Routines tab offers to add. Adding one creates it switched off
// (`creationChange`), so it never runs until the user has read it, filled in what is
// theirs to fill in (`Edit`), and switched it on.
//
// Off is `.paused(.byUser)`, not `.awaitingConfirmation`: awaiting Turn on is for a
// routine the chat agent created, which a page it read could have asked for, so its row
// shows the user's words and the whole brief for review and Run now stays disabled. A
// template comes from OpenClicky itself and is added by the user's own click in Settings,
// so it is simply a routine that is off: the same switch as any paused routine turns it
// on, and Run now works, so the user can try it before scheduling it.
public struct RoutineTemplate: Hashable, Sendable {
    public let title: String
    public let brief: String
    public let schedule: RoutineSchedule
    public let autonomyLevel: JobAutonomyLevel

    // The change that adds the template's routine, switched off. No spend limit: what a
    // run costs depends on the model and topics the user picks, so they set one in Edit.
    public var creationChange: RoutineChange {
        .create(title: title, brief: brief, schedule: schedule, autonomyLevel: autonomyLevel, spendLimitPerTurnUSD: nil, activation: .paused(reason: .byUser))
    }

    // A short briefing each weekday morning: the day's main news on a few topics and the
    // local weather. It searches without asking, since it runs unattended (asking would
    // leave it waiting) and without the web it has nothing to report; it can't open pages.
    // Weekdays at 8:00, when a working day usually starts. The topics and city are
    // placeholders in the brief: a run with no city skips the weather rather than guess.
    public static let morningBriefing = RoutineTemplate(
        title: "Morning briefing",
        brief: """
            Put together my morning briefing.

            News: search the web for today's most important stories on these topics: world news, technology. Pick three to five, and give each one or two sentences on what happened and where it was reported.

            Weather: search for today's forecast for this city: (none yet). If no city is given, leave the weather out.

            Keep it short enough to read in two minutes.
            """,
        schedule: .weekdays(at: RoutineTimeOfDay.morningBriefingTime),
        autonomyLevel: .searchWithoutAsking
    )
}

extension RoutineTimeOfDay {
    // 8:00, when a working day usually starts: the morning briefing's time and a new
    // routine's until the user picks one.
    static let morningBriefingTime = RoutineTimeOfDay(uncheckedHour: 8, minute: 0)

    // For constants only, whose values are known to be valid.
    private init(uncheckedHour hour: Int, minute: Int) {
        guard let timeOfDay = RoutineTimeOfDay(hour: hour, minute: minute) else {
            preconditionFailure("\(hour):\(minute) isn't a time of day")
        }
        self = timeOfDay
    }
}

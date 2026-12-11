import Foundation

// What OpenClicky tells the user when a background job moves on by itself, a routine
// pauses itself after failed runs, or a meeting is about to start: a short sound, then one
// spoken line. Decided here from the record before and after a change (or the meeting
// group a heads-up is for), so the rules are tested without audio; the app's
// `JobAnnouncer` plays them.
//
// Only live changes announce. The records loaded at launch and launch recovery's own
// changes (a job that was working marked interrupted, one being cancelled marked
// cancelled) are history the user already lived through, so the caller says whether
// launch recovery is over and nothing is announced before then.
public struct JobAnnouncement: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        // A turn began: the job's agent accepted it (starting → running). A resumed job
        // or a follow-up starts a turn too. Every turn starts from the user's own chat
        // request or Resume click, and the chat agent has already said so, so only the
        // sound plays. Never for a routine's run: the schedule started it, not the user,
        // and a sound at 8:00 every morning would be noise; its ending is the news.
        case started
        // The job asked for an approval it doesn't already have on the card.
        case awaitingApproval
        case done
        case failed
        // The user cancelled the job, so only the close sound plays: they know.
        case stoppedByUser
        // A routine's runs kept failing, so the planner paused it
        // (`RoutineRunPlanner.maximumConsecutiveFailedRunsBeforePausing`): it won't run
        // again until the user turns it back on, which they can't know otherwise.
        case routinePausedAfterFailures
        // A meeting heads-up (`MeetingHeadsUpScheduler`): the user's meetings of one start
        // minute begin soon. Gated by its own setting, not the jobs' ones.
        case meetingStartingSoon
    }

    // What an announcement is about: one job, one routine (a pause), or the meeting
    // occurrences a heads-up names (never empty). A heads-up stays true only while every
    // one of them still has a card and hasn't started.
    public enum Subject: Hashable, Sendable {
        case job(JobID)
        case routine(RoutineID)
        case upcomingMeetings(Set<UpcomingMeetingOccurrence>)

        // Short, for the log.
        public var logDescription: String {
            switch self {
            case .job(let jobID):
                return "Job \(jobID.shortID.rawValue)"
            case .routine(let routineID):
                return "Routine \(routineID.shortID.rawValue)"
            case .upcomingMeetings:
                // No time: the log is public, and a meeting's time is the user's.
                return "Meeting heads-up"
            }
        }
    }

    public let kind: Kind
    public let subject: Subject
    // Nil when the kind has no line (`started`, `stoppedByUser`): the user caused it.
    public let spokenLine: String?
    // A meeting heads-up's line with no title or location; nil for every other kind.
    // Read through `lineWhileAnotherAppMayHear`, which never falls back to `spokenLine`.
    public let lineWithoutDetails: String?
    // News nobody asked for just now (a routine or one of its runs: the schedule made it;
    // a meeting heads-up: the calendar did), which waits while nobody is there
    // (`JobAnnouncementQueue.takeNext`). A job the user asked for is never held that way:
    // a display asleep after two idle minutes mustn't silence "waiting for you" for work
    // they just started.
    public let isHeldWhileUserIsAway: Bool

    public init(kind: Kind, subject: Subject, spokenLine: String?, lineWithoutDetails: String? = nil, isHeldWhileUserIsAway: Bool) {
        self.kind = kind
        self.subject = subject
        self.spokenLine = spokenLine
        self.lineWithoutDetails = lineWithoutDetails
        self.isHeldWhileUserIsAway = isHeldWhileUserIsAway
    }

    // A job announcement; `isRoutineRun` when the job is a routine's run.
    public init(kind: Kind, jobID: JobID, spokenLine: String?, isRoutineRun: Bool = false) {
        self.init(kind: kind, subject: .job(jobID), spokenLine: spokenLine, isHeldWhileUserIsAway: isRoutineRun)
    }

    // Said in place of a meeting heads-up's line without details if that is ever missing
    // or empty: generic, so the titled line is never the fallback.
    static let meetingLineWhenDetailsAreMissing = "A meeting starts soon."

    // What may be said, shown or given to VoiceOver while another app may hear it (a
    // call; `MicrophoneUseState.mayAnotherAppHear`). A meeting heads-up's title and
    // location are someone else's text, so it is the line without details, or the fixed
    // generic line if that is missing or empty: never `spokenLine`. Anything else is its
    // `spokenLine`.
    public var lineWhileAnotherAppMayHear: String? {
        guard case .upcomingMeetings = subject else { return spokenLine }
        guard let lineWithoutDetails, !lineWithoutDetails.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Self.meetingLineWhenDetailsAreMissing
        }
        return lineWithoutDetails
    }

    // When the earliest meeting a heads-up names starts: from then on the heads-up is no
    // longer news. Nil for anything but a meeting heads-up.
    public var meetingStartDate: Date? {
        guard case .upcomingMeetings(let namedOccurrences) = subject else { return nil }
        return namedOccurrences.map(\.startDate).min()
    }

    // The heads-up for a group the meeting scheduler just announced (it holds only the
    // meetings not announced before): S1's spoken line, and its line without the title or
    // location for while another app may hear. Pass `Calendar.autoupdatingCurrent` and
    // `Locale.autoupdatingCurrent`, as for the card.
    public static func forMeetingHeadsUp(_ group: MeetingHeadsUpGroup, calendar: Calendar, locale: Locale) -> JobAnnouncement {
        JobAnnouncement(
            kind: .meetingStartingSoon,
            subject: .upcomingMeetings(Set(group.meetings.map(\.occurrence))),
            spokenLine: MeetingHeadsUpText.spokenLine(for: group, calendar: calendar, locale: locale),
            lineWithoutDetails: MeetingHeadsUpText.lineWithoutDetails(for: group, calendar: calendar, locale: locale),
            isHeldWhileUserIsAway: true
        )
    }

    // Whether this announcement reports how a turn ended. An ending stays true until the
    // job ends again, so a queued one outlives news about a later turn starting.
    var reportsTurnEnding: Bool {
        switch kind {
        case .done, .failed, .stoppedByUser:
            return true
        case .started, .awaitingApproval, .routinePausedAfterFailures, .meetingStartingSoon:
            return false
        }
    }

    // The announcement for one record change, or nil when the change isn't news.
    // `previousJobRecord` is the record as the app last had it (nil for a job it hasn't
    // seen yet); `isLaunchRecoveryOver` is false for every change up to launch
    // recovery's end (see the type's comment). A job interrupted by OpenClicky quitting
    // is never announced: OpenClicky is the one going away.
    public static func forTransition(
        from previousJobRecord: JobRecord?,
        to changedJobRecord: JobRecord,
        isLaunchRecoveryOver: Bool
    ) -> JobAnnouncement? {
        guard isLaunchRecoveryOver else { return nil }
        let previousLifecycleState = previousJobRecord?.lifecycleState
        let spokenTitle = JobAnnouncementSpokenTitle(jobTitle: changedJobRecord.title)
        let isRoutineRun = changedJobRecord.routineRun != nil

        switch changedJobRecord.lifecycleState {
        case .running:
            // Only a turn starting; coming back from awaitingApproval (approvals answered) isn't news.
            // A routine's run starts without a sound (see `Kind.started`).
            guard previousLifecycleState == .starting, changedJobRecord.routineRun == nil else { return nil }
            return JobAnnouncement(kind: .started, jobID: changedJobRecord.id, spokenLine: nil, isRoutineRun: isRoutineRun)

        case .awaitingApproval(let pendingApprovalRequests):
            let previouslyPendingRequestIDs: Set<String>
            if case .awaitingApproval(let previouslyPendingApprovalRequests)? = previousLifecycleState {
                previouslyPendingRequestIDs = Set(previouslyPendingApprovalRequests.map(\.requestID))
            } else {
                previouslyPendingRequestIDs = []
            }
            // Answering one of several requests leaves the rest, which were already news.
            guard pendingApprovalRequests.contains(where: { !previouslyPendingRequestIDs.contains($0.requestID) }) else { return nil }
            return JobAnnouncement(kind: .awaitingApproval, jobID: changedJobRecord.id, spokenLine: "\(spokenTitle.atSentenceStart) is waiting for you.", isRoutineRun: isRoutineRun)

        case .finished(let outcome):
            // A finished job still changes (Dismiss, a late usage update); only the
            // change that finished it is news.
            if case .finished? = previousLifecycleState { return nil }
            switch outcome {
            case .completed:
                return JobAnnouncement(
                    kind: .done,
                    jobID: changedJobRecord.id,
                    spokenLine: doneLine(spokenTitle: spokenTitle, finalMessage: changedJobRecord.latestFinalMessage),
                    isRoutineRun: isRoutineRun
                )
            case .failed(let failureReason):
                return JobAnnouncement(
                    kind: .failed,
                    jobID: changedJobRecord.id,
                    spokenLine: "\(spokenTitle.atSentenceStart) stopped: \(spokenShortReason(for: failureReason)).",
                    isRoutineRun: isRoutineRun
                )
            case .cancelled:
                return JobAnnouncement(kind: .stoppedByUser, jobID: changedJobRecord.id, spokenLine: nil, isRoutineRun: isRoutineRun)
            case .interrupted:
                return nil
            }

        case .queued, .starting, .cancelling:
            return nil
        }
    }

    // The announcement for one routine change, or nil when it isn't news: only the change
    // that paused the routine after failed runs. `previousRoutineRecord` is the routine as
    // the app last had it; nil (the routines loaded at launch, a new routine) is never
    // news, so a routine paused before this launch isn't announced again.
    public static func forRoutineTransition(from previousRoutineRecord: RoutineRecord?, to changedRoutineRecord: RoutineRecord) -> JobAnnouncement? {
        guard let previousRoutineRecord, previousRoutineRecord.activation != changedRoutineRecord.activation else { return nil }
        guard case .paused(reason: .afterConsecutiveFailedRuns(count: let failedRunCount)) = changedRoutineRecord.activation else { return nil }
        let spokenTitle = JobAnnouncementSpokenTitle(jobTitle: changedRoutineRecord.title, titleWhenEmpty: "A routine")
        return JobAnnouncement(
            kind: .routinePausedAfterFailures,
            subject: .routine(changedRoutineRecord.id),
            spokenLine: "\(spokenTitle.atSentenceStart) is paused after \(failedRunCount) failed runs.",
            isHeldWhileUserIsAway: true
        )
    }

    // "“Title” is done." then the agent's own spoken summary, when it gave one. The
    // summary goes through the same stripper as the title, so it can't carry a tag.
    private static func doneLine(spokenTitle: JobAnnouncementSpokenTitle, finalMessage: JobFinalMessage?) -> String {
        let doneSentence = "\(spokenTitle.atSentenceStart) is done."
        guard let finalMessage else { return doneSentence }
        let spokenSummary = JobAnnouncementSpokenTitle.collapsingWhitespace(JobRecallBlock.removingDirectiveTags(from: finalMessage.spokenSummary))
        guard !spokenSummary.isEmpty else { return doneSentence }
        return "\(doneSentence) \(spokenSummary)"
    }

    // A few words for the spoken line; the card shows the full reason. The details
    // (a CLI's error text, a path) are left out: they read badly aloud.
    static func spokenShortReason(for failureReason: JobFailureReason) -> String {
        switch failureReason {
        case .couldNotStart:
            return "the agent couldn't start"
        case .agentReportedError:
            return "the agent reported an error"
        case .processExitedUnexpectedly:
            return "the agent quit unexpectedly"
        case .agentConversationNotFound:
            return "the agent lost its conversation"
        case .reachedSpendLimit:
            return "it reached its spending limit"
        case .forbiddenAgentActivity:
            return "the agent tried something OpenClicky doesn't allow"
        case .recordSaveFailed:
            return "OpenClicky couldn't save it"
        case .workspaceFolderMissing:
            return "its folder is gone"
        }
    }
}

// A job's title as it is spoken: tag-stripped (by `JobRecallBlock.removingDirectiveTags`,
// the one stripper for quoted text), whitespace collapsed to single spaces, in curly
// quotes; `titleWhenEmpty` ("A job") when nothing is left.
struct JobAnnouncementSpokenTitle {
    // Every line starts with the title, so only this form is needed.
    let atSentenceStart: String

    init(jobTitle: String, titleWhenEmpty: String = "A job") {
        let cleanedTitle = Self.collapsingWhitespace(JobRecallBlock.removingDirectiveTags(from: jobTitle))
        atSentenceStart = cleanedTitle.isEmpty ? titleWhenEmpty : "“\(cleanedTitle)”"
    }

    // Line breaks and runs of spaces read as pauses or nothing; one space each.
    static func collapsingWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

// What `JobsModel` tells the announcement queue about each store change after the
// loaded records: every change (with its announcement, if it is news) and every
// removal, so the queue can also withdraw what a change made untrue.
public enum JobAnnouncementFeedEvent: Hashable, Sendable {
    // `newAnnouncement` is `JobAnnouncement.forTransition` for this change.
    case jobRecordChanged(JobRecord, newAnnouncement: JobAnnouncement?)
    case jobRecordRemoved(JobID)
    // `newAnnouncement` is `JobAnnouncement.forRoutineTransition` for this change.
    case routineChanged(RoutineRecord, newAnnouncement: JobAnnouncement?)
    case routineRemoved(RoutineID)
    // Every meeting occurrence on a card the shelf shows now, after every change: a
    // heads-up naming one that went (its card dismissed, it started, was cancelled or
    // declined, calendar access lost, the switch turned off) is withdrawn, even when the
    // card stays for the other meetings of its minute.
    case meetingCardsChanged(shownOccurrences: Set<UpcomingMeetingOccurrence>)
    // `JobAnnouncement.forMeetingHeadsUp` for a group the scheduler just announced. Kept
    // only while every meeting it names is shown, so one dismissed before this arrives
    // says nothing.
    case meetingHeadsUpGiven(JobAnnouncement)

    // `meetingCardsChanged` for the cards the scheduler shows now.
    public static func forShownMeetingCards(_ shownCards: [MeetingHeadsUpGroup]) -> JobAnnouncementFeedEvent {
        .meetingCardsChanged(shownOccurrences: Set(shownCards.flatMap { shownCard in shownCard.meetings.map(\.occurrence) }))
    }
}

// The announcements waiting to be played, oldest first. The app plays one at a time and
// holds the rest while the user is talking or a chat answer is being said, so by the
// time one plays it may be out of date; this keeps only what is still news.
//
// A newer announcement for a job replaces that job's waiting ones that it makes stale,
// and joins the end of the queue:
// - a waiting `started` or `awaitingApproval` is about a moment that has passed once anything
//   newer happens to the job (a done or failed drops the started, an approval
//   answered and a finish drop the `awaitingApproval` announcement);
// - a waiting ending (`done`, `failed`, `stoppedByUser`) stays true until the job ends
//   again, so only a newer ending replaces it; a later turn's `started` or `awaitingApproval`
//   waits behind it, so the user hears how the earlier turn went first.
// `apply` also withdraws a waiting `awaitingApproval` announcement once the job no longer needs the user,
// a waiting routine pause once the routine is no longer paused after failures (the
// user turned it back on), everything waiting for a removed job or routine, and a meeting
// heads-up once any meeting it names is no longer on a card. `takeNext` and
// `finishPlaying` also drop a meeting heads-up whose meeting has started, since the
// cards may only catch up later (after a sleep, at the wake's fetch). Two heads-ups for
// the same minute name different meetings, so neither makes the other stale.
//
// The same rules cover the announcement being played: taken off the queue, its sound
// playing, its line not said yet. A change that makes it untrue (the user answers the
// approval while its sound plays) withdraws it, so `finishPlaying` returns nil and no
// line is said.
public struct JobAnnouncementQueue: Sendable {
    public private(set) var waitingAnnouncements: [JobAnnouncement] = []
    // Taken by `takeNext` until `finishPlaying` or `putBackAnnouncementBeingPlayed`;
    // nil once a change withdrew it.
    public private(set) var announcementBeingPlayed: JobAnnouncement?
    // The meetings on cards shown, as the last `meetingCardsChanged` said.
    private var shownMeetingOccurrences: Set<UpcomingMeetingOccurrence> = []

    public init() {}

    public var isEmpty: Bool {
        waitingAnnouncements.isEmpty
    }

    public mutating func add(_ newAnnouncement: JobAnnouncement) {
        waitingAnnouncements.removeAll { waitingAnnouncement in
            Self.does(newAnnouncement, makeStale: waitingAnnouncement)
        }
        if let announcementBeingPlayed, Self.does(newAnnouncement, makeStale: announcementBeingPlayed) {
            self.announcementBeingPlayed = nil
        }
        waitingAnnouncements.append(newAnnouncement)
    }

    // Brings the waiting announcements up to date with a store change `JobsModel`
    // received, so none is said after it stopped being true:
    // - a record that is no longer `awaitingApproval` (its approvals were answered or
    //   cancelled) withdraws the job's waiting `awaitingApproval` announcement; an ending, if the change has
    //   one, replaces it anyway through `add`;
    // - a removed record withdraws everything waiting for the job.
    public mutating func apply(_ feedEvent: JobAnnouncementFeedEvent) {
        switch feedEvent {
        case .jobRecordChanged(let changedJobRecord, let newAnnouncement):
            if case .awaitingApproval = changedJobRecord.lifecycleState {} else {
                withdraw(.awaitingApproval, about: .job(changedJobRecord.id))
            }
            if let newAnnouncement {
                add(newAnnouncement)
            }
        case .jobRecordRemoved(let removedJobID):
            withdrawEverything(about: .job(removedJobID))
        case .routineChanged(let changedRoutineRecord, let newAnnouncement):
            if case .paused(reason: .afterConsecutiveFailedRuns) = changedRoutineRecord.activation {} else {
                withdraw(.routinePausedAfterFailures, about: .routine(changedRoutineRecord.id))
            }
            if let newAnnouncement {
                add(newAnnouncement)
            }
        case .routineRemoved(let removedRoutineID):
            withdrawEverything(about: .routine(removedRoutineID))
        case .meetingCardsChanged(let shownOccurrences):
            shownMeetingOccurrences = shownOccurrences
            withdrawAnnouncements { !Self.isStillShown($0, shownMeetingOccurrences: shownOccurrences) }
        case .meetingHeadsUpGiven(let meetingAnnouncement):
            guard case .upcomingMeetings = meetingAnnouncement.subject, Self.isStillShown(meetingAnnouncement, shownMeetingOccurrences: shownMeetingOccurrences) else { return }
            add(meetingAnnouncement)
        }
    }

    private mutating func withdraw(_ withdrawnKind: JobAnnouncement.Kind, about subject: JobAnnouncement.Subject) {
        withdrawAnnouncements { $0.subject == subject && $0.kind == withdrawnKind }
    }

    private mutating func withdrawEverything(about subject: JobAnnouncement.Subject) {
        withdrawAnnouncements { $0.subject == subject }
    }

    // False for a meeting heads-up naming a meeting no longer on a shown card; true for
    // anything else.
    private static func isStillShown(_ announcement: JobAnnouncement, shownMeetingOccurrences: Set<UpcomingMeetingOccurrence>) -> Bool {
        guard case .upcomingMeetings(let namedOccurrences) = announcement.subject else { return true }
        return namedOccurrences.isSubset(of: shownMeetingOccurrences)
    }

    // A meeting heads-up whose earliest meeting has started by `now`.
    private static func hasMeetingStarted(_ announcement: JobAnnouncement, at now: Date) -> Bool {
        guard let meetingStartDate = announcement.meetingStartDate else { return false }
        return meetingStartDate <= now
    }

    // Every waiting announcement `isWithdrawn` picks, and the one being played if it does.
    private mutating func withdrawAnnouncements(where isWithdrawn: (JobAnnouncement) -> Bool) {
        waitingAnnouncements.removeAll(where: isWithdrawn)
        if let announcementBeingPlayed, isWithdrawn(announcementBeingPlayed) {
            self.announcementBeingPlayed = nil
        }
    }

    // The oldest waiting announcement, taken off the queue to be played; it is the
    // announcement being played until `finishPlaying` or `putBackAnnouncementBeingPlayed`.
    // Meeting heads-ups whose meeting has started by `now` are dropped first.
    // With `isUserAway` (the displays sleep or the session is inactive) announcements
    // `isHeldWhileUserIsAway` (routines, meetings) are passed over, keeping their places,
    // so the user's own jobs still play and the rest wait for someone to be there.
    public mutating func takeNext(at now: Date, isUserAway: Bool = false) -> JobAnnouncement? {
        waitingAnnouncements.removeAll { Self.hasMeetingStarted($0, at: now) }
        guard let nextIndex = waitingAnnouncements.firstIndex(where: { !isUserAway || !$0.isHeldWhileUserIsAway }) else {
            return nil
        }
        let nextAnnouncement = waitingAnnouncements.remove(at: nextIndex)
        announcementBeingPlayed = nextAnnouncement
        return nextAnnouncement
    }

    // Its sound is over (or there was none): the announcement whose line to say now, or
    // nil if a change withdrew it meanwhile or its meeting has started by `now`.
    public mutating func finishPlaying(at now: Date) -> JobAnnouncement? {
        defer { announcementBeingPlayed = nil }
        guard let announcementBeingPlayed, !Self.hasMeetingStarted(announcementBeingPlayed, at: now) else { return nil }
        return announcementBeingPlayed
    }

    // A push-to-talk press cut the sound short: the announcement goes back to the front,
    // so it plays first once the user is done, unless it was withdrawn or a newer
    // announcement for the job that arrived meanwhile made it stale.
    public mutating func putBackAnnouncementBeingPlayed() {
        guard let unsaidAnnouncement = announcementBeingPlayed else { return }
        announcementBeingPlayed = nil
        let isStale = waitingAnnouncements.contains { waitingAnnouncement in
            Self.does(waitingAnnouncement, makeStale: unsaidAnnouncement)
        }
        guard !isStale else { return }
        waitingAnnouncements.insert(unsaidAnnouncement, at: 0)
    }

    private static func does(_ newerAnnouncement: JobAnnouncement, makeStale olderAnnouncement: JobAnnouncement) -> Bool {
        guard newerAnnouncement.subject == olderAnnouncement.subject else { return false }
        if olderAnnouncement.reportsTurnEnding {
            return newerAnnouncement.reportsTurnEnding
        }
        return true
    }
}

import Foundation

// What OpenClicky tells the user when a background job moves on by itself: a short
// sound, then one spoken line. Decided here from the record before and after a change,
// so the rules are tested without audio; the app's `JobAnnouncer` plays them.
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
        // sound plays.
        case started
        // The job asked for an approval it doesn't already have on the card.
        case needsYou
        case done
        case failed
        // The user cancelled the job, so only the close sound plays: they know.
        case stoppedByUser
    }

    public let kind: Kind
    public let jobID: JobID
    // Nil when the kind has no line (`started`, `stoppedByUser`): the user caused it.
    public let spokenLine: String?

    public init(kind: Kind, jobID: JobID, spokenLine: String?) {
        self.kind = kind
        self.jobID = jobID
        self.spokenLine = spokenLine
    }

    // Whether this announcement reports how a turn ended. An ending stays true until the
    // job ends again, so a queued one outlives news about a later turn starting.
    var reportsTurnEnding: Bool {
        switch kind {
        case .done, .failed, .stoppedByUser:
            return true
        case .started, .needsYou:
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

        switch changedJobRecord.lifecycleState {
        case .running:
            // Only a turn starting; coming back from needsYou (approvals answered) isn't news.
            guard previousLifecycleState == .starting else { return nil }
            return JobAnnouncement(kind: .started, jobID: changedJobRecord.id, spokenLine: nil)

        case .needsYou(let pendingApprovalRequests):
            let previouslyPendingRequestIDs: Set<String>
            if case .needsYou(let previouslyPendingApprovalRequests)? = previousLifecycleState {
                previouslyPendingRequestIDs = Set(previouslyPendingApprovalRequests.map(\.requestID))
            } else {
                previouslyPendingRequestIDs = []
            }
            // Answering one of several requests leaves the rest, which were already news.
            guard pendingApprovalRequests.contains(where: { !previouslyPendingRequestIDs.contains($0.requestID) }) else { return nil }
            return JobAnnouncement(kind: .needsYou, jobID: changedJobRecord.id, spokenLine: "\(spokenTitle.atSentenceStart) needs you.")

        case .finished(let outcome):
            // A finished job still changes (Dismiss, a late usage update); only the
            // change that finished it is news.
            if case .finished? = previousLifecycleState { return nil }
            switch outcome {
            case .completed:
                return JobAnnouncement(
                    kind: .done,
                    jobID: changedJobRecord.id,
                    spokenLine: doneLine(spokenTitle: spokenTitle, finalMessage: changedJobRecord.latestFinalMessage)
                )
            case .failed(let failureReason):
                return JobAnnouncement(
                    kind: .failed,
                    jobID: changedJobRecord.id,
                    spokenLine: "\(spokenTitle.atSentenceStart) stopped: \(spokenShortReason(for: failureReason))."
                )
            case .cancelled:
                return JobAnnouncement(kind: .stoppedByUser, jobID: changedJobRecord.id, spokenLine: nil)
            case .interrupted:
                return nil
            }

        case .queued, .starting, .cancelling:
            return nil
        }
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
        case .recordSaveFailed:
            return "OpenClicky couldn't save it"
        case .workspaceFolderMissing:
            return "its folder is gone"
        }
    }
}

// A job's title as it is spoken: tag-stripped (by `JobRecallBlock.removingDirectiveTags`,
// the one stripper for quoted text), whitespace collapsed to single spaces, in curly
// quotes; "a job" when nothing is left.
struct JobAnnouncementSpokenTitle {
    // Every line starts with the title, so only this form is needed.
    let atSentenceStart: String

    init(jobTitle: String) {
        let cleanedTitle = Self.collapsingWhitespace(JobRecallBlock.removingDirectiveTags(from: jobTitle))
        atSentenceStart = cleanedTitle.isEmpty ? "A job" : "“\(cleanedTitle)”"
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
}

// The announcements waiting to be played, oldest first. The app plays one at a time and
// holds the rest while the user is talking or a chat answer is being said, so by the
// time one plays it may be out of date; this keeps only what is still news.
//
// A newer announcement for a job replaces that job's waiting ones that it makes stale,
// and joins the end of the queue:
// - a waiting `started` or `needsYou` is about a moment that has passed once anything
//   newer happens to the job (a done or failed drops the started, an approval
//   answered and a finish drop the needs-you);
// - a waiting ending (`done`, `failed`, `stoppedByUser`) stays true until the job ends
//   again, so only a newer ending replaces it; a later turn's `started` or `needsYou`
//   waits behind it, so the user hears how the earlier turn went first.
// `apply` also withdraws a waiting needs-you once the job no longer needs the user,
// and everything waiting for a job whose record was removed.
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
    // - a record that is no longer `needsYou` (its approvals were answered or
    //   cancelled) withdraws the job's waiting needs-you; an ending, if the change has
    //   one, replaces it anyway through `add`;
    // - a removed record withdraws everything waiting for the job.
    public mutating func apply(_ feedEvent: JobAnnouncementFeedEvent) {
        switch feedEvent {
        case .jobRecordChanged(let changedJobRecord, let newAnnouncement):
            if case .needsYou = changedJobRecord.lifecycleState {} else {
                waitingAnnouncements.removeAll { waitingAnnouncement in
                    waitingAnnouncement.jobID == changedJobRecord.id && waitingAnnouncement.kind == .needsYou
                }
                if announcementBeingPlayed?.jobID == changedJobRecord.id, announcementBeingPlayed?.kind == .needsYou {
                    announcementBeingPlayed = nil
                }
            }
            if let newAnnouncement {
                add(newAnnouncement)
            }
        case .jobRecordRemoved(let removedJobID):
            waitingAnnouncements.removeAll { waitingAnnouncement in
                waitingAnnouncement.jobID == removedJobID
            }
            if announcementBeingPlayed?.jobID == removedJobID {
                announcementBeingPlayed = nil
            }
        }
    }

    // The oldest waiting announcement, taken off the queue to be played; it is the
    // announcement being played until `finishPlaying` or `putBackAnnouncementBeingPlayed`.
    public mutating func takeNext() -> JobAnnouncement? {
        guard !waitingAnnouncements.isEmpty else { return nil }
        let nextAnnouncement = waitingAnnouncements.removeFirst()
        announcementBeingPlayed = nextAnnouncement
        return nextAnnouncement
    }

    // Its sound is over (or there was none): the announcement whose line to say now, or
    // nil if a change withdrew it meanwhile.
    public mutating func finishPlaying() -> JobAnnouncement? {
        defer { announcementBeingPlayed = nil }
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
        guard newerAnnouncement.jobID == olderAnnouncement.jobID else { return false }
        if olderAnnouncement.reportsTurnEnding {
            return newerAnnouncement.reportsTurnEnding
        }
        return true
    }
}

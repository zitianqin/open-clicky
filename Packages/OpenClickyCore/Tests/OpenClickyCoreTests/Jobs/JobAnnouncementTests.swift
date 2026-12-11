import Foundation
import Testing
@testable import OpenClickyCore

struct JobAnnouncementTests {
    private let eventDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeQueuedRecord(title: String = "Trip plan") -> JobRecord {
        JobRecord(id: JobID(uuid: UUID()), title: title, brief: "Plan it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: eventDate)
    }

    private func approvalRequest(_ requestID: String) -> JobApprovalRequest {
        JobApprovalRequest(requestID: requestID, toolName: "WebFetch", displayName: "Fetch", inputSummary: "Read a page", toolInput: .object(["url": .string("https://example.com")]), target: .url("https://example.com"))
    }

    // Applies each event in turn and returns the announcement of every change, as the
    // app sees them after launch recovery.
    private func announcements(for events: [JobLifecycleEvent], startingFrom startRecord: JobRecord? = nil, title: String = "Trip plan") throws -> [JobAnnouncement?] {
        var jobRecord = startRecord ?? makeQueuedRecord(title: title)
        var collectedAnnouncements: [JobAnnouncement?] = []
        for event in events {
            let previousJobRecord = jobRecord
            try jobRecord.applyLifecycleEvent(event, at: eventDate)
            collectedAnnouncements.append(JobAnnouncement.forTransition(from: previousJobRecord, to: jobRecord, isLaunchRecoveryOver: true))
        }
        return collectedAnnouncements
    }

    @Test func aNewJobAnnouncesItsStartThenItsEndWithTheSummary() throws {
        var jobRecord = makeQueuedRecord()
        #expect(JobAnnouncement.forTransition(from: nil, to: jobRecord, isLaunchRecoveryOver: true) == nil)

        let startAnnouncements = try announcements(for: [.slotGranted, .sessionStarted], startingFrom: jobRecord)
        #expect(startAnnouncements[0] == nil)
        // The user asked for the job, so its start gets the sound only.
        #expect(startAnnouncements[1] == JobAnnouncement(kind: .started, jobID: jobRecord.id, spokenLine: nil))

        try jobRecord.applyLifecycleEvent(.slotGranted, at: eventDate)
        try jobRecord.applyLifecycleEvent(.sessionStarted, at: eventDate)
        let runningJobRecord = jobRecord
        jobRecord.latestFinalMessage = JobFinalMessage(spokenSummary: "Three days in Kyoto.", details: "", outputFiles: [])
        try jobRecord.applyLifecycleEvent(.turnFinished(.completed), at: eventDate)
        #expect(JobAnnouncement.forTransition(from: runningJobRecord, to: jobRecord, isLaunchRecoveryOver: true)
            == JobAnnouncement(kind: .done, jobID: jobRecord.id, spokenLine: "“Trip plan” is done. Three days in Kyoto."))
    }

    @Test func doneWithoutASummarySaysOnlyThatItIsDone() throws {
        let doneAnnouncement = try #require(try announcements(for: [.slotGranted, .sessionStarted, .turnFinished(.completed)]).last ?? nil)
        #expect(doneAnnouncement.kind == .done)
        #expect(doneAnnouncement.spokenLine == "“Trip plan” is done.")
    }

    // A follow-up or Resume starts another turn, which is announced the same way.
    @Test func aResumedTurnIsAnnouncedAsStarted() throws {
        let resumedAnnouncements = try announcements(for: [
            .slotGranted, .sessionStarted, .turnFinished(.completed),
            .resumeRequested, .slotGranted, .sessionStarted,
        ])
        #expect(resumedAnnouncements[3] == nil)
        #expect(resumedAnnouncements[4] == nil)
        #expect(resumedAnnouncements[5]?.kind == .started)
    }

    @Test func aNewApprovalRequestIsAnnouncedButAnsweringOneIsNotNews() throws {
        let approvalAnnouncements = try announcements(for: [
            .slotGranted, .sessionStarted,
            .approvalRequested(approvalRequest("first")),
            .approvalRequested(approvalRequest("second")),
            .approvalAnswered(requestID: "first"),
            .approvalAnswered(requestID: "second"),
            .approvalRequested(approvalRequest("third")),
        ])
        #expect(approvalAnnouncements[2]?.kind == .awaitingApproval)
        #expect(approvalAnnouncements[2]?.spokenLine == "“Trip plan” is waiting for you.")
        #expect(approvalAnnouncements[3]?.kind == .awaitingApproval)
        // Back to running after the answers: not a new turn.
        #expect(approvalAnnouncements[4] == nil)
        #expect(approvalAnnouncements[5] == nil)
        #expect(approvalAnnouncements[6]?.kind == .awaitingApproval)
    }

    @Test func aFailureNamesAShortReason() throws {
        let failureCases: [(JobFailureReason, String)] = [
            (.couldNotStart(detail: "Claude Code isn't logged in. Run claude login."), "the agent couldn't start"),
            (.agentReportedError(message: "Usage limit reached until 5pm"), "the agent reported an error"),
            (.processExitedUnexpectedly(detail: "exit 9"), "the agent quit unexpectedly"),
            (.agentConversationNotFound, "the agent lost its conversation"),
        ]
        for (failureReason, expectedReason) in failureCases {
            let failedAnnouncement = try #require(try announcements(for: [.slotGranted, .sessionStarted, .turnFinished(.failed(reason: failureReason))]).last ?? nil)
            #expect(failedAnnouncement.kind == .failed)
            #expect(failedAnnouncement.spokenLine == "“Trip plan” stopped: \(expectedReason).")
        }

        // A job can fail before its agent ever started, and while being cancelled when
        // the failure rules out resuming.
        let failedWhileStarting = try announcements(for: [.slotGranted, .turnFinished(.failed(reason: .couldNotStart(detail: "missing")))])
        #expect(failedWhileStarting.last??.kind == .failed)
        let failedWhileCancelling = try announcements(for: [.slotGranted, .sessionStarted, .cancelRequested, .turnFinished(.failed(reason: .workspaceFolderMissing(path: "/gone")))])
        #expect(failedWhileCancelling.last??.spokenLine == "“Trip plan” stopped: its folder is gone.")
    }

    // The user cancelled, so only the close sound plays.
    @Test func aCancelGetsNoSpokenLine() throws {
        let cancelledWhileQueued = try announcements(for: [.cancelRequested])
        #expect(cancelledWhileQueued == [JobAnnouncement(kind: .stoppedByUser, subject: cancelledWhileQueued[0]!.subject, spokenLine: nil, isHeldWhileUserIsAway: false)])

        let cancelledWhileRunning = try announcements(for: [.slotGranted, .sessionStarted, .cancelRequested, .forceStopRequested, .turnFinished(.cancelled)])
        #expect(cancelledWhileRunning[2] == nil)
        #expect(cancelledWhileRunning[3] == nil)
        #expect(cancelledWhileRunning[4]?.kind == .stoppedByUser)
        #expect(cancelledWhileRunning[4]?.spokenLine == nil)
    }

    @Test func anInterruptionByQuittingIsNotAnnounced() throws {
        let interruptedWhileRunning = try announcements(for: [.slotGranted, .sessionStarted, .turnFinished(.interrupted(reason: .appStoppedWhileAgentWasWorking))])
        #expect(interruptedWhileRunning.last! == nil)
        let interruptedWhileStarting = try announcements(for: [.slotGranted, .turnFinished(.interrupted(reason: .appStoppedWhileStartingAgent))])
        #expect(interruptedWhileStarting.last! == nil)
    }

    // A finished job still changes (Dismiss, usage); only the change that finished it is news.
    @Test func changesToAFinishedJobAreNotAnnouncedAgain() throws {
        var jobRecord = makeQueuedRecord()
        for event: JobLifecycleEvent in [.slotGranted, .sessionStarted, .turnFinished(.completed)] {
            try jobRecord.applyLifecycleEvent(event, at: eventDate)
        }
        var dismissedJobRecord = jobRecord
        dismissedJobRecord.isDismissed = true
        #expect(JobAnnouncement.forTransition(from: jobRecord, to: dismissedJobRecord, isLaunchRecoveryOver: true) == nil)
    }

    // The records loaded at launch and launch recovery's own changes are history.
    @Test func nothingIsAnnouncedUntilLaunchRecoveryIsOver() throws {
        var beingCancelledJobRecord = makeQueuedRecord()
        for event: JobLifecycleEvent in [.slotGranted, .sessionStarted, .cancelRequested] {
            try beingCancelledJobRecord.applyLifecycleEvent(event, at: eventDate)
        }
        var recoveredJobRecord = beingCancelledJobRecord
        recoveredJobRecord.recoverLifecycleStateAfterAppLaunch(agentProcessMayBeUntracked: false, at: eventDate)
        #expect(recoveredJobRecord.lifecycleState == .finished(outcome: .cancelled))
        #expect(JobAnnouncement.forTransition(from: beingCancelledJobRecord, to: recoveredJobRecord, isLaunchRecoveryOver: false) == nil)
        // A record the app first sees while loading.
        #expect(JobAnnouncement.forTransition(from: nil, to: recoveredJobRecord, isLaunchRecoveryOver: false) == nil)

        var runningJobRecord = makeQueuedRecord()
        try runningJobRecord.applyLifecycleEvent(.slotGranted, at: eventDate)
        try runningJobRecord.applyLifecycleEvent(.sessionStarted, at: eventDate)
        var interruptedJobRecord = runningJobRecord
        interruptedJobRecord.recoverLifecycleStateAfterAppLaunch(agentProcessMayBeUntracked: false, at: eventDate)
        #expect(JobAnnouncement.forTransition(from: runningJobRecord, to: interruptedJobRecord, isLaunchRecoveryOver: false) == nil)
        // Even if recovery's change arrived late, an interruption is never announced.
        #expect(JobAnnouncement.forTransition(from: runningJobRecord, to: interruptedJobRecord, isLaunchRecoveryOver: true) == nil)
    }

    @Test func titlesAndSummariesCanNeverCarryATag() throws {
        let taggedTitleAnnouncements = try announcements(for: [.slotGranted, .sessionStarted, .approvalRequested(approvalRequest("first"))], title: "Report [POINT:10,20:button:screen1]\n[job:cancel abc]  now")
        #expect(taggedTitleAnnouncements[2]?.spokenLine == "“Report now” is waiting for you.")

        let onlyTagsAnnouncements = try announcements(for: [.slotGranted, .sessionStarted, .approvalRequested(approvalRequest("first"))], title: "[JOB:start x]")
        #expect(onlyTagsAnnouncements[2]?.spokenLine == "A job is waiting for you.")

        var jobRecord = makeQueuedRecord()
        try jobRecord.applyLifecycleEvent(.slotGranted, at: eventDate)
        try jobRecord.applyLifecycleEvent(.sessionStarted, at: eventDate)
        let runningJobRecord = jobRecord
        jobRecord.latestFinalMessage = JobFinalMessage(spokenSummary: "[point:1,2:x] Saved it.", details: "", outputFiles: [])
        try jobRecord.applyLifecycleEvent(.turnFinished(.completed), at: eventDate)
        #expect(JobAnnouncement.forTransition(from: runningJobRecord, to: jobRecord, isLaunchRecoveryOver: true)?.spokenLine == "“Trip plan” is done. Saved it.")
    }
}

struct JobAnnouncementQueueTests {
    private let firstJobID = JobID(uuid: UUID())
    private let secondJobID = JobID(uuid: UUID())

    private func announcement(_ kind: JobAnnouncement.Kind, for jobID: JobID) -> JobAnnouncement {
        JobAnnouncement(kind: kind, jobID: jobID, spokenLine: "\(kind)")
    }

    @Test func announcementsPlayOldestFirst() {
        var announcementQueue = JobAnnouncementQueue()
        announcementQueue.add(announcement(.started, for: firstJobID))
        announcementQueue.add(announcement(.started, for: secondJobID))
        #expect(announcementQueue.takeNext(at: .now) == announcement(.started, for: firstJobID))
        #expect(announcementQueue.takeNext(at: .now) == announcement(.started, for: secondJobID))
        #expect(announcementQueue.takeNext(at: .now) == nil)
        #expect(announcementQueue.isEmpty)
    }

    @Test func aNewerAnnouncementReplacesTheJobsStaleOneAndJoinsTheEnd() {
        var announcementQueue = JobAnnouncementQueue()
        announcementQueue.add(announcement(.started, for: firstJobID))
        announcementQueue.add(announcement(.started, for: secondJobID))
        announcementQueue.add(announcement(.awaitingApproval, for: firstJobID))
        #expect(announcementQueue.waitingAnnouncements == [announcement(.started, for: secondJobID), announcement(.awaitingApproval, for: firstJobID)])

        // A done or failed drops the started and the `awaitingApproval` announcement.
        announcementQueue.add(announcement(.done, for: firstJobID))
        announcementQueue.add(announcement(.failed, for: secondJobID))
        #expect(announcementQueue.waitingAnnouncements == [announcement(.done, for: firstJobID), announcement(.failed, for: secondJobID)])
    }

    // How the earlier turn ended is still news when the next one starts.
    @Test func anEndingWaitsAheadOfTheNextTurnsNewsAndOnlyANewerEndingReplacesIt() {
        var announcementQueue = JobAnnouncementQueue()
        announcementQueue.add(announcement(.done, for: firstJobID))
        announcementQueue.add(announcement(.started, for: firstJobID))
        announcementQueue.add(announcement(.awaitingApproval, for: firstJobID))
        #expect(announcementQueue.waitingAnnouncements == [announcement(.done, for: firstJobID), announcement(.awaitingApproval, for: firstJobID)])

        announcementQueue.add(announcement(.stoppedByUser, for: firstJobID))
        #expect(announcementQueue.waitingAnnouncements == [announcement(.stoppedByUser, for: firstJobID)])
    }

    @Test func anUnsaidAnnouncementGoesBackToTheFrontUnlessItWentStale() {
        var announcementQueue = JobAnnouncementQueue()
        announcementQueue.add(announcement(.awaitingApproval, for: firstJobID))
        announcementQueue.add(announcement(.started, for: secondJobID))
        #expect(announcementQueue.takeNext(at: .now) == announcement(.awaitingApproval, for: firstJobID))
        announcementQueue.putBackAnnouncementBeingPlayed()
        #expect(announcementQueue.announcementBeingPlayed == nil)
        #expect(announcementQueue.waitingAnnouncements == [announcement(.awaitingApproval, for: firstJobID), announcement(.started, for: secondJobID)])

        // A newer announcement for the job, waiting or arriving while its sound plays,
        // makes it stale.
        #expect(announcementQueue.takeNext(at: .now) == announcement(.awaitingApproval, for: firstJobID))
        announcementQueue.add(announcement(.done, for: firstJobID))
        announcementQueue.putBackAnnouncementBeingPlayed()
        #expect(announcementQueue.waitingAnnouncements == [announcement(.started, for: secondJobID), announcement(.done, for: firstJobID)])

        // An unsaid ending survives the next turn starting, and goes first.
        var endingQueue = JobAnnouncementQueue()
        endingQueue.add(announcement(.failed, for: secondJobID))
        #expect(endingQueue.takeNext(at: .now) == announcement(.failed, for: secondJobID))
        endingQueue.add(announcement(.started, for: secondJobID))
        endingQueue.putBackAnnouncementBeingPlayed()
        #expect(endingQueue.takeNext(at: .now) == announcement(.failed, for: secondJobID))
        #expect(endingQueue.finishPlaying(at: .now) == announcement(.failed, for: secondJobID))
        #expect(endingQueue.finishPlaying(at: .now) == nil)
    }

    // The user answered the approval while its sound played: no "waiting for you" line.
    @Test func leavingAwaitingApprovalWithdrawsTheAwaitingApprovalBeingPlayed() throws {
        var firstJobRecord = try runningRecord(firstJobID)
        let approvalRequest = JobApprovalRequest(requestID: "first", toolName: "WebFetch", displayName: "Fetch", inputSummary: "Read a page", toolInput: .object([:]), target: .url("https://example.com"))
        try firstJobRecord.applyLifecycleEvent(.approvalRequested(approvalRequest), at: firstJobRecord.createdAt)

        var announcementQueue = JobAnnouncementQueue()
        announcementQueue.apply(.jobRecordChanged(firstJobRecord, newAnnouncement: announcement(.awaitingApproval, for: firstJobID)))
        #expect(announcementQueue.takeNext(at: .now) == announcement(.awaitingApproval, for: firstJobID))
        try firstJobRecord.applyLifecycleEvent(.approvalAnswered(requestID: "first"), at: firstJobRecord.createdAt)
        announcementQueue.apply(.jobRecordChanged(firstJobRecord, newAnnouncement: nil))
        #expect(announcementQueue.finishPlaying(at: .now) == nil)

        // Withdrawn while a press had cut its sound short: it doesn't come back.
        try firstJobRecord.applyLifecycleEvent(.approvalRequested(approvalRequest), at: firstJobRecord.createdAt)
        announcementQueue.apply(.jobRecordChanged(firstJobRecord, newAnnouncement: announcement(.awaitingApproval, for: firstJobID)))
        #expect(announcementQueue.takeNext(at: .now) == announcement(.awaitingApproval, for: firstJobID))
        announcementQueue.apply(.jobRecordRemoved(firstJobID))
        announcementQueue.putBackAnnouncementBeingPlayed()
        #expect(announcementQueue.isEmpty)
    }

    private func runningRecord(_ jobID: JobID) throws -> JobRecord {
        var jobRecord = JobRecord(id: jobID, title: "Trip plan", brief: "Plan it.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        try jobRecord.applyLifecycleEvent(.slotGranted, at: jobRecord.createdAt)
        try jobRecord.applyLifecycleEvent(.sessionStarted, at: jobRecord.createdAt)
        return jobRecord
    }

    // The user answered the approval while the `awaitingApproval` announcement waited: it's no longer true.
    @Test func leavingAwaitingApprovalWithdrawsTheWaitingAwaitingApproval() throws {
        var firstJobRecord = try runningRecord(firstJobID)
        let approvalRequest = JobApprovalRequest(requestID: "first", toolName: "WebFetch", displayName: "Fetch", inputSummary: "Read a page", toolInput: .object([:]), target: .url("https://example.com"))
        try firstJobRecord.applyLifecycleEvent(.approvalRequested(approvalRequest), at: firstJobRecord.createdAt)

        var announcementQueue = JobAnnouncementQueue()
        announcementQueue.apply(.jobRecordChanged(firstJobRecord, newAnnouncement: announcement(.awaitingApproval, for: firstJobID)))
        announcementQueue.add(announcement(.awaitingApproval, for: secondJobID))
        // A change that still needs the user (say, a usage update) keeps it.
        announcementQueue.apply(.jobRecordChanged(firstJobRecord, newAnnouncement: nil))
        #expect(announcementQueue.waitingAnnouncements == [announcement(.awaitingApproval, for: firstJobID), announcement(.awaitingApproval, for: secondJobID)])

        try firstJobRecord.applyLifecycleEvent(.approvalAnswered(requestID: "first"), at: firstJobRecord.createdAt)
        announcementQueue.apply(.jobRecordChanged(firstJobRecord, newAnnouncement: nil))
        #expect(announcementQueue.waitingAnnouncements == [announcement(.awaitingApproval, for: secondJobID)])
    }

    // A waiting ending isn't withdrawn by the job's later changes; only a removal does.
    @Test func removingAJobWithdrawsEverythingWaitingForIt() throws {
        var announcementQueue = JobAnnouncementQueue()
        announcementQueue.add(announcement(.done, for: firstJobID))
        announcementQueue.add(announcement(.started, for: secondJobID))
        announcementQueue.add(announcement(.awaitingApproval, for: firstJobID))
        announcementQueue.apply(.jobRecordChanged(try runningRecord(firstJobID), newAnnouncement: nil))
        #expect(announcementQueue.waitingAnnouncements == [announcement(.done, for: firstJobID), announcement(.started, for: secondJobID)])

        announcementQueue.apply(.jobRecordRemoved(firstJobID))
        #expect(announcementQueue.waitingAnnouncements == [announcement(.started, for: secondJobID)])
    }
}

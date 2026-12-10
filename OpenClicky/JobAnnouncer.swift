//
//  JobAnnouncer.swift
//  OpenClicky
//
//  Tells the user when a background job moves on by itself, or a meeting is
//  about to start: a short system sound, then one spoken line ("“Trip plan”
//  is done."). Which changes are announced, and which waiting ones are still
//  news, is OpenClickyCore's
//  (`JobAnnouncement`, `JobAnnouncementQueue`); this plays them at a moment
//  that doesn't talk over the user or a chat answer.
//

import AppKit
import Combine
import Foundation
import OpenClickyCore
import os

/// Created once by `CompanionManager` and fed by `JobsModel`'s announcement
/// feed (every record change and removal) and by `MeetingHeadsUpScheduler`
/// (its cards after every change, then each heads-up it gives).
///
/// One announcement at a time, and none while the user or a chat answer has
/// the floor: `isChatOrPressBusy` (a push-to-talk or dictation press, the
/// agent working on a reply, chat speech queued, or a chat answer shown
/// silently) says when to wait, and `chatOrPressBusyStateMayHaveChanged`
/// says when to look again. An announcement's own line is queued speech
/// too, so the next one waits for it to finish.
///
/// A routine's announcements (its runs' news and its pause) and meeting
/// heads-ups wait while the displays sleep or the user's session is inactive
/// (fast user switching, the login window): a 6:00 routine's result isn't
/// said to an empty room. They keep their places and the user's own jobs
/// play past them, so a display asleep after two idle minutes never silences
/// "waiting for you" for work the user just asked for
/// (`JobAnnouncementQueue.takeNext`). The card waits either way, and the
/// held news plays once the displays wake or the session comes back, unless
/// it stopped being true meanwhile (a heads-up goes with its card, at the
/// meeting's start at the latest). `NSWorkspace`'s notifications say when; no
/// polling. Both start as "the user is there", since OpenClicky launches
/// into a session the user is using.
///
/// The sound's `NSSoundDelegate` callback starts the line: no timers. A
/// press that begins while a sound plays stops it, and the announcement goes
/// back to the front of the queue; once the line has been handed over, a
/// press pauses and stops it like any answer. If the speaker changes while
/// a sound plays, the sound stops and the line follows at once, so a device
/// that went away can't leave the queue waiting for a finish that never
/// comes (an unplug mid-sound wasn't measured).
@MainActor
final class JobAnnouncer: NSObject, ObservableObject, NSSoundDelegate {
    private static let jobSoundsEnabledUserDefaultsKey = "isJobSoundsEnabled"
    private static let jobSpeechEnabledUserDefaultsKey = "isJobSpeechEnabled"

    /// Settings › Voice › "Job sounds". Persisted; on by default.
    @Published private(set) var isJobSoundsEnabled: Bool = UserDefaults.standard.object(forKey: jobSoundsEnabledUserDefaultsKey) == nil
        ? true
        : UserDefaults.standard.bool(forKey: jobSoundsEnabledUserDefaultsKey)

    /// Settings › Voice › "Speak job updates". Persisted; on by default.
    /// Off, no line is spoken, captioned or sent to VoiceOver.
    @Published private(set) var isJobSpeechEnabled: Bool = UserDefaults.standard.object(forKey: jobSpeechEnabledUserDefaultsKey) == nil
        ? true
        : UserDefaults.standard.bool(forKey: jobSpeechEnabledUserDefaultsKey)

    // System sounds from /System/Library/Sounds, one per kind, so each kind
    // is told apart by ear before the line says which job it was.
    /// A job starting is routine: the lightest sound.
    private static let startedSoundName = NSSound.Name("Pop")
    /// Bright and settled: the work is finished.
    private static let doneSoundName = NSSound.Name("Glass")
    /// A clear call for attention: the job is waiting on the user.
    private static let awaitingApprovalSoundName = NSSound.Name("Ping")
    /// Low and dull, macOS's own "that didn't work".
    private static let failedSoundName = NSSound.Name("Basso")
    /// Soft and closing: the user stopped it themselves, so nothing louder.
    private static let stoppedByUserSoundName = NSSound.Name("Bottle")
    /// An alert unlike the failure's Basso it follows: the routine won't run
    /// again until the user turns it back on.
    private static let routinePausedSoundName = NSSound.Name("Funk")
    /// Soft and unlike every job sound: nothing went wrong, a meeting is
    /// coming.
    private static let meetingStartingSoonSoundName = NSSound.Name("Purr")
    /// Played instead if this macOS has no Purr (no list of system sounds
    /// is documented): light, like Purr.
    private static let meetingStartingSoonFallbackSoundName = NSSound.Name("Tink")

    private let answerSpeechRouter: AnswerSpeechRouter
    private let audioDeviceCatalog: AudioDeviceCatalog
    /// "Speak meeting heads-up", the only setting a heads-up follows.
    private let meetingHeadsUpSettings: MeetingHeadsUpSettings
    private let isChatOrPressBusy: () -> Bool

    private var announcementQueue = JobAnnouncementQueue()
    /// The sound of the queue's announcement being played, until it finishes
    /// or a press or a speaker change stops it; the line is said when it
    /// finishes, unless a change withdrew the announcement meanwhile.
    private var playingAnnouncementSound: NSSound?
    private var chatOrPressBusyStateCancellable: AnyCancellable?
    private var speakerResolutionCancellable: AnyCancellable?
    /// Between `screensDidSleep` and `screensDidWake`.
    private var areDisplaysAsleep = false
    /// Between `sessionDidResignActive` and `sessionDidBecomeActive`.
    private var isUserSessionInactive = false
    private var workspaceNotificationObservers: [NSObjectProtocol] = []

    private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "JobAnnouncer")

    /// `chatOrPressBusyStateMayHaveChanged` must deliver after the change it
    /// reports has happened (on the next main-queue turn), since it's
    /// answered by calling `isChatOrPressBusy`.
    init(
        answerSpeechRouter: AnswerSpeechRouter,
        audioDeviceCatalog: AudioDeviceCatalog,
        meetingHeadsUpSettings: MeetingHeadsUpSettings,
        isChatOrPressBusy: @escaping () -> Bool,
        chatOrPressBusyStateMayHaveChanged: AnyPublisher<Void, Never>
    ) {
        self.answerSpeechRouter = answerSpeechRouter
        self.audioDeviceCatalog = audioDeviceCatalog
        self.meetingHeadsUpSettings = meetingHeadsUpSettings
        self.isChatOrPressBusy = isChatOrPressBusy
        super.init()
        chatOrPressBusyStateCancellable = chatOrPressBusyStateMayHaveChanged
            .sink { [weak self] in
                self?.playNextAnnouncementIfFree()
            }
        // The same publisher `LocalSpeechSynthesizer` rebinds its engine on.
        // Only the device in use counts: picking the device that is already
        // the system default changes the resolution but not the speaker.
        // Delivered on the next main-queue turn, because `@Published` sends
        // before the property holds the new value, and the next sound,
        // started from here, reads it.
        speakerResolutionCancellable = audioDeviceCatalog.$speakerResolution
            .map { speakerResolution in speakerResolution.deviceToUse?.uniqueIdentifier }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.speakerChangedDuringSound()
            }
        observeWhetherTheUserIsThere()
    }

    deinit {
        for workspaceNotificationObserver in workspaceNotificationObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceNotificationObserver)
        }
    }

    /// What one `NSWorkspace` notification says about whether the user is there.
    private enum PresenceChange: Sendable {
        case displaysSlept
        case displaysWoke
        case sessionResignedActive
        case sessionBecameActive
    }

    /// `NSWorkspace` posts these on its own notification center, on the main
    /// thread; the queue is main so the handler can say so.
    private func observeWhetherTheUserIsThere() {
        let presenceChangesByNotificationName: [(Notification.Name, PresenceChange)] = [
            (NSWorkspace.screensDidSleepNotification, .displaysSlept),
            (NSWorkspace.screensDidWakeNotification, .displaysWoke),
            (NSWorkspace.sessionDidResignActiveNotification, .sessionResignedActive),
            (NSWorkspace.sessionDidBecomeActiveNotification, .sessionBecameActive),
        ]
        workspaceNotificationObservers = presenceChangesByNotificationName.map { notificationName, presenceChange in
            NSWorkspace.shared.notificationCenter.addObserver(forName: notificationName, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.apply(presenceChange)
                }
            }
        }
    }

    private func apply(_ presenceChange: PresenceChange) {
        switch presenceChange {
        case .displaysSlept:
            areDisplaysAsleep = true
        case .displaysWoke:
            areDisplaysAsleep = false
        case .sessionResignedActive:
            isUserSessionInactive = true
        case .sessionBecameActive:
            isUserSessionInactive = false
        }
        Self.logger.notice("\(String(describing: presenceChange), privacy: .public): routine and meeting announcements \(self.isUserAway ? "wait" : "may play", privacy: .public)")
        playNextAnnouncementIfFree()
    }

    /// Nobody is looking at or listening to this session.
    private var isUserAway: Bool {
        areDisplaysAsleep || isUserSessionInactive
    }

    func setJobSoundsEnabled(_ isJobSoundsEnabled: Bool) {
        self.isJobSoundsEnabled = isJobSoundsEnabled
        UserDefaults.standard.set(isJobSoundsEnabled, forKey: Self.jobSoundsEnabledUserDefaultsKey)
    }

    func setJobSpeechEnabled(_ isJobSpeechEnabled: Bool) {
        self.isJobSpeechEnabled = isJobSpeechEnabled
        UserDefaults.standard.set(isJobSpeechEnabled, forKey: Self.jobSpeechEnabledUserDefaultsKey)
    }

    /// Takes one store change from `JobsModel`, or one meeting change from
    /// `MeetingHeadsUpScheduler`: queues its announcement, if any, and
    /// withdraws waiting ones it made untrue (see
    /// `JobAnnouncementQueue.apply`). A new one plays as soon as nothing else
    /// has the floor.
    func apply(_ jobAnnouncementFeedEvent: JobAnnouncementFeedEvent) {
        let newAnnouncement: JobAnnouncement?
        switch jobAnnouncementFeedEvent {
        case .jobRecordChanged(_, let jobAnnouncement), .routineChanged(_, let jobAnnouncement):
            newAnnouncement = jobAnnouncement
        case .meetingHeadsUpGiven(let meetingAnnouncement):
            newAnnouncement = meetingAnnouncement
        case .jobRecordRemoved, .routineRemoved, .meetingCardsChanged:
            newAnnouncement = nil
        }
        if let newAnnouncement {
            Self.logger.notice("\(newAnnouncement.subject.logDescription, privacy: .public): announcing \(String(describing: newAnnouncement.kind), privacy: .public)")
        }
        announcementQueue.apply(jobAnnouncementFeedEvent)
        playNextAnnouncementIfFree()
    }

    /// A push-to-talk or dictation press went down. A sound playing now
    /// would be heard by the microphone, so it stops, and its announcement
    /// waits to be played again once the user is done.
    func shortcutPressBegan() {
        guard let interruptedSound = playingAnnouncementSound else { return }
        // Let go first, so a delegate callback from the stop finds nothing
        // to say.
        playingAnnouncementSound = nil
        interruptedSound.delegate = nil
        interruptedSound.stop()
        announcementQueue.putBackAnnouncementBeingPlayed()
    }

    /// The sound was set to play on the old speaker, and `NSSound` doesn't
    /// say whether it still reports finishing once that device is gone, so
    /// it stops (the delegate is let go first, so the stop's callback finds
    /// nothing to say) and the line is said now.
    private func speakerChangedDuringSound() {
        guard let playingSound = playingAnnouncementSound else { return }
        Self.logger.notice("The speaker changed during a job sound; stopping it and saying the line")
        playingAnnouncementSound = nil
        playingSound.delegate = nil
        playingSound.stop()
        sayLineOfAnnouncementBeingPlayed()
    }

    // MARK: - Playing

    private func playNextAnnouncementIfFree() {
        guard playingAnnouncementSound == nil, !isChatOrPressBusy() else { return }
        guard let nextAnnouncement = announcementQueue.takeNext(isUserAway: isUserAway) else { return }

        guard isSoundEnabled(for: nextAnnouncement.kind), !answerSpeechRouter.isKeepingQuiet else {
            // No sound (switched off, or quiet during a call: the caption
            // still shows), so straight to the line.
            sayLineOfAnnouncementBeingPlayed()
            return
        }
        guard let (soundName, announcementSound) = Self.firstInstalledSound(for: nextAnnouncement.kind) else {
            sayLineOfAnnouncementBeingPlayed()
            return
        }
        // The speaker chosen in Settings › Voice, like speech; nil follows
        // the system default. `NSSound(named:)` hands out one shared object
        // per name, so this is set again for every play.
        announcementSound.playbackDeviceIdentifier = audioDeviceCatalog.speakerResolution.deviceToUse?.uniqueIdentifier
        announcementSound.delegate = self
        guard announcementSound.play() else {
            Self.logger.error("The system sound \(soundName, privacy: .public) didn't play; saying the line without it")
            announcementSound.delegate = nil
            sayLineOfAnnouncementBeingPlayed()
            return
        }
        playingAnnouncementSound = announcementSound
    }

    /// Called on the main actor (the header marks it `NS_SWIFT_UI_ACTOR`).
    func sound(_ finishedSound: NSSound, didFinishPlaying finishedPlaying: Bool) {
        guard let playingSound = playingAnnouncementSound, playingSound === finishedSound else { return }
        playingAnnouncementSound = nil
        finishedSound.delegate = nil
        sayLineOfAnnouncementBeingPlayed()
    }

    /// Hands the line of the announcement being played to the router
    /// (spoken, or a caption during a call, without the meeting's details),
    /// unless a change withdrew it while its sound played, then looks for the
    /// next announcement: a spoken line is queued speech, so that one waits
    /// for it; a caption or a sound-only announcement lets the next one play
    /// now.
    private func sayLineOfAnnouncementBeingPlayed() {
        if let jobAnnouncement = announcementQueue.finishPlaying(), isLineEnabled(for: jobAnnouncement.kind), let spokenLine = jobAnnouncement.spokenLine {
            answerSpeechRouter.announceJobUpdate(
                spokenLine,
                lineWithoutDetails: jobAnnouncement.lineWithoutDetails,
                voiceOverPriority: Self.voiceOverPriority(for: jobAnnouncement.kind)
            )
        }
        playNextAnnouncementIfFree()
    }

    /// A meeting heads-up follows only "Speak meeting heads-up"; everything
    /// else follows Job sounds.
    private func isSoundEnabled(for announcementKind: JobAnnouncement.Kind) -> Bool {
        announcementKind == .meetingStartingSoon ? meetingHeadsUpSettings.isMeetingHeadsUpSpoken : isJobSoundsEnabled
    }

    /// A meeting heads-up follows only "Speak meeting heads-up"; everything
    /// else follows Speak job updates.
    private func isLineEnabled(for announcementKind: JobAnnouncement.Kind) -> Bool {
        announcementKind == .meetingStartingSoon ? meetingHeadsUpSettings.isMeetingHeadsUpSpoken : isJobSpeechEnabled
    }

    /// VoiceOver interrupts a high-priority announcement with the next one,
    /// so several in a row would cut each other off; medium ones are read in
    /// turn. Only a job awaiting approval, which they must act on, is high.
    private static func voiceOverPriority(for announcementKind: JobAnnouncement.Kind) -> NSAccessibilityPriorityLevel {
        switch announcementKind {
        case .awaitingApproval:
            return .high
        case .started, .done, .failed, .stoppedByUser, .routinePausedAfterFailures, .meetingStartingSoon:
            return .medium
        }
    }

    /// The kind's sound, or its fallback when this macOS doesn't have it
    /// (checked at every play, since `NSSound(named:)` is the only way to
    /// know); nil, logged, when none is installed.
    private static func firstInstalledSound(for announcementKind: JobAnnouncement.Kind) -> (NSSound.Name, NSSound)? {
        for soundName in soundNamesInPreferenceOrder(for: announcementKind) {
            if let installedSound = NSSound(named: soundName) {
                return (soundName, installedSound)
            }
            Self.logger.error("The system sound \(soundName, privacy: .public) is missing")
        }
        return nil
    }

    private static func soundNamesInPreferenceOrder(for announcementKind: JobAnnouncement.Kind) -> [NSSound.Name] {
        switch announcementKind {
        case .started:
            return [startedSoundName]
        case .awaitingApproval:
            return [awaitingApprovalSoundName]
        case .done:
            return [doneSoundName]
        case .failed:
            return [failedSoundName]
        case .stoppedByUser:
            return [stoppedByUserSoundName]
        case .routinePausedAfterFailures:
            return [routinePausedSoundName]
        case .meetingStartingSoon:
            return [meetingStartingSoonSoundName, meetingStartingSoonFallbackSoundName]
        }
    }
}

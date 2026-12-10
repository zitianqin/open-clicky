//
//  JobAnnouncer.swift
//  OpenClicky
//
//  Tells the user when a background job moves on by itself: a short system
//  sound, then one spoken line ("“Trip plan” is done."). Which changes are
//  announced, and which waiting ones are still news, is OpenClickyCore's
//  (`JobAnnouncement`, `JobAnnouncementQueue`); this plays them at a moment
//  that doesn't talk over the user or a chat answer.
//

import AppKit
import Combine
import Foundation
import OpenClickyCore
import os

/// Created once by `CompanionManager` and fed by `JobsModel`'s announcements.
///
/// One announcement at a time, and none while the user or a chat answer has
/// the floor: `isChatOrPressBusy` (a push-to-talk or dictation press, the
/// agent working on a reply, chat speech queued, or a chat answer shown
/// silently) says when to wait, and `chatOrPressBusyStateMayHaveChanged`
/// says when to look again. An announcement's own line is queued speech
/// too, so the next one waits for it to finish.
///
/// The sound's `NSSoundDelegate` callback starts the line: no timers. A
/// press that begins while a sound plays stops it, and the announcement goes
/// back to the front of the queue; once the line has been handed over, a
/// press pauses and stops it like any answer.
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
    private static let needsYouSoundName = NSSound.Name("Ping")
    /// Low and dull, macOS's own "that didn't work".
    private static let failedSoundName = NSSound.Name("Basso")
    /// Soft and closing: the user stopped it themselves, so nothing louder.
    private static let stoppedByUserSoundName = NSSound.Name("Bottle")

    private let answerSpeechRouter: AnswerSpeechRouter
    private let audioDeviceCatalog: AudioDeviceCatalog
    private let isChatOrPressBusy: () -> Bool

    private var announcementQueue = JobAnnouncementQueue()
    /// The announcement whose sound is playing, with that sound; its line is
    /// said when the sound finishes.
    private var announcementPlayingItsSound: (announcement: JobAnnouncement, sound: NSSound)?
    private var chatOrPressBusyStateCancellable: AnyCancellable?

    private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "JobAnnouncer")

    /// `chatOrPressBusyStateMayHaveChanged` must deliver after the change it
    /// reports has happened (on the next main-queue turn), since it's
    /// answered by calling `isChatOrPressBusy`.
    init(
        answerSpeechRouter: AnswerSpeechRouter,
        audioDeviceCatalog: AudioDeviceCatalog,
        isChatOrPressBusy: @escaping () -> Bool,
        chatOrPressBusyStateMayHaveChanged: AnyPublisher<Void, Never>
    ) {
        self.answerSpeechRouter = answerSpeechRouter
        self.audioDeviceCatalog = audioDeviceCatalog
        self.isChatOrPressBusy = isChatOrPressBusy
        super.init()
        chatOrPressBusyStateCancellable = chatOrPressBusyStateMayHaveChanged
            .sink { [weak self] in
                self?.playNextAnnouncementIfFree()
            }
    }

    func setJobSoundsEnabled(_ isJobSoundsEnabled: Bool) {
        self.isJobSoundsEnabled = isJobSoundsEnabled
        UserDefaults.standard.set(isJobSoundsEnabled, forKey: Self.jobSoundsEnabledUserDefaultsKey)
    }

    func setJobSpeechEnabled(_ isJobSpeechEnabled: Bool) {
        self.isJobSpeechEnabled = isJobSpeechEnabled
        UserDefaults.standard.set(isJobSpeechEnabled, forKey: Self.jobSpeechEnabledUserDefaultsKey)
    }

    /// Queues an announcement from `JobsModel`; it plays as soon as nothing
    /// else has the floor.
    func announce(_ jobAnnouncement: JobAnnouncement) {
        Self.logger.notice("Job \(jobAnnouncement.jobID.shortID.rawValue, privacy: .public): announcing \(String(describing: jobAnnouncement.kind), privacy: .public)")
        announcementQueue.add(jobAnnouncement)
        playNextAnnouncementIfFree()
    }

    /// A push-to-talk or dictation press went down. A sound playing now
    /// would be heard by the microphone, so it stops, and its announcement
    /// waits to be played again once the user is done.
    func shortcutPressBegan() {
        guard let (interruptedAnnouncement, interruptedSound) = announcementPlayingItsSound else { return }
        // Let go first, so a delegate callback from the stop finds nothing
        // to say.
        announcementPlayingItsSound = nil
        interruptedSound.delegate = nil
        interruptedSound.stop()
        announcementQueue.putBackAtFront(interruptedAnnouncement)
    }

    // MARK: - Playing

    private func playNextAnnouncementIfFree() {
        guard announcementPlayingItsSound == nil, !isChatOrPressBusy() else { return }
        guard let nextAnnouncement = announcementQueue.takeNext() else { return }

        guard isJobSoundsEnabled, !answerSpeechRouter.isKeepingQuiet else {
            // No sound (switched off, or quiet during a call: the caption
            // still shows), so straight to the line.
            sayLine(of: nextAnnouncement)
            return
        }
        let soundName = Self.soundName(for: nextAnnouncement.kind)
        guard let announcementSound = NSSound(named: soundName) else {
            Self.logger.error("The system sound \(soundName, privacy: .public) is missing; saying the line without it")
            sayLine(of: nextAnnouncement)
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
            sayLine(of: nextAnnouncement)
            return
        }
        announcementPlayingItsSound = (nextAnnouncement, announcementSound)
    }

    /// Called on the main actor (the header marks it `NS_SWIFT_UI_ACTOR`).
    func sound(_ finishedSound: NSSound, didFinishPlaying finishedPlaying: Bool) {
        guard let (announcementOfSound, playingSound) = announcementPlayingItsSound, playingSound === finishedSound else { return }
        announcementPlayingItsSound = nil
        finishedSound.delegate = nil
        sayLine(of: announcementOfSound)
    }

    /// Hands the line to the router (spoken, or a caption during a call),
    /// then looks for the next announcement: a spoken line is queued speech,
    /// so that one waits for it; a caption or a sound-only announcement
    /// lets the next one play now.
    private func sayLine(of jobAnnouncement: JobAnnouncement) {
        if isJobSpeechEnabled, let spokenLine = jobAnnouncement.spokenLine {
            answerSpeechRouter.announceJobUpdate(spokenLine)
        }
        playNextAnnouncementIfFree()
    }

    private static func soundName(for announcementKind: JobAnnouncement.Kind) -> NSSound.Name {
        switch announcementKind {
        case .started:
            return startedSoundName
        case .needsYou:
            return needsYouSoundName
        case .done:
            return doneSoundName
        case .failed:
            return failedSoundName
        case .stoppedByUser:
            return stoppedByUserSoundName
        }
    }
}

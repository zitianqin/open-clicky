//
//  AnswerSpeechRouter.swift
//  OpenClicky
//
//  The one place an answer's sentences (and spoken error messages and job
//  announcements) leave OpenClicky: spoken aloud normally, shown on screen instead while
//  another app is using the microphone and "Stay quiet during calls" is on.
//

import AppKit
import Combine
import Foundation
import OpenClickyCore

/// Created once by CompanionManager, which hands it every sentence it wants
/// said (`say`) and calls `stopSaying` wherever it used to stop speech, so
/// the quiet rule lives here and nowhere else.
///
/// While quiet (the setting is on, `MicrophoneUseMonitor` sees another app
/// capturing audio, and the overlay can show the caption), an answer isn't
/// spoken: its text so far shows in the
/// overlay's caption (`silentAnswerText`), even with Captions off, until the
/// next interaction (`stopSaying`) or a click anywhere (the overlay ignores
/// the mouse, so every click is outside it). Push to talk and dictation are
/// untouched: the user pressed them on purpose.
///
/// Quiet is decided per answer: once an answer has gone silent, the rest of
/// it stays silent even if the call ends, so the user never hears an answer
/// that starts in the middle. When a call starts while an answer is being
/// spoken, the speech stops and the whole answer so far is shown. Speech is
/// not resumed after the call: the call may last minutes, picking an answer
/// back up mid-sentence long after the question would be confusing, and its
/// text is already on screen.
@MainActor
final class AnswerSpeechRouter: ObservableObject {
    private static let quietDuringCallsEnabledUserDefaultsKey = "isQuietDuringCallsEnabled"

    /// Settings › Voice › "Stay quiet during calls". Persisted; on by default.
    @Published private(set) var isQuietDuringCallsEnabled: Bool = UserDefaults.standard.object(forKey: quietDuringCallsEnabledUserDefaultsKey) == nil
        ? true
        : UserDefaults.standard.bool(forKey: quietDuringCallsEnabledUserDefaultsKey)

    /// True while new answers are shown instead of spoken.
    @Published private(set) var isKeepingQuiet = false

    /// "Quiet while Zoom uses the microphone" while keeping quiet, else nil.
    /// Shown in the menu bar panel.
    @Published private(set) var quietStatusLine: String?

    /// The silent answer's text so far, shown in the overlay's caption, or
    /// nil. Counts as busy for the transient cursor's hide.
    @Published private(set) var silentAnswerText: String? {
        didSet {
            guard (oldValue == nil) != (silentAnswerText == nil) else { return }
            if silentAnswerText == nil {
                stopWatchingForClicks()
            } else {
                startWatchingForClicks()
            }
        }
    }

    let microphoneUseMonitor: MicrophoneUseMonitor
    private let localSpeechSynthesizer: LocalSpeechSynthesizer

    /// One sentence of the current answer: its full words, and the words
    /// that may be said, shown or given to VoiceOver while another app may
    /// hear (nil: nothing). They differ only for a meeting heads-up, whose
    /// title is someone else's text a call's microphone or screen share
    /// would carry.
    private struct SaidSentence {
        let fullText: String
        let textWhileAnotherAppMayHear: String?
    }

    /// Every sentence said since the last `stopSaying`, spoken or not, so a
    /// call starting mid-answer can show the whole answer so far, each
    /// sentence as it may be shown during a call.
    private var sentencesOfCurrentAnswer: [SaidSentence] = []
    /// `MicrophoneUseMonitor.mayAnotherAppHearPublisher`'s latest value:
    /// another app uses the microphone or the monitor can't tell. Decides
    /// which words of a sentence are used; `isKeepingQuiet` only decides
    /// whether they're spoken or shown.
    private var mayAnotherAppHear = false
    /// The last sentence posted to VoiceOver, while it was posted with words
    /// another app mustn't hear (a meeting heads-up's title); nil once
    /// anything else is posted. VoiceOver may still be reading it when a call
    /// starts, and no speech stop reaches it, so a call starting cuts it off
    /// with the line for a call.
    private var titledSentenceLastPostedToVoiceOver: SaidSentence?
    /// True once the current answer went silent; see the class comment.
    private var isCurrentAnswerSilent = false
    /// True while the current "answer" is job announcements
    /// (`announceJobUpdate`) rather than a chat answer or a spoken error, so
    /// the next one adds to them and anything else said starts afresh.
    private var isCurrentAnswerJobAnnouncements = false

    /// Whether a chat answer (or spoken error) is on screen in place of
    /// speech. `JobAnnouncer` waits while it is, so an announcement never
    /// joins or replaces it; announcements shown silently don't count.
    var isShowingSilentChatAnswer: Bool {
        silentAnswerText != nil && !isCurrentAnswerJobAnnouncements
    }

    private var keepingQuietCancellable: AnyCancellable?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?

    /// `canOverlayShowSilentAnswer` says whether the overlay can show the
    /// caption (CompanionManager owns that rule). When it can't, an answer
    /// or error kept quiet would be seen nowhere, so it's spoken instead.
    init(
        localSpeechSynthesizer: LocalSpeechSynthesizer,
        microphoneUseMonitor: MicrophoneUseMonitor,
        canOverlayShowSilentAnswer: AnyPublisher<Bool, Never>
    ) {
        self.localSpeechSynthesizer = localSpeechSynthesizer
        self.microphoneUseMonitor = microphoneUseMonitor
        // The publishers emit before their properties change, so the values
        // they emit are used rather than read back.
        // One sink for both, so a call starting is handled once, whichever
        // value changes first.
        keepingQuietCancellable = $isQuietDuringCallsEnabled
            .combineLatest(
                microphoneUseMonitor.$microphoneUseState,
                microphoneUseMonitor.$microphoneUserNames,
                canOverlayShowSilentAnswer.combineLatest(microphoneUseMonitor.mayAnotherAppHearPublisher)
            )
            .sink { [weak self] isQuietDuringCallsEnabled, microphoneUseState, microphoneUserNames, overlayAndHearing in
                let (canOverlayShowSilentAnswer, mayAnotherAppHear) = overlayAndHearing
                self?.updateKeepingQuiet(
                    isKeepingQuiet: isQuietDuringCallsEnabled
                        && microphoneUseState.isAnotherProcessUsingMicrophone
                        && canOverlayShowSilentAnswer,
                    mayAnotherAppHear: mayAnotherAppHear,
                    microphoneUserNames: microphoneUserNames
                )
            }
    }

    func setQuietDuringCallsEnabled(_ isQuietDuringCallsEnabled: Bool) {
        self.isQuietDuringCallsEnabled = isQuietDuringCallsEnabled
        UserDefaults.standard.set(isQuietDuringCallsEnabled, forKey: Self.quietDuringCallsEnabledUserDefaultsKey)
    }

    /// Speaks `sentence` after anything already queued, or adds it to the
    /// silent answer's text while quiet.
    func say(_ sentence: String) {
        let trimmedSentence = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSentence.isEmpty else { return }
        // A line said after job announcements (a JOB directive's reply
        // landing just after one started) is its own answer: it mustn't
        // join their caption or inherit their quiet decision.
        if isCurrentAnswerJobAnnouncements {
            startNewAnswer()
        }
        sentencesOfCurrentAnswer.append(SaidSentence(fullText: trimmedSentence, textWhileAnotherAppMayHear: trimmedSentence))

        if isKeepingQuiet {
            isCurrentAnswerSilent = true
        }
        guard isCurrentAnswerSilent else {
            localSpeechSynthesizer.speak(trimmedSentence)
            return
        }
        showSilentAnswerSoFar()
        // Nothing reads the caption to a VoiceOver user, so each sentence is
        // announced as it arrives.
        announceToVoiceOver(trimmedSentence, priority: .medium)
        titledSentenceLastPostedToVoiceOver = nil
    }

    /// Stops speech and takes the silent answer off screen: the next
    /// interaction (or quitting) has replaced the answer.
    func stopSaying() {
        startNewAnswer()
        silentAnswerText = nil
        localSpeechSynthesizer.stopSpeaking()
    }

    /// Says one job announcement's line (`JobAnnouncer`, which calls this
    /// only while no chat answer is being said or shown). Announcements in a
    /// row form one "answer" of their own, so during a call their caption
    /// grows like a silent answer's and follows the same rules (a click or
    /// the next interaction clears it, a press stops it); otherwise it's
    /// spoken. Any earlier, finished chat answer is left behind first, so a
    /// call starting now can't put its text back on screen.
    ///
    /// VoiceOver always gets the line, at `voiceOverPriority` (the caller
    /// picks it per kind). While VoiceOver is running OpenClicky doesn't also
    /// speak it: both voices would read the same words over each other,
    /// every time. A caption still shows during a call.
    ///
    /// `lineWhileAnotherAppMayHear` (`JobAnnouncement`'s, a meeting
    /// heads-up's line with no title or location) replaces the line while
    /// another app may hear, whether it's spoken (and so captioned) or shown,
    /// and for VoiceOver; nil or empty says and shows nothing then, never the
    /// full line.
    func announceJobUpdate(_ announcementLine: String, lineWhileAnotherAppMayHear: String?, voiceOverPriority: NSAccessibilityPriorityLevel) {
        let trimmedAnnouncementLine = announcementLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAnnouncementLine.isEmpty else { return }
        let trimmedLineWhileAnotherAppMayHear = lineWhileAnotherAppMayHear?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Joins the announcements before it only while their caption is up
        // and quiet is still in effect, or while their speech is still
        // queued. Once they're over (spoken, the caption clicked away, or
        // the call ended under a caption still on screen) this one starts
        // afresh, spoken or silent as quiet is now; a caption left from the
        // call goes, so it can't keep later lines silent.
        let isEarlierAnnouncementCaptionStillQuiet = silentAnswerText != nil && isKeepingQuiet
        let isEarlierAnnouncementStillBeingSaid = isCurrentAnswerJobAnnouncements
            && (isEarlierAnnouncementCaptionStillQuiet || localSpeechSynthesizer.hasQueuedSpeech)
        if !isEarlierAnnouncementStillBeingSaid {
            if isCurrentAnswerJobAnnouncements {
                silentAnswerText = nil
            }
            startNewAnswer()
            isCurrentAnswerJobAnnouncements = true
        }
        let saidSentence = SaidSentence(
            fullText: trimmedAnnouncementLine,
            textWhileAnotherAppMayHear: trimmedLineWhileAnotherAppMayHear?.isEmpty == false ? trimmedLineWhileAnotherAppMayHear : nil
        )
        sentencesOfCurrentAnswer.append(saidSentence)

        if isKeepingQuiet {
            isCurrentAnswerSilent = true
        }
        let usableText = mayAnotherAppHear ? saidSentence.textWhileAnotherAppMayHear : saidSentence.fullText
        guard let usableText else { return }
        announceToVoiceOver(usableText, priority: voiceOverPriority)
        titledSentenceLastPostedToVoiceOver = usableText == saidSentence.textWhileAnotherAppMayHear ? nil : saidSentence
        if isCurrentAnswerSilent {
            showSilentAnswerSoFar()
        } else if !NSWorkspace.shared.isVoiceOverEnabled {
            localSpeechSynthesizer.speak(usableText)
        }
    }

    /// Forgets the answer being said: the next sentence starts a new one,
    /// spoken or silent as quiet is then. Leaves the caption and speech to
    /// the caller.
    private func startNewAnswer() {
        sentencesOfCurrentAnswer = []
        isCurrentAnswerSilent = false
        isCurrentAnswerJobAnnouncements = false
    }

    // MARK: - Quiet

    private func updateKeepingQuiet(isKeepingQuiet newIsKeepingQuiet: Bool, mayAnotherAppHear newMayAnotherAppHear: Bool, microphoneUserNames: [String]) {
        let newQuietStatusLine = newIsKeepingQuiet
            ? MicrophoneUserDisplayName.quietStatusLine(forMicrophoneUserNames: microphoneUserNames)
            : nil
        if quietStatusLine != newQuietStatusLine {
            quietStatusLine = newQuietStatusLine
        }
        let didAnotherAppStartHearing = newMayAnotherAppHear && !mayAnotherAppHear
        mayAnotherAppHear = newMayAnotherAppHear
        // A titled line goes to VoiceOver, not the synthesizer, while
        // VoiceOver runs, so the speech stops below can't reach it: a
        // high-priority post of the line for a call interrupts the read.
        if didAnotherAppStartHearing, NSWorkspace.shared.isVoiceOverEnabled, let titledSentence = titledSentenceLastPostedToVoiceOver {
            titledSentenceLastPostedToVoiceOver = nil
            if let textWhileAnotherAppMayHear = titledSentence.textWhileAnotherAppMayHear {
                announceToVoiceOver(textWhileAnotherAppMayHear, priority: .high)
            }
        }
        guard newIsKeepingQuiet != isKeepingQuiet else {
            // Not going quiet (the setting is off, the overlay can't show
            // the caption, or only the monitor failed), but a meeting's
            // title may be playing into a call's microphone: that speech
            // stops. Its card still shows.
            if didAnotherAppStartHearing && localSpeechSynthesizer.hasQueuedSpeech && isSayingTextAnotherAppMayNotHear {
                localSpeechSynthesizer.stopSpeaking()
            }
            return
        }
        isKeepingQuiet = newIsKeepingQuiet
        print(newIsKeepingQuiet ? "🤫 Another app is using the microphone: answers are shown, not spoken" : "🔊 No other app is using the microphone: answers are spoken")

        // A call started while an answer is being spoken (or paused by a
        // push-to-talk press): the speech stops and the answer shows instead,
        // each sentence as it may be shown during a call (a meeting heads-up
        // without its title). The text is shown before stopping, so the
        // transient cursor's hide, which the stop schedules, already sees it.
        if newIsKeepingQuiet && localSpeechSynthesizer.hasQueuedSpeech {
            isCurrentAnswerSilent = true
            showSilentAnswerSoFar()
            localSpeechSynthesizer.stopSpeaking()
        }
    }

    /// Whether the current answer holds a sentence whose full words mustn't
    /// reach another app (a meeting heads-up's title).
    private var isSayingTextAnotherAppMayNotHear: Bool {
        sentencesOfCurrentAnswer.contains { saidSentence in
            saidSentence.textWhileAnotherAppMayHear != saidSentence.fullText
        }
    }

    /// The caption only shows while quiet, when another app uses the
    /// microphone, so it always uses the words another app may hear.
    private func showSilentAnswerSoFar() {
        let answerTextSoFar = sentencesOfCurrentAnswer.compactMap(\.textWhileAnotherAppMayHear).joined(separator: " ")
        guard !answerTextSoFar.isEmpty else { return }
        if silentAnswerText != answerTextSoFar {
            silentAnswerText = answerTextSoFar
        }
    }

    /// Silent answers' sentences are medium priority, read in turn; job
    /// announcements come with the priority `JobAnnouncer` picked.
    private func announceToVoiceOver(_ sentence: String, priority: NSAccessibilityPriorityLevel) {
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: sentence,
                .priority: priority.rawValue,
            ]
        )
    }

    // MARK: - Dismissing with a click

    /// Any mouse click hides the silent answer. Clicks in other apps reach
    /// the global monitor, clicks in OpenClicky's own panel or settings window
    /// the local one; neither consumes the click. Sentences of the same
    /// answer arriving afterwards show it again, with everything so far.
    private func startWatchingForClicks() {
        let clickEventMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clickEventMask) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.silentAnswerText = nil
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: clickEventMask) { [weak self] event in
            MainActor.assumeIsolated {
                self?.silentAnswerText = nil
            }
            return event
        }
    }

    private func stopWatchingForClicks() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
        }
        globalClickMonitor = nil
        localClickMonitor = nil
    }
}

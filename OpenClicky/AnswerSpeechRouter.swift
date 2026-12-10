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

    /// One sentence of the current answer: the words spoken, and the words
    /// that may be shown (and given to VoiceOver) while quiet. They differ
    /// only for a meeting heads-up, whose title is someone else's text the
    /// user may be sharing on screen during the call.
    private struct SaidSentence {
        let spokenText: String
        let textShownWhileQuiet: String
    }

    /// Every sentence said since the last `stopSaying`, spoken or not, so a
    /// call starting mid-answer can show the whole answer so far, each
    /// sentence as it may be shown.
    private var sentencesOfCurrentAnswer: [SaidSentence] = []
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
        keepingQuietCancellable = $isQuietDuringCallsEnabled
            .combineLatest(microphoneUseMonitor.$microphoneUseState, microphoneUseMonitor.$microphoneUserNames, canOverlayShowSilentAnswer)
            .sink { [weak self] isQuietDuringCallsEnabled, microphoneUseState, microphoneUserNames, canOverlayShowSilentAnswer in
                self?.updateKeepingQuiet(
                    isKeepingQuiet: isQuietDuringCallsEnabled
                        && microphoneUseState.isAnotherProcessUsingMicrophone
                        && canOverlayShowSilentAnswer,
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
        sentencesOfCurrentAnswer.append(SaidSentence(spokenText: trimmedSentence, textShownWhileQuiet: trimmedSentence))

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
    /// `lineWithoutDetails` (a meeting heads-up's line with no title or
    /// location) replaces the line wherever it would be shown or given to
    /// VoiceOver while quiet: now, and if a call starts while the line is
    /// still being spoken.
    func announceJobUpdate(_ announcementLine: String, lineWithoutDetails: String?, voiceOverPriority: NSAccessibilityPriorityLevel) {
        let trimmedAnnouncementLine = announcementLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAnnouncementLine.isEmpty else { return }
        let trimmedLineWithoutDetails = lineWithoutDetails?.trimmingCharacters(in: .whitespacesAndNewlines)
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
            spokenText: trimmedAnnouncementLine,
            textShownWhileQuiet: trimmedLineWithoutDetails.flatMap { $0.isEmpty ? nil : $0 } ?? trimmedAnnouncementLine
        )
        sentencesOfCurrentAnswer.append(saidSentence)

        if isKeepingQuiet {
            isCurrentAnswerSilent = true
        }
        if isCurrentAnswerSilent {
            announceToVoiceOver(saidSentence.textShownWhileQuiet, priority: voiceOverPriority)
            showSilentAnswerSoFar()
        } else {
            announceToVoiceOver(saidSentence.spokenText, priority: voiceOverPriority)
            if !NSWorkspace.shared.isVoiceOverEnabled {
                localSpeechSynthesizer.speak(saidSentence.spokenText)
            }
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

    private func updateKeepingQuiet(isKeepingQuiet newIsKeepingQuiet: Bool, microphoneUserNames: [String]) {
        let newQuietStatusLine = newIsKeepingQuiet
            ? MicrophoneUserDisplayName.quietStatusLine(forMicrophoneUserNames: microphoneUserNames)
            : nil
        if quietStatusLine != newQuietStatusLine {
            quietStatusLine = newQuietStatusLine
        }
        guard newIsKeepingQuiet != isKeepingQuiet else { return }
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

    private func showSilentAnswerSoFar() {
        let answerTextSoFar = sentencesOfCurrentAnswer.map(\.textShownWhileQuiet).joined(separator: " ")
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

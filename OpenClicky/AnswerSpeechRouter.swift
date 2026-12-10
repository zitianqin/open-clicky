//
//  AnswerSpeechRouter.swift
//  OpenClicky
//
//  The one place an answer's sentences (and spoken error messages) leave
//  CompanionManager: spoken aloud normally, shown on screen instead while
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

    /// Every sentence said since the last `stopSaying`, spoken or not, so a
    /// call starting mid-answer can show the whole answer so far.
    private var sentencesOfCurrentAnswer: [String] = []
    /// True once the current answer went silent; see the class comment.
    private var isCurrentAnswerSilent = false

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
        sentencesOfCurrentAnswer.append(trimmedSentence)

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
        announceToVoiceOver(trimmedSentence)
    }

    /// Stops speech and takes the silent answer off screen: the next
    /// interaction (or quitting) has replaced the answer.
    func stopSaying() {
        sentencesOfCurrentAnswer = []
        isCurrentAnswerSilent = false
        silentAnswerText = nil
        localSpeechSynthesizer.stopSpeaking()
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
        // push-to-talk press): the speech stops and the answer shows instead.
        // The text is shown before stopping, so the transient cursor's hide,
        // which the stop schedules, already sees it.
        if newIsKeepingQuiet && localSpeechSynthesizer.hasQueuedSpeech {
            isCurrentAnswerSilent = true
            showSilentAnswerSoFar()
            localSpeechSynthesizer.stopSpeaking()
        }
    }

    private func showSilentAnswerSoFar() {
        let answerTextSoFar = sentencesOfCurrentAnswer.joined(separator: " ")
        if silentAnswerText != answerTextSoFar {
            silentAnswerText = answerTextSoFar
        }
    }

    private func announceToVoiceOver(_ sentence: String) {
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: sentence,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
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

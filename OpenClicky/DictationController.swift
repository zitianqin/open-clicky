//
//  DictationController.swift
//  OpenClicky
//
//  Dictate anywhere: hold the dictation shortcut, speak, let go, and the
//  transcript is typed into the field that was focused at the press. The
//  agent is never asked. Owns the behaviour of a dictation press, so
//  CompanionManager only routes the shortcut's gestures here.
//

import AppKit
import Combine
import OpenClickyCore

@MainActor
final class DictationController: ObservableObject {
    /// True from a press that starts dictating until its text is typed,
    /// copied or thrown away. The cursor shows the dictation waveform
    /// meanwhile, and push to talk waits.
    @Published private(set) var isDictating = false

    /// One line shown by the cursor: a refusal ("Can't dictate into password
    /// fields"), the clipboard fallback ("Copied. Press ⌘V to paste") or a
    /// failure. Cleared after `overlayNoticeDisplayDuration`, or by the next
    /// press.
    @Published private(set) var overlayNoticeText: String?

    /// Long enough to read a line of about six words twice at a glance,
    /// short enough to be gone before the user's next sentence.
    private static let overlayNoticeDisplayDuration: Duration = .seconds(3)

    private let buddyDictationManager: BuddyDictationManager
    private let textInsertionService = TextInsertionService()
    /// Ends OpenClicky's own speech and answer before the microphone
    /// starts, so it doesn't hear itself (CompanionManager). CompanionManager
    /// shows the cursor itself while `isBusy`.
    private let prepareForDictationPress: () -> Void

    /// What had focus at the press of the dictation in progress.
    private var focusedFieldAtPress: FocusedFieldAtPress?
    /// True from a press that started dictating until it ends (held,
    /// tapped or cancelled). A press that was refused, or ignored because a
    /// recording was still finishing, leaves it false, so its end is ignored.
    private var isDictationPressInProgress = false
    /// Why listening failed during the press, kept until the press ends:
    /// only a hold shows it; a tap or a cancelled press drops it silently.
    private var listeningFailureAwaitingPressEnd: DictationStartFailure?
    private var pendingDictationStartTask: Task<Void, Never>?
    private var insertionTask: Task<Void, Never>?
    private var overlayNoticeDismissTask: Task<Void, Never>?

    init(buddyDictationManager: BuddyDictationManager, prepareForDictationPress: @escaping () -> Void) {
        self.buddyDictationManager = buddyDictationManager
        self.prepareForDictationPress = prepareForDictationPress
    }

    /// True while dictating or while a notice is on screen: the cursor must
    /// stay for either.
    var isBusy: Bool {
        isDictating || overlayNoticeText != nil
    }

    /// Changes whenever `isBusy` may have.
    var busyStatePublisher: AnyPublisher<Bool, Never> {
        $isDictating
            .combineLatest($overlayNoticeText)
            .map { isDictating, overlayNoticeText in isDictating || overlayNoticeText != nil }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// A gesture of the dictation shortcut. A double tap is a press for now
    /// (hands-free dictation will start from it), and a tap is a hold too
    /// short to have said anything, so it's discarded.
    func handleDictationGesture(_ shortcutGesture: ShortcutGesture) {
        switch shortcutGesture {
        case .pressBegan, .doubleTapped:
            beginDictationPress()
        case .holdConfirmed:
            finishDictationPress()
        case .tapped, .cancelled:
            discardDictationPress()
        }
    }

    /// Stops everything at once, for quitting or losing Accessibility.
    func cancelDictation() {
        isDictationPressInProgress = false
        listeningFailureAwaitingPressEnd = nil
        pendingDictationStartTask?.cancel()
        pendingDictationStartTask = nil
        insertionTask?.cancel()
        insertionTask = nil
        textInsertionService.cancel()
        if isDictating {
            buddyDictationManager.cancelCurrentDictation(preserveDraftText: false)
        }
        focusedFieldAtPress = nil
        isDictating = false
    }

    // MARK: - The press

    /// Reads what has focus, then starts listening at once (no delay before
    /// a hold is heard). A password field is refused without listening.
    private func beginDictationPress() {
        // Push to talk or an earlier dictation may still be finishing its
        // transcript; the microphone has one owner at a time.
        guard !isDictating, !buddyDictationManager.isDictationInProgress else { return }
        dismissOverlayNotice()

        let focusedFieldAtPress = textInsertionService.focusedFieldAtPress()
        if case .passwordField = focusedFieldAtPress {
            showOverlayNotice("Can't dictate into password fields")
            return
        }

        prepareForDictationPress()
        self.focusedFieldAtPress = focusedFieldAtPress
        isDictationPressInProgress = true
        listeningFailureAwaitingPressEnd = nil
        isDictating = true

        pendingDictationStartTask?.cancel()
        // Captures self weakly like the callbacks inside it, so a recording
        // that outlives the controller doesn't keep it alive.
        pendingDictationStartTask = Task { [weak self, buddyDictationManager] in
            await buddyDictationManager.startPushToTalkFromKeyboardShortcut(
                currentDraftText: "",
                updateDraftText: { _ in
                    // Partial transcripts get revised, so only the final
                    // one is typed (one paste, one undo step).
                },
                submitDraftText: { [weak self] finalTranscript in
                    self?.insertFinalTranscript(finalTranscript)
                },
                reportDictationStartFailure: { [weak self] dictationStartFailure in
                    self?.listeningFailed(dictationStartFailure)
                },
                reportNothingHeard: { [weak self] in
                    self?.endDictation()
                }
            )
        }
    }

    /// The user let go after holding: from now on a key press or a change
    /// of focus sends the text to the clipboard instead, and the paste waits
    /// for every modifier to be let go.
    private func finishDictationPress() {
        guard isDictationPressInProgress else { return }
        isDictationPressInProgress = false
        let listeningFailureDuringPress = listeningFailureAwaitingPressEnd
        listeningFailureAwaitingPressEnd = nil

        textInsertionService.startWatchingKeyboard()
        // A release before recording began (still asking for permission)
        // leaves no session to finish.
        pendingDictationStartTask?.cancel()
        pendingDictationStartTask = nil
        buddyDictationManager.stopPushToTalkFromKeyboardShortcut()

        if let listeningFailureDuringPress {
            showListeningFailure(listeningFailureDuringPress)
            endDictation()
        } else if !buddyDictationManager.isFinalizingTranscript {
            // Nothing was recording, so no transcript or report will come.
            endDictation()
        }
    }

    /// A tap is too short to have said anything, and a cancelled press was
    /// part of another shortcut (or another purpose's press won): whatever
    /// was recorded is thrown away without a word.
    private func discardDictationPress() {
        guard isDictationPressInProgress else { return }
        isDictationPressInProgress = false
        listeningFailureAwaitingPressEnd = nil
        pendingDictationStartTask?.cancel()
        pendingDictationStartTask = nil
        buddyDictationManager.cancelCurrentDictation(preserveDraftText: false)
        endDictation()
    }

    /// Listening couldn't start, or stopped. During the press it waits for
    /// the press to end (see `listeningFailureAwaitingPressEnd`; the first
    /// one is kept); after the release it's shown at once.
    private func listeningFailed(_ dictationStartFailure: DictationStartFailure) {
        guard isDictationPressInProgress else {
            guard isDictating else { return }
            showListeningFailure(dictationStartFailure)
            endDictation()
            return
        }
        if listeningFailureAwaitingPressEnd == nil {
            listeningFailureAwaitingPressEnd = dictationStartFailure
        }
    }

    // MARK: - Typing the transcript

    private func insertFinalTranscript(_ finalTranscript: String) {
        guard isDictating, let focusedFieldAtPress else { return }
        insertionTask = Task { [weak self, textInsertionService] in
            let dictationInsertionOutcome = await textInsertionService.insert(finalTranscript, into: focusedFieldAtPress)
            guard let self, !Task.isCancelled else { return }
            self.showNotice(for: dictationInsertionOutcome)
            self.insertionTask = nil
            self.endDictation()
        }
    }

    private func showNotice(for dictationInsertionOutcome: DictationInsertionOutcome) {
        switch dictationInsertionOutcome {
        case .pasted, .nothingInserted:
            break
        case .copiedToClipboard(let pasteShortcutDisplayText):
            if let pasteShortcutDisplayText {
                showOverlayNotice("Copied. Press \(pasteShortcutDisplayText) to paste")
            } else {
                showOverlayNotice("Copied to the clipboard")
            }
        case .couldNotCopy:
            showOverlayNotice("Couldn't type or copy what you said")
        }
    }

    private func endDictation() {
        textInsertionService.cancel()
        focusedFieldAtPress = nil
        if isDictating {
            isDictating = false
        }
    }

    // MARK: - Notices

    private func showListeningFailure(_ dictationStartFailure: DictationStartFailure) {
        switch dictationStartFailure {
        case .microphoneOrSpeechRecognitionPermissionMissing:
            showOverlayNotice("Allow the microphone and speech recognition in the OpenClicky menu")
        case .onDeviceRecognitionUnavailable:
            showOverlayNotice("Turn on Dictation and download your language in System Settings")
        case .audioCaptureFailed:
            showOverlayNotice("Couldn't start the microphone")
        case .speechRecognitionFailed:
            showOverlayNotice("Speech recognition stopped while you were talking")
        }
    }

    /// Shows `noticeText` by the cursor and has VoiceOver read it, since the
    /// overlay itself can't be focused.
    private func showOverlayNotice(_ noticeText: String) {
        overlayNoticeText = noticeText
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: noticeText,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
        overlayNoticeDismissTask?.cancel()
        overlayNoticeDismissTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.overlayNoticeDisplayDuration)
            } catch {
                // Cancelled: a newer notice or press replaced this one.
                return
            }
            self?.dismissOverlayNotice()
        }
    }

    private func dismissOverlayNotice() {
        overlayNoticeDismissTask?.cancel()
        overlayNoticeDismissTask = nil
        if overlayNoticeText != nil {
            overlayNoticeText = nil
        }
    }
}

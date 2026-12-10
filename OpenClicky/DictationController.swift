//
//  DictationController.swift
//  OpenClicky
//
//  Dictate anywhere: hold the dictation shortcut, speak, let go, and the
//  transcript is typed into the field that was focused at the press. Or
//  double-tap it, speak with no key held, and tap it again to type the text
//  (hands-free). The agent is never asked. Owns the behaviour of a dictation
//  press, so CompanionManager only routes the shortcut's gestures here.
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

    /// True while hands-free dictation records with no key held: from the
    /// release of a double tap's second tap until the tap that ends it (or
    /// an interruption). The cursor shows the hands-free glyph meanwhile.
    @Published private(set) var isDictatingHandsFree = false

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
    /// Pauses OpenClicky's answer at the press, so the microphone doesn't
    /// hear it, and ends or resumes it once the press is confirmed or thrown
    /// away, the same way push to talk does (CompanionManager).
    /// CompanionManager shows the cursor itself while `isBusy`.
    private let updateAnswerInFlightForPress: (ShortcutPressStage) -> Void

    /// Reads what had focus at the press of the dictation in progress (for
    /// hands-free, the double tap's second press). It runs alongside the
    /// recording, so the insertion waits for it.
    private var focusedFieldAtPressTask: Task<FocusedFieldAtPress, Never>?
    /// The one record of where the dictation shortcut's presses have got to
    /// (hold, hands-free, the press that ends it); it decides what each
    /// gesture does.
    private var dictationGestureInterpreter = DictationGestureInterpreter()
    /// Ends hands-free dictation at `maximumHandsFreeDuration`.
    private var handsFreeMaximumDurationTask: Task<Void, Never>?
    /// The Mac going to sleep or the user's session being switched away
    /// ends hands-free dictation: nobody is there to tap it off, and the
    /// microphone would keep recording.
    private var systemSleepAndSessionSwitchCancellables: Set<AnyCancellable> = []
    /// Why listening failed during the press, kept until the press ends:
    /// only a hold shows it; a tap or a cancelled press drops it silently.
    private var listeningFailureAwaitingPressEnd: DictationStartFailure?
    private var pendingDictationStartTask: Task<Void, Never>?
    private var insertionTask: Task<Void, Never>?
    private var overlayNoticeDismissTask: Task<Void, Never>?

    init(buddyDictationManager: BuddyDictationManager, updateAnswerInFlightForPress: @escaping (ShortcutPressStage) -> Void) {
        self.buddyDictationManager = buddyDictationManager
        self.updateAnswerInFlightForPress = updateAnswerInFlightForPress
        // The dictation ends at ⌘V; a paste found unread at its deadline
        // is reported afterwards, through the same notices.
        textInsertionService.reportSettledPasteOutcome = { [weak self] dictationInsertionOutcome in
            guard let self else { return }
            // A newer dictation has begun since that ⌘V: its own paste is
            // about to replace the clipboard, so telling the user to ⌘V the
            // old transcript would paste the new one instead.
            guard !self.isDictating else { return }
            self.showNotice(for: dictationInsertionOutcome)
        }

        let workspaceNotificationCenter = NSWorkspace.shared.notificationCenter
        Publishers.Merge(
            workspaceNotificationCenter.publisher(for: NSWorkspace.willSleepNotification),
            workspaceNotificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)
        )
        // Posted on the main thread; the hop keeps the main actor's rules.
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.interruptHandsFreeDictation(because: .systemSleepOrSessionSwitch)
        }
        .store(in: &systemSleepAndSessionSwitchCancellables)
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

    /// A gesture of the dictation shortcut, interpreted by
    /// `DictationGestureInterpreter`: a hold types at the release, a double
    /// tap starts hands-free dictation and the next tap ends it.
    func handleDictationGesture(_ shortcutGesture: ShortcutGesture) {
        // Push to talk or an earlier dictation may still be finishing its
        // transcript; the microphone has one owner at a time.
        let isRecordingAvailable = !isDictating && !buddyDictationManager.isDictationInProgress
        guard let dictationCommand = dictationGestureInterpreter.command(
            for: shortcutGesture,
            isRecordingAvailable: isRecordingAvailable
        ) else { return }

        switch dictationCommand {
        case .startRecording:
            beginDictationPress()
        case .finishHold:
            finishDictationPress()
        case .confirmHandsFree:
            confirmHandsFreeDictation()
        case .finishHandsFree:
            finishHandsFreeDictation()
        case .discardRecording:
            throwAwayRecording()
        }
    }

    /// Push to talk was pressed during hands-free dictation: the dictation
    /// ends and what was heard is typed, as with the stopping tap (the
    /// words are the user's, and the paste waits for that press's keys to
    /// be let go and still checks the field). The press itself doesn't
    /// start push to talk, since the microphone is still finishing the
    /// dictation's transcript; the user presses again to talk. Returns
    /// whether hands-free dictation was running, so the press stops there.
    func endHandsFreeDictationForPushToTalk() -> Bool {
        interruptHandsFreeDictation(because: .pushToTalkPressed)
    }

    /// Stops everything at once, for quitting or losing Accessibility.
    func cancelDictation() {
        dictationGestureInterpreter.dictationEnded()
        endHandsFreeState()
        listeningFailureAwaitingPressEnd = nil
        pendingDictationStartTask?.cancel()
        pendingDictationStartTask = nil
        insertionTask?.cancel()
        insertionTask = nil
        textInsertionService.cancel()
        textInsertionService.settleUnsettledPasteNow()
        if isDictating {
            buddyDictationManager.cancelCurrentDictation(preserveDraftText: false)
        }
        focusedFieldAtPressTask?.cancel()
        focusedFieldAtPressTask = nil
        isDictating = false
    }

    // MARK: - The press

    /// Starts listening at once (no delay before a hold is heard), then
    /// reads what has focus alongside it, so a slow app's Accessibility
    /// answers can't cut off the first words. A password field throws the
    /// recording away and is refused.
    private func beginDictationPress() {
        dismissOverlayNotice()

        updateAnswerInFlightForPress(.began)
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

        focusedFieldAtPressTask = Task { [weak self, textInsertionService] in
            let focusedFieldAtPress = await textInsertionService.readFocusedFieldAtPress()
            if case .passwordField = focusedFieldAtPress, !Task.isCancelled {
                self?.refuseDictationIntoPasswordField()
            }
            return focusedFieldAtPress
        }
    }

    /// The user let go after holding: from now on a key press or a change
    /// of focus sends the text to the clipboard instead, and the paste waits
    /// for every modifier to be let go.
    private func finishDictationPress() {
        let listeningFailureDuringPress = listeningFailureAwaitingPressEnd
        listeningFailureAwaitingPressEnd = nil

        updateAnswerInFlightForPress(.confirmed)
        stopRecordingAndTypeWhatWasHeard(listeningFailureDuringPress: listeningFailureDuringPress)
    }

    /// From now on a key press or a change of focus sends the text to the
    /// clipboard instead, and the paste waits for every modifier to be let
    /// go.
    private func stopRecordingAndTypeWhatWasHeard(listeningFailureDuringPress: DictationStartFailure?) {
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

    /// The double tap's second tap was let go: the answer it paused ends,
    /// as for a hold, and the recording carries on with no key held until
    /// the next tap, `maximumHandsFreeDuration` or an interruption.
    private func confirmHandsFreeDictation() {
        let listeningFailureDuringPress = listeningFailureAwaitingPressEnd
        listeningFailureAwaitingPressEnd = nil
        updateAnswerInFlightForPress(.confirmed)

        if let listeningFailureDuringPress {
            // Nothing is recording, so there is nothing to wait for.
            pendingDictationStartTask?.cancel()
            pendingDictationStartTask = nil
            buddyDictationManager.cancelCurrentDictation(preserveDraftText: false)
            showListeningFailure(listeningFailureDuringPress)
            endDictation()
            return
        }

        isDictatingHandsFree = true
        announceToVoiceOver("Dictating hands-free. Tap the shortcut again to finish.")
        handsFreeMaximumDurationTask?.cancel()
        handsFreeMaximumDurationTask = Task { [weak self] in
            do {
                try await Task.sleep(for: DictationGestureInterpreter.maximumHandsFreeDuration)
            } catch {
                // Cancelled: hands-free dictation ended before its limit.
                return
            }
            self?.interruptHandsFreeDictation(because: .maximumDurationReached)
        }
    }

    /// The tap that ends hands-free dictation was let go, or an
    /// interruption ended it: the recording stops and what was heard is
    /// typed into the field focused at the start.
    private func finishHandsFreeDictation() {
        endHandsFreeState()
        stopRecordingAndTypeWhatWasHeard(listeningFailureDuringPress: nil)
    }

    /// Ends hands-free dictation for `handsFreeDictationInterruption`, with
    /// a notice when the user may not know why it stopped. Returns whether
    /// it was running.
    @discardableResult
    private func interruptHandsFreeDictation(because handsFreeDictationInterruption: HandsFreeDictationInterruption) -> Bool {
        guard dictationGestureInterpreter.command(for: handsFreeDictationInterruption) == .finishHandsFree else {
            return false
        }
        finishHandsFreeDictation()
        switch handsFreeDictationInterruption {
        case .maximumDurationReached:
            let maximumDurationText = DictationGestureInterpreter.maximumHandsFreeDuration
                .formatted(.units(allowed: [.minutes], width: .wide))
            showOverlayNotice("Hands-free dictation stops after \(maximumDurationText)")
        case .pushToTalkPressed, .systemSleepOrSessionSwitch:
            // The user pressed push to talk, or isn't there to read it.
            break
        }
        return true
    }

    private func endHandsFreeState() {
        handsFreeMaximumDurationTask?.cancel()
        handsFreeMaximumDurationTask = nil
        if isDictatingHandsFree {
            isDictatingHandsFree = false
        }
    }

    /// True while a press that paused the answer in flight is held and not
    /// yet confirmed (a hold, or a double tap's second press): ending the
    /// dictation then lets that answer carry on.
    private var isAnswerPausedByUnconfirmedPress: Bool {
        switch dictationGestureInterpreter.phase {
        case .holdPressInProgress, .handsFreeStartPressInProgress:
            return true
        case .notDictating, .handsFree, .handsFreeEndPressInProgress:
            return false
        }
    }

    /// The field focused at the press is a password field, which may only
    /// be known after the release: whatever was recorded is thrown away, and
    /// the user is told why.
    private func refuseDictationIntoPasswordField() {
        guard isDictating else { return }
        throwAwayRecording()
        showOverlayNotice("Can't dictate into password fields")
    }

    /// Ends the dictation without typing anything. During the press, the
    /// answer it paused carries on; after the release, that answer has
    /// already ended.
    private func throwAwayRecording() {
        if isAnswerPausedByUnconfirmedPress {
            updateAnswerInFlightForPress(.discarded)
        }
        listeningFailureAwaitingPressEnd = nil
        pendingDictationStartTask?.cancel()
        pendingDictationStartTask = nil
        insertionTask?.cancel()
        insertionTask = nil
        buddyDictationManager.cancelCurrentDictation(preserveDraftText: false)
        endDictation()
    }

    /// Listening couldn't start, or stopped. During a press that hasn't
    /// been confirmed it waits for the press to end (see
    /// `listeningFailureAwaitingPressEnd`; the first one is kept); after the
    /// release, or during hands-free dictation, it's shown at once.
    private func listeningFailed(_ dictationStartFailure: DictationStartFailure) {
        guard isAnswerPausedByUnconfirmedPress else {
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
        guard isDictating, let focusedFieldAtPressTask else { return }
        insertionTask = Task { [weak self, textInsertionService] in
            let focusedFieldAtPress = await focusedFieldAtPressTask.value
            // A password field was refused when it was read.
            if case .passwordField = focusedFieldAtPress { return }
            guard !Task.isCancelled else { return }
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
        dictationGestureInterpreter.dictationEnded()
        endHandsFreeState()
        textInsertionService.cancel()
        focusedFieldAtPressTask?.cancel()
        focusedFieldAtPressTask = nil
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
        announceToVoiceOver(noticeText)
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

    /// The overlay can't be focused, so what it shows is read out this way.
    private func announceToVoiceOver(_ announcementText: String) {
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: announcementText,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    private func dismissOverlayNotice() {
        overlayNoticeDismissTask?.cancel()
        overlayNoticeDismissTask = nil
        if overlayNoticeText != nil {
            overlayNoticeText = nil
        }
    }
}

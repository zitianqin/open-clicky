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
    /// After a tap, throws its recording away once the double-tap interval
    /// passes with no second press (`DictationCommand.awaitSecondTap`).
    private var secondTapDeadlineTask: Task<Void, Never>?
    /// The deadline `secondTapDeadlineTask` is waiting for.
    private var secondTapDeadlineIdentifier: UUID?
    /// True when the text should go to the clipboard without a paste: the
    /// user left the Mac (sleep, a user switch, the screen locking) during
    /// hands-free dictation.
    private var isCopyingInsteadOfPasting = false
    /// Locking the screen ends hands-free dictation (see
    /// `screenLockedNotificationName`).
    private var screenLockedCancellable: AnyCancellable?

    /// Posted by macOS to the distributed notification center when the
    /// screen locks. It isn't documented, but it has been posted by every
    /// macOS for well over a decade and apps rely on it. If a future macOS
    /// stops posting it, nothing breaks: hands-free dictation then runs on
    /// until its tap, push to talk, sleep or `maximumHandsFreeDuration`.
    private static let screenLockedNotificationName = Notification.Name("com.apple.screenIsLocked")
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

        screenLockedCancellable = DistributedNotificationCenter.default()
            .publisher(for: Self.screenLockedNotificationName)
            // Distributed notifications arrive on the main thread; the hop
            // keeps the main actor's rules.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.interruptHandsFreeDictation(because: .screenLocked)
            }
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
        let dictationCommands = dictationGestureInterpreter.commands(
            for: shortcutGesture,
            isRecordingAvailable: isRecordingAvailable
        )
        for dictationCommand in dictationCommands {
            carryOut(dictationCommand)
        }
    }

    private func carryOut(_ dictationCommand: DictationCommand) {
        switch dictationCommand {
        case .startRecording:
            beginDictationPress()
        case .awaitSecondTap:
            armSecondTapDeadline()
        case .keepRecordingForHandsFree:
            secondTapDeadlineTask?.cancel()
            secondTapDeadlineTask = nil
        case .finishHold:
            finishDictationPress()
        case .confirmHandsFree:
            confirmHandsFreeDictation()
        case .finishHandsFree:
            finishHandsFreeDictation(isCopyingInsteadOfPasting: false)
        case .finishHandsFreeToClipboard:
            finishHandsFreeDictation(isCopyingInsteadOfPasting: true)
        case .discardRecording:
            // The interpreter only discards presses that weren't confirmed,
            // so the answer they paused carries on.
            throwAwayRecording(resumingPausedAnswer: true)
        }
    }

    /// Push to talk was pressed. During hands-free dictation the dictation
    /// ends and what was heard is typed, as with the stopping tap (the
    /// words are the user's, and the paste waits for that press's keys to
    /// be let go and still checks the field); the press itself doesn't
    /// start push to talk, since the microphone is still finishing the
    /// dictation's transcript, so the user presses again to talk. A tap
    /// waiting for its second tap is thrown away at once, which frees the
    /// microphone for this press. Returns whether the press stops there.
    func yieldMicrophoneToPushToTalk() -> Bool {
        let wasHandsFree = dictationGestureInterpreter.isHandsFree
        interruptHandsFreeDictation(because: .pushToTalkPressed)
        return wasHandsFree
    }

    /// Stops everything at once, for quitting or losing Accessibility.
    func cancelDictation() {
        dictationGestureInterpreter.dictationEnded()
        endHandsFreeState()
        secondTapDeadlineTask?.cancel()
        secondTapDeadlineTask = nil
        isCopyingInsteadOfPasting = false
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
        buddyDictationManager.keepHeardTextIfRecordingStops()
        // A few words only: on built-in speakers VoiceOver's voice reaches
        // the microphone and would be typed into the text.
        announceToVoiceOver("Hands-free")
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
    /// typed into the field focused at the start, or only copied when
    /// `isCopyingInsteadOfPasting` (the user left the Mac).
    private func finishHandsFreeDictation(isCopyingInsteadOfPasting: Bool) {
        endHandsFreeState()
        self.isCopyingInsteadOfPasting = isCopyingInsteadOfPasting
        stopRecordingAndTypeWhatWasHeard(listeningFailureDuringPress: nil)
    }

    /// Ends hands-free dictation (or throws away a tap waiting for its
    /// second tap) for `handsFreeDictationInterruption`, with a notice when
    /// the user may not know why it stopped.
    private func interruptHandsFreeDictation(because handsFreeDictationInterruption: HandsFreeDictationInterruption) {
        guard let dictationCommand = dictationGestureInterpreter.command(for: handsFreeDictationInterruption) else { return }
        carryOut(dictationCommand)
        guard dictationCommand == .finishHandsFree, handsFreeDictationInterruption == .maximumDurationReached else { return }
        let maximumDurationText = DictationGestureInterpreter.maximumHandsFreeDuration
            .formatted(.units(allowed: [.minutes], width: .wide))
        showOverlayNotice("Hands-free dictation stops after \(maximumDurationText)")
    }

    /// After a tap, waits one double-tap interval for a second press. The
    /// interval is the user's double-click speed, read now, as the gesture
    /// detector reads it at the next press; it measures from this release
    /// just as the detector does.
    private func armSecondTapDeadline() {
        let doubleTapInterval = NSEvent.doubleClickInterval
        secondTapDeadlineTask?.cancel()
        // Marks this deadline, so a stale one waking after a newer one was
        // armed can't clear or act for it.
        let secondTapDeadlineIdentifier = UUID()
        self.secondTapDeadlineIdentifier = secondTapDeadlineIdentifier
        secondTapDeadlineTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(doubleTapInterval))
            } catch {
                // Cancelled: the second press came, or the dictation ended.
                return
            }
            // Cancelled after the sleep ended but before this ran.
            guard !Task.isCancelled, let self, self.secondTapDeadlineIdentifier == secondTapDeadlineIdentifier else { return }
            self.secondTapDeadlineTask = nil
            if let dictationCommand = self.dictationGestureInterpreter.secondTapDeadlinePassed() {
                self.carryOut(dictationCommand)
            }
        }
    }

    private func endHandsFreeState() {
        handsFreeMaximumDurationTask?.cancel()
        handsFreeMaximumDurationTask = nil
        if isDictatingHandsFree {
            isDictatingHandsFree = false
        }
    }

    /// The field focused at the press is a password field, which may only
    /// be known after the release: whatever was recorded is thrown away, and
    /// the user is told why.
    private func refuseDictationIntoPasswordField() {
        guard isDictating else { return }
        throwAwayRecording(resumingPausedAnswer: dictationGestureInterpreter.isAnswerPausedByUnconfirmedPress)
        showOverlayNotice("Can't dictate into password fields")
    }

    /// Ends the dictation without typing anything. When a press paused the
    /// answer and wasn't confirmed, that answer carries on; once confirmed,
    /// it has already ended.
    private func throwAwayRecording(resumingPausedAnswer: Bool) {
        if resumingPausedAnswer {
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
        // Hands-free: the recording stopped under it, and what was heard
        // before is already being typed (`insertFinalTranscript`), so only
        // why it stopped is left to say.
        if insertionTask != nil {
            showListeningFailure(dictationStartFailure)
            return
        }
        guard dictationGestureInterpreter.isAnswerPausedByUnconfirmedPress else {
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
        if dictationGestureInterpreter.isHandsFree {
            // The recording stopped under hands-free dictation (the
            // microphone went away, or recognition failed), and what was
            // heard came here before the failure: it's typed like a tap's,
            // and the keyboard watch starts now, as at a tap.
            dictationGestureInterpreter.dictationEnded()
            endHandsFreeState()
            textInsertionService.startWatchingKeyboard()
        }
        let isCopyingInsteadOfPasting = isCopyingInsteadOfPasting
        insertionTask = Task { [weak self, textInsertionService] in
            let focusedFieldAtPress = await focusedFieldAtPressTask.value
            // A password field was refused when it was read.
            if case .passwordField = focusedFieldAtPress { return }
            guard !Task.isCancelled else { return }
            let dictationInsertionOutcome = isCopyingInsteadOfPasting
                ? textInsertionService.copyBecauseTheUserLeftTheMac(finalTranscript)
                : await textInsertionService.insert(finalTranscript, into: focusedFieldAtPress)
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
        secondTapDeadlineTask?.cancel()
        secondTapDeadlineTask = nil
        isCopyingInsteadOfPasting = false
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

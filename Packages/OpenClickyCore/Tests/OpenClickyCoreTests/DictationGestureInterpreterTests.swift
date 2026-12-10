import Testing
@testable import OpenClickyCore

struct DictationGestureInterpreterTests {
    private func commands(
        for shortcutGestures: [ShortcutGesture],
        isRecordingAvailable: Bool = true,
        interpreter: inout DictationGestureInterpreter
    ) -> [[DictationCommand]] {
        shortcutGestures.map { shortcutGesture in
            interpreter.commands(for: shortcutGesture, isRecordingAvailable: isRecordingAvailable)
        }
    }

    // The detector's sequence for a double tap, ending with hands-free running.
    private func startHandsFree(_ interpreter: inout DictationGestureInterpreter) {
        _ = commands(for: [.pressBegan, .tapped, .doubleTapped, .tapped], interpreter: &interpreter)
        #expect(interpreter.phase == .handsFree)
    }

    // MARK: - Hold

    @Test func aHoldRecordsAndTypesAtTheRelease() {
        var interpreter = DictationGestureInterpreter()
        #expect(commands(for: [.pressBegan, .holdConfirmed], interpreter: &interpreter) == [[.startRecording], [.finishHold]])
        #expect(interpreter.phase == .notDictating)
    }

    @Test func aCancelledPressIsThrownAway() {
        var interpreter = DictationGestureInterpreter()
        #expect(commands(for: [.pressBegan, .cancelled], interpreter: &interpreter) == [[.startRecording], [.discardRecording]])
    }

    @Test func aPressWhileTheMicrophoneIsBusyIsIgnoredWithItsEnd() {
        var interpreter = DictationGestureInterpreter()
        #expect(commands(for: [.pressBegan, .holdConfirmed], isRecordingAvailable: false, interpreter: &interpreter) == [[], []])
        #expect(commands(for: [.doubleTapped, .tapped], isRecordingAvailable: false, interpreter: &interpreter) == [[], []])
        #expect(interpreter.phase == .notDictating)
    }

    // MARK: - The gap between taps

    // A lone tap keeps recording, with the answer paused, until the deadline throws it away.
    @Test func aTapWaitsForTheDeadlineBeforeItIsThrownAway() {
        var interpreter = DictationGestureInterpreter()
        #expect(commands(for: [.pressBegan, .tapped], interpreter: &interpreter) == [[.startRecording], [.awaitSecondTap]])
        #expect(interpreter.isAnswerPausedByUnconfirmedPress)
        #expect(interpreter.secondTapDeadlinePassed() == .discardRecording)
        #expect(interpreter.phase == .notDictating)
        #expect(!interpreter.isAnswerPausedByUnconfirmedPress)
        // Only once.
        #expect(interpreter.secondTapDeadlinePassed() == nil)
    }

    // The second press cancels the deadline and carries the first tap's recording on,
    // so the answer isn't heard between the taps.
    @Test func theSecondPressKeepsTheFirstTapsRecording() {
        var interpreter = DictationGestureInterpreter()
        let doubleTap = commands(for: [.pressBegan, .tapped, .doubleTapped], interpreter: &interpreter)
        #expect(doubleTap == [[.startRecording], [.awaitSecondTap], [.keepRecordingForHandsFree]])
        #expect(interpreter.isAnswerPausedByUnconfirmedPress)
        // The deadline firing late, after the second press, changes nothing.
        #expect(interpreter.secondTapDeadlinePassed() == nil)
        #expect(interpreter.phase == .handsFreeStartPressInProgress)
    }

    // The detector judged the press too late for a double tap before the deadline fired.
    @Test func aLatePressBeforeTheDeadlineStartsAFreshHold() {
        var interpreter = DictationGestureInterpreter()
        _ = commands(for: [.pressBegan, .tapped], interpreter: &interpreter)
        #expect(commands(for: [.pressBegan], isRecordingAvailable: false, interpreter: &interpreter) == [[.discardRecording, .startRecording]])
        #expect(interpreter.phase == .holdPressInProgress)
    }

    // A double tap that arrives after its deadline passed starts recording afresh.
    @Test func aDoubleTapAfterTheDeadlineStartsAfresh() {
        var interpreter = DictationGestureInterpreter()
        _ = commands(for: [.pressBegan, .tapped], interpreter: &interpreter)
        _ = interpreter.secondTapDeadlinePassed()
        #expect(commands(for: [.doubleTapped, .tapped], interpreter: &interpreter) == [[.startRecording], [.confirmHandsFree]])
    }

    // MARK: - Hands-free

    @Test func aDoubleTapStartsHandsFreeAndATapEndsIt() {
        var interpreter = DictationGestureInterpreter()
        let secondTap = commands(for: [.pressBegan, .tapped, .doubleTapped, .tapped], interpreter: &interpreter)
        #expect(secondTap == [[.startRecording], [.awaitSecondTap], [.keepRecordingForHandsFree], [.confirmHandsFree]])
        #expect(interpreter.isHandsFree)
        #expect(!interpreter.isAnswerPausedByUnconfirmedPress)

        let stoppingTap = commands(for: [.pressBegan, .tapped], interpreter: &interpreter)
        #expect(stoppingTap == [[], [.finishHandsFree]])
        #expect(interpreter.phase == .notDictating)
    }

    @Test func holdingTheStoppingPressStillEndsHandsFree() {
        var interpreter = DictationGestureInterpreter()
        startHandsFree(&interpreter)
        #expect(commands(for: [.pressBegan, .holdConfirmed], interpreter: &interpreter) == [[], [.finishHandsFree]])
    }

    // Another app's shortcut typed over the dictation modifiers isn't a stop.
    @Test func aCancelledPressDuringHandsFreeKeepsItRunning() {
        var interpreter = DictationGestureInterpreter()
        startHandsFree(&interpreter)
        #expect(commands(for: [.pressBegan, .cancelled], interpreter: &interpreter) == [[], []])
        #expect(interpreter.phase == .handsFree)
    }

    // A user who holds the second press and talks expects the text at the release.
    @Test func holdingTheSecondPressOfADoubleTapIsAHold() {
        var interpreter = DictationGestureInterpreter()
        _ = commands(for: [.pressBegan, .tapped, .doubleTapped], interpreter: &interpreter)
        #expect(commands(for: [.holdConfirmed], interpreter: &interpreter) == [[.finishHold]])
        #expect(!interpreter.isHandsFree)
    }

    @Test func aCancelledSecondPressIsThrownAway() {
        var interpreter = DictationGestureInterpreter()
        _ = commands(for: [.pressBegan, .tapped, .doubleTapped], interpreter: &interpreter)
        #expect(commands(for: [.cancelled], interpreter: &interpreter) == [[.discardRecording]])
    }

    // MARK: - Interruptions

    // Leaving the Mac (sleep, user switch, lock) copies instead of pasting.
    @Test func interruptionsTypeWhatWasHeardOrCopyItWhenTheUserLeaves() {
        let expectedCommands: [(HandsFreeDictationInterruption, DictationCommand)] = [
            (.maximumDurationReached, .finishHandsFree),
            (.pushToTalkPressed, .finishHandsFree),
            (.systemSleepOrSessionSwitch, .finishHandsFreeToClipboard),
            (.screenLocked, .finishHandsFreeToClipboard),
        ]
        for (interruption, expectedCommand) in expectedCommands {
            var interpreter = DictationGestureInterpreter()
            startHandsFree(&interpreter)
            #expect(interpreter.command(for: interruption) == expectedCommand)
            #expect(interpreter.phase == .notDictating)
            // Only once.
            #expect(interpreter.command(for: interruption) == nil)
        }
    }

    // An interruption during the stopping press ends it; that press's release then does nothing.
    @Test func anInterruptionDuringTheStoppingPressEndsHandsFreeOnce() {
        var interpreter = DictationGestureInterpreter()
        startHandsFree(&interpreter)
        _ = commands(for: [.pressBegan], interpreter: &interpreter)
        #expect(interpreter.command(for: .maximumDurationReached) == .finishHandsFree)
        #expect(commands(for: [.tapped], interpreter: &interpreter) == [[]])
    }

    // Push to talk between the taps throws the tap away, as its deadline would.
    @Test func anInterruptionBetweenTheTapsThrowsTheTapAway() {
        var interpreter = DictationGestureInterpreter()
        _ = commands(for: [.pressBegan, .tapped], interpreter: &interpreter)
        #expect(interpreter.command(for: .pushToTalkPressed) == .discardRecording)
        #expect(interpreter.phase == .notDictating)
    }

    @Test func interruptionsDoNothingDuringAHeldPressOrIdle() {
        var interpreter = DictationGestureInterpreter()
        #expect(interpreter.command(for: .pushToTalkPressed) == nil)
        _ = commands(for: [.pressBegan], interpreter: &interpreter)
        #expect(interpreter.command(for: .screenLocked) == nil)
        #expect(interpreter.phase == .holdPressInProgress)
    }

    @Test func aDictationEndedElsewhereStartsAfresh() {
        var interpreter = DictationGestureInterpreter()
        startHandsFree(&interpreter)
        interpreter.dictationEnded()
        #expect(commands(for: [.pressBegan], interpreter: &interpreter) == [[.startRecording]])
    }
}

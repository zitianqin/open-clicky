import Testing
@testable import OpenClickyCore

struct DictationGestureInterpreterTests {
    private func commands(
        for shortcutGestures: [ShortcutGesture],
        isRecordingAvailable: Bool = true,
        interpreter: inout DictationGestureInterpreter
    ) -> [DictationCommand?] {
        shortcutGestures.map { shortcutGesture in
            interpreter.command(for: shortcutGesture, isRecordingAvailable: isRecordingAvailable)
        }
    }

    // MARK: - Hold

    @Test func aHoldRecordsAndTypesAtTheRelease() {
        var interpreter = DictationGestureInterpreter()
        #expect(commands(for: [.pressBegan, .holdConfirmed], interpreter: &interpreter) == [.startRecording, .finishHold])
        #expect(interpreter.phase == .notDictating)
    }

    @Test func aTapOrACancelledPressIsThrownAway() {
        var interpreter = DictationGestureInterpreter()
        #expect(commands(for: [.pressBegan, .tapped], interpreter: &interpreter) == [.startRecording, .discardRecording])
        #expect(commands(for: [.pressBegan, .cancelled], interpreter: &interpreter) == [.startRecording, .discardRecording])
    }

    @Test func aPressWhileTheMicrophoneIsBusyIsIgnoredWithItsEnd() {
        var interpreter = DictationGestureInterpreter()
        #expect(commands(for: [.pressBegan, .holdConfirmed], isRecordingAvailable: false, interpreter: &interpreter) == [nil, nil])
        #expect(commands(for: [.doubleTapped, .tapped], isRecordingAvailable: false, interpreter: &interpreter) == [nil, nil])
        #expect(interpreter.phase == .notDictating)
    }

    // MARK: - Hands-free

    // The detector's sequence for a double tap, then a tap to stop.
    @Test func aDoubleTapStartsHandsFreeAndATapEndsIt() {
        var interpreter = DictationGestureInterpreter()
        let firstTap = commands(for: [.pressBegan, .tapped], interpreter: &interpreter)
        #expect(firstTap == [.startRecording, .discardRecording])

        let secondTap = commands(for: [.doubleTapped, .tapped], interpreter: &interpreter)
        #expect(secondTap == [.startRecording, .confirmHandsFree])
        #expect(interpreter.isHandsFree)
        #expect(!interpreter.isPressInProgress)

        let stoppingTap = commands(for: [.pressBegan, .tapped], interpreter: &interpreter)
        #expect(stoppingTap == [nil, .finishHandsFree])
        #expect(interpreter.phase == .notDictating)
    }

    @Test func holdingTheStoppingPressStillEndsHandsFree() {
        var interpreter = DictationGestureInterpreter()
        _ = commands(for: [.doubleTapped, .tapped], interpreter: &interpreter)
        #expect(commands(for: [.pressBegan, .holdConfirmed], interpreter: &interpreter) == [nil, .finishHandsFree])
    }

    // Another app's shortcut typed over the dictation modifiers isn't a stop.
    @Test func aCancelledPressDuringHandsFreeKeepsItRunning() {
        var interpreter = DictationGestureInterpreter()
        _ = commands(for: [.doubleTapped, .tapped], interpreter: &interpreter)
        #expect(commands(for: [.pressBegan, .cancelled], interpreter: &interpreter) == [nil, nil])
        #expect(interpreter.phase == .handsFree)
    }

    // A user who holds the second press and talks expects the text at the release.
    @Test func holdingTheSecondPressOfADoubleTapIsAHold() {
        var interpreter = DictationGestureInterpreter()
        #expect(commands(for: [.doubleTapped, .holdConfirmed], interpreter: &interpreter) == [.startRecording, .finishHold])
        #expect(!interpreter.isHandsFree)
    }

    @Test func aCancelledSecondPressIsThrownAway() {
        var interpreter = DictationGestureInterpreter()
        #expect(commands(for: [.doubleTapped, .cancelled], interpreter: &interpreter) == [.startRecording, .discardRecording])
    }

    @Test func pressesAreHeldOnlyWhileAKeyIsDown() {
        var interpreter = DictationGestureInterpreter()
        _ = interpreter.command(for: .doubleTapped, isRecordingAvailable: true)
        #expect(interpreter.isPressInProgress)
        _ = interpreter.command(for: .tapped, isRecordingAvailable: true)
        #expect(!interpreter.isPressInProgress)
        _ = interpreter.command(for: .pressBegan, isRecordingAvailable: true)
        #expect(interpreter.isPressInProgress)
    }

    // MARK: - Interruptions

    @Test func everyInterruptionTypesWhatWasHeard() {
        let interruptions: [HandsFreeDictationInterruption] = [.maximumDurationReached, .pushToTalkPressed, .systemSleepOrSessionSwitch]
        for interruption in interruptions {
            var interpreter = DictationGestureInterpreter()
            _ = commands(for: [.doubleTapped, .tapped], interpreter: &interpreter)
            #expect(interpreter.command(for: interruption) == .finishHandsFree)
            #expect(interpreter.phase == .notDictating)
            // Only once.
            #expect(interpreter.command(for: interruption) == nil)
        }
    }

    // An interruption during the stopping press ends it; that press's release then does nothing.
    @Test func anInterruptionDuringTheStoppingPressEndsHandsFreeOnce() {
        var interpreter = DictationGestureInterpreter()
        _ = commands(for: [.doubleTapped, .tapped, .pressBegan], interpreter: &interpreter)
        #expect(interpreter.command(for: .maximumDurationReached) == .finishHandsFree)
        #expect(interpreter.command(for: .tapped, isRecordingAvailable: true) == nil)
    }

    @Test func interruptionsDoNothingOutsideHandsFree() {
        var interpreter = DictationGestureInterpreter()
        #expect(interpreter.command(for: .pushToTalkPressed) == nil)
        _ = interpreter.command(for: .pressBegan, isRecordingAvailable: true)
        #expect(interpreter.command(for: .pushToTalkPressed) == nil)
        _ = interpreter.command(for: .doubleTapped, isRecordingAvailable: true)
        #expect(interpreter.phase == .holdPressInProgress)
    }

    @Test func aDictationEndedElsewhereStartsAfresh() {
        var interpreter = DictationGestureInterpreter()
        _ = commands(for: [.doubleTapped, .tapped], interpreter: &interpreter)
        interpreter.dictationEnded()
        #expect(interpreter.command(for: .pressBegan, isRecordingAvailable: true) == .startRecording)
    }
}

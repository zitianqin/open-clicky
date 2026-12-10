import Foundation

// What a dictation press, or something ending hands-free dictation, asks the app to do.
public enum DictationCommand: Equatable, Sendable {
    // Start recording and read the field focused now: the text will go there.
    case startRecording
    // A tap was let go: it may be the first of a double tap, so the recording carries on
    // and the answer stays paused until `secondTapDeadlinePassed()` (arm a deadline of the
    // double-tap interval) or the second press.
    case awaitSecondTap
    // The second press of a double tap came: cancel the deadline. The first tap's
    // recording and focused field carry on into hands-free dictation, so the answer
    // isn't heard again between the taps.
    case keepRecordingForHandsFree
    // A hold ended: stop recording and type what was heard.
    case finishHold
    // The second tap of a double tap was let go: hands-free dictation is under way. The
    // answer in flight ends, as for a confirmed hold, and the recording carries on with
    // no key held.
    case confirmHandsFree
    // Stop the hands-free recording and type what was heard.
    case finishHandsFree
    // Stop the hands-free recording and leave what was heard on the clipboard, without
    // pasting: the user is leaving the Mac (sleep, a user switch, the screen locking), so
    // no field they chose can be trusted to have focus.
    case finishHandsFreeToClipboard
    // Throw the recording away without typing anything. Any answer the press paused
    // carries on.
    case discardRecording
}

// Why hands-free dictation (or a tap waiting for its second tap) was ended by something
// other than the user's tap.
public enum HandsFreeDictationInterruption: Equatable, Sendable {
    // It reached `DictationGestureInterpreter.maximumHandsFreeDuration`.
    case maximumDurationReached
    // The push-to-talk shortcut was pressed.
    case pushToTalkPressed
    // The Mac is going to sleep, or the user's session was switched away.
    case systemSleepOrSessionSwitch
    // The screen was locked.
    case screenLocked
}

// Turns the dictation shortcut's gestures into commands. Pure: the app's
// `DictationController` feeds it gestures and carries out what it says.
//
// - Hold: press, speak, let go. `pressBegan` starts recording at once (so the first word
//   isn't lost), `holdConfirmed` types the text, and a `cancelled` press is thrown away
//   (part of another app's shortcut).
// - Tap: too short to have said anything, but it may be the first of a double tap. Its
//   recording isn't thrown away at once: it waits, with the answer still paused, for one
//   deadline of the double-tap interval (the only deadline here, plan line 47 and
//   Revision 1 S5), so the answer isn't heard between the taps and the microphone keeps
//   recording across the gap. The deadline passing throws it away.
// - Hands-free: the detector reports the second press of a double tap as `doubleTapped`,
//   which cancels the deadline and carries the first tap's recording on. Letting that
//   press go as a tap confirms hands-free; holding it instead makes it an ordinary hold,
//   since a user who holds the key and talks expects the text at the release. While
//   hands-free runs, the next press of the shortcut ends it when it is let go, tapped or
//   held. A press cancelled by another key (the user typed another app's shortcut over
//   these modifiers) leaves it running: that press wasn't meant for OpenClicky.
//
// Esc doesn't end hands-free: the shortcut listener only listens, so it can't keep an
// Esc from reaching the app in front, where it would also cancel or close something.
public struct DictationGestureInterpreter: Equatable, Sendable {
    // The longest hands-free dictation. It keeps the microphone open with no key held, so
    // one forgotten would record the room until stopped; and the longest recording
    // measured end to end with the on-device recognizer (M4 spike 1, which also found its
    // 60 s resets) was 319 s, so five minutes stays within what was measured.
    public static let maximumHandsFreeDuration: Duration = .seconds(300)

    public enum Phase: Equatable, Sendable {
        case notDictating
        // A press that started recording is held.
        case holdPressInProgress
        // A tap was let go and its recording waits for a second press, until the
        // double-tap deadline.
        case awaitingSecondTap
        // The second press of a double tap is held.
        case handsFreeStartPressInProgress
        // Hands-free dictation is recording, no key held.
        case handsFree
        // A press during hands-free is held; its release ends hands-free.
        case handsFreeEndPressInProgress
    }

    public private(set) var phase = Phase.notDictating

    public init() {}

    // Whether a press paused the answer in flight and nothing has confirmed or thrown
    // that press away yet. A listening failure then waits to be shown (a tap drops it),
    // and ending the dictation lets the answer carry on.
    public var isAnswerPausedByUnconfirmedPress: Bool {
        switch phase {
        case .holdPressInProgress, .awaitingSecondTap, .handsFreeStartPressInProgress:
            return true
        case .notDictating, .handsFree, .handsFreeEndPressInProgress:
            return false
        }
    }

    // Whether hands-free dictation has been confirmed and not ended yet.
    public var isHandsFree: Bool {
        phase == .handsFree || phase == .handsFreeEndPressInProgress
    }

    // `isRecordingAvailable` is false while the microphone is busy (push to talk, or the
    // previous dictation still typing its text): a press that would start recording is
    // then ignored, and so is its end. Commands are carried out in order.
    public mutating func commands(for shortcutGesture: ShortcutGesture, isRecordingAvailable: Bool) -> [DictationCommand] {
        switch (phase, shortcutGesture) {
        case (.notDictating, .pressBegan):
            guard isRecordingAvailable else { return [] }
            phase = .holdPressInProgress
            return [.startRecording]
        case (.notDictating, .doubleTapped):
            // No tap was waiting (its deadline passed just before this press arrived),
            // so the recording starts afresh.
            guard isRecordingAvailable else { return [] }
            phase = .handsFreeStartPressInProgress
            return [.startRecording]

        case (.holdPressInProgress, .holdConfirmed):
            phase = .notDictating
            return [.finishHold]
        case (.holdPressInProgress, .tapped):
            phase = .awaitingSecondTap
            return [.awaitSecondTap]
        case (.holdPressInProgress, .cancelled):
            phase = .notDictating
            return [.discardRecording]

        case (.awaitingSecondTap, .doubleTapped):
            phase = .handsFreeStartPressInProgress
            return [.keepRecordingForHandsFree]
        case (.awaitingSecondTap, .pressBegan):
            // The detector found this press too late for a double tap, though the
            // deadline hadn't fired yet: the tap's recording goes and a new hold
            // starts on the microphone it frees.
            phase = .holdPressInProgress
            return [.discardRecording, .startRecording]

        case (.handsFreeStartPressInProgress, .tapped):
            phase = .handsFree
            return [.confirmHandsFree]
        case (.handsFreeStartPressInProgress, .holdConfirmed):
            phase = .notDictating
            return [.finishHold]
        case (.handsFreeStartPressInProgress, .cancelled):
            phase = .notDictating
            return [.discardRecording]

        case (.handsFree, .pressBegan), (.handsFree, .doubleTapped):
            phase = .handsFreeEndPressInProgress
            return []

        case (.handsFreeEndPressInProgress, .tapped), (.handsFreeEndPressInProgress, .holdConfirmed):
            phase = .notDictating
            return [.finishHandsFree]
        case (.handsFreeEndPressInProgress, .cancelled):
            phase = .handsFree
            return []

        default:
            // A press's end with no beginning seen (ignored while the microphone was
            // busy), or a gesture the detector never sends in this phase.
            return []
        }
    }

    // The double-tap deadline armed by `awaitSecondTap` passed with no second press: the
    // tap was just a tap, so its recording goes and the answer carries on.
    public mutating func secondTapDeadlinePassed() -> DictationCommand? {
        guard phase == .awaitingSecondTap else { return nil }
        phase = .notDictating
        return .discardRecording
    }

    // Hands-free dictation ended without the user's tap. Whatever was heard is typed (the
    // words are the user's, and the paste still checks the field before typing), so
    // nothing said is lost. When the user is leaving the Mac (sleep, a user switch or the
    // screen locking) it is copied instead, since a paste then has no reliable target:
    // the order of the sleep and lock notices wasn't measured, so a paste on sleep could
    // land on the lock screen. A tap waiting for its second tap is thrown away, as
    // its deadline would. Nil otherwise: a held press ends with its own release.
    public mutating func command(for handsFreeDictationInterruption: HandsFreeDictationInterruption) -> DictationCommand? {
        if phase == .awaitingSecondTap {
            phase = .notDictating
            return .discardRecording
        }
        guard isHandsFree else { return nil }
        phase = .notDictating
        switch handsFreeDictationInterruption {
        case .maximumDurationReached, .pushToTalkPressed:
            return .finishHandsFree
        case .systemSleepOrSessionSwitch, .screenLocked:
            return .finishHandsFreeToClipboard
        }
    }

    // The dictation ended for another reason (a password field, a listening failure, a
    // cancel, the recording stopping under hands-free), so the next press starts afresh.
    public mutating func dictationEnded() {
        phase = .notDictating
    }
}

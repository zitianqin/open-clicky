import Foundation

// What a dictation press, or something ending hands-free dictation, asks the app to do.
public enum DictationCommand: Equatable, Sendable {
    // Start recording and read the field focused now: the text will go there.
    case startRecording
    // A hold ended: stop recording and type what was heard.
    case finishHold
    // The second tap of a double tap was let go: hands-free dictation is under way. The
    // answer in flight ends, as for a confirmed hold, and the recording carries on with
    // no key held.
    case confirmHandsFree
    // Stop the hands-free recording and type what was heard.
    case finishHandsFree
    // Throw the recording away without typing anything.
    case discardRecording
}

// Why hands-free dictation was ended by something other than the user's tap.
public enum HandsFreeDictationInterruption: Equatable, Sendable {
    // It reached `DictationGestureInterpreter.maximumHandsFreeDuration`.
    case maximumDurationReached
    // The push-to-talk shortcut was pressed.
    case pushToTalkPressed
    // The Mac is going to sleep, or the user's session was switched away.
    case systemSleepOrSessionSwitch
}

// Turns the dictation shortcut's gestures into commands. Pure: the app's
// `DictationController` feeds it gestures and carries out what it says.
//
// - Hold: press, speak, let go. `pressBegan` starts recording at once (so the first word
//   isn't lost), `holdConfirmed` types the text, and a `tapped` or `cancelled` press is
//   thrown away (too short to have said anything, or part of another app's shortcut).
// - Hands-free: a double tap starts it. The detector reports the first tap's press and
//   release (recorded, then thrown away as a tap), then `doubleTapped` for the second
//   press, which starts recording again. Letting that press go as a tap confirms
//   hands-free; holding it instead makes it an ordinary hold, since a user who holds the
//   key and talks expects the text at the release. While hands-free runs, the next press
//   of the shortcut ends it when it is let go, tapped or held. A press cancelled by
//   another key (the user typed another app's shortcut over these modifiers) leaves it
//   running: that press wasn't meant for OpenClicky.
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
        // The second press of a double tap is held.
        case handsFreeStartPressInProgress
        // Hands-free dictation is recording, no key held.
        case handsFree
        // A press during hands-free is held; its release ends hands-free.
        case handsFreeEndPressInProgress
    }

    public private(set) var phase = Phase.notDictating

    public init() {}

    // Whether a press of the shortcut is being held right now, so a listening failure
    // waits for its end before it's shown.
    public var isPressInProgress: Bool {
        switch phase {
        case .holdPressInProgress, .handsFreeStartPressInProgress, .handsFreeEndPressInProgress:
            return true
        case .notDictating, .handsFree:
            return false
        }
    }

    // Whether hands-free dictation has been confirmed and not ended yet.
    public var isHandsFree: Bool {
        phase == .handsFree || phase == .handsFreeEndPressInProgress
    }

    // `isRecordingAvailable` is false while the microphone is busy (push to talk, or the
    // previous dictation still typing its text): a press that would start recording is
    // then ignored, and so is its end.
    public mutating func command(for shortcutGesture: ShortcutGesture, isRecordingAvailable: Bool) -> DictationCommand? {
        switch (phase, shortcutGesture) {
        case (.notDictating, .pressBegan):
            guard isRecordingAvailable else { return nil }
            phase = .holdPressInProgress
            return .startRecording
        case (.notDictating, .doubleTapped):
            guard isRecordingAvailable else { return nil }
            phase = .handsFreeStartPressInProgress
            return .startRecording

        case (.holdPressInProgress, .holdConfirmed):
            phase = .notDictating
            return .finishHold
        case (.holdPressInProgress, .tapped), (.holdPressInProgress, .cancelled):
            phase = .notDictating
            return .discardRecording

        case (.handsFreeStartPressInProgress, .tapped):
            phase = .handsFree
            return .confirmHandsFree
        case (.handsFreeStartPressInProgress, .holdConfirmed):
            phase = .notDictating
            return .finishHold
        case (.handsFreeStartPressInProgress, .cancelled):
            phase = .notDictating
            return .discardRecording

        case (.handsFree, .pressBegan), (.handsFree, .doubleTapped):
            phase = .handsFreeEndPressInProgress
            return nil

        case (.handsFreeEndPressInProgress, .tapped), (.handsFreeEndPressInProgress, .holdConfirmed):
            phase = .notDictating
            return .finishHandsFree
        case (.handsFreeEndPressInProgress, .cancelled):
            phase = .handsFree
            return nil

        default:
            // A press's end with no beginning seen (ignored while the microphone was
            // busy), or a gesture the detector never sends in this phase.
            return nil
        }
    }

    // Hands-free dictation ended without the user's tap. Whatever was heard is typed (the
    // words are the user's, and the paste still checks the field before typing), so
    // nothing said is lost. Nil when hands-free isn't running.
    public mutating func command(for handsFreeDictationInterruption: HandsFreeDictationInterruption) -> DictationCommand? {
        guard isHandsFree else { return nil }
        phase = .notDictating
        return .finishHandsFree
    }

    // The dictation ended for another reason (a password field, a listening failure, a
    // cancel), so the next press starts afresh.
    public mutating func dictationEnded() {
        phase = .notDictating
    }
}

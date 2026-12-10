import Foundation

// When a shortcut event happened, in seconds since the Mac started (time asleep not
// counted). The app's two listeners report time differently, so it converts once, where
// the event comes in, and the gesture detector only ever sees this type:
// - a CGEvent's `timestamp` is nanoseconds since startup (measured on a tapped event: it
//   matched `GetCurrentEventTime()` read in the same callback to the microsecond);
// - a Carbon event's `GetEventTime` is already seconds since startup.
public struct ShortcutEventTime: Comparable, Sendable {
    public let secondsSinceSystemStartup: TimeInterval

    public init(secondsSinceSystemStartup: TimeInterval) {
        self.secondsSinceSystemStartup = secondsSinceSystemStartup
    }

    public init(cgEventTimestampNanoseconds: UInt64) {
        self.secondsSinceSystemStartup = TimeInterval(cgEventTimestampNanoseconds) / 1_000_000_000
    }

    public init(carbonEventTimeSeconds: Double) {
        self.secondsSinceSystemStartup = carbonEventTimeSeconds
    }

    public static func < (earlierTime: ShortcutEventTime, laterTime: ShortcutEventTime) -> Bool {
        earlierTime.secondsSinceSystemStartup < laterTime.secondsSinceSystemStartup
    }

    func secondsSince(_ earlierTime: ShortcutEventTime) -> TimeInterval {
        secondsSinceSystemStartup - earlierTime.secondsSinceSystemStartup
    }
}

// What one press of a shortcut turned out to be. Every press begins with exactly one of
// `pressBegan` or `doubleTapped` and ends with exactly one of `tapped`, `holdConfirmed` or
// `cancelled`, so a caller can start work at the beginning and always see it end.
public enum ShortcutGesture: Equatable, Sendable {
    // The shortcut went down. Work that must not lag a hold (starting the microphone)
    // starts here.
    case pressBegan
    // The shortcut went down within the double-tap interval of a tap's release. This
    // replaces `pressBegan` for that press.
    case doubleTapped
    // Released no later than `maximumTapDuration` after it went down, with no other key.
    case tapped
    // Released later than `maximumTapDuration` after it went down, with no other key.
    case holdConfirmed
    // Another key went down while the shortcut was held: the user was typing a different
    // shortcut that starts with these modifiers (⌃⌥ plus an arrow), so this press never
    // happened. Also reported when the app stops listening mid-press.
    case cancelled
}

// Turns one shortcut's presses and releases, and other key presses, into gestures. Pure:
// it reads no clock, only the event times it is given, so the same inputs always give
// the same gestures.
//
// A hold is confirmed at the release, not part-way through: the detector has no events
// to act on while the keys are simply held, and confirming earlier would take a timer.
// Callers pause what they must at `pressBegan` and act on the press at its end.
//
// A double tap is a tap followed by a press that starts within `doubleTapInterval` of the
// tap's release. The interval is passed in with each press (the app reads the user's
// double-click speed from System Settings then), so a change applies to the next press.
// A third quick press is not another double tap; another key between the taps, or a
// cancelled press, breaks the sequence.
public struct ShortcutTapGestureDetector: Sendable {
    // The longest press that still counts as a tap. A deliberate tap of a key is over in
    // about a tenth of a second; a hold carries speech, and even one short word takes
    // longer than this to say. Not the double-click interval, which is about the gap
    // between taps, not how long one lasts.
    public static let maximumTapDuration: TimeInterval = 0.3

    private enum PressState: Sendable {
        case notPressed
        case pressed(pressTime: ShortcutEventTime, isSecondTapOfDoubleTap: Bool)
    }

    private var pressState = PressState.notPressed
    // When the last press that counts as a first tap was released, while a second press
    // could still make it a double tap.
    private var firstTapReleaseTime: ShortcutEventTime?

    public init() {}

    public var isPressInProgress: Bool {
        if case .pressed = pressState { return true }
        return false
    }

    public mutating func shortcutPressed(at pressTime: ShortcutEventTime, doubleTapInterval: TimeInterval) -> ShortcutGesture? {
        guard case .notPressed = pressState else { return nil }

        let isSecondTapOfDoubleTap: Bool
        if let firstTapReleaseTime {
            let gapBetweenTaps = pressTime.secondsSince(firstTapReleaseTime)
            isSecondTapOfDoubleTap = gapBetweenTaps >= 0 && gapBetweenTaps <= doubleTapInterval
        } else {
            isSecondTapOfDoubleTap = false
        }
        firstTapReleaseTime = nil
        pressState = .pressed(pressTime: pressTime, isSecondTapOfDoubleTap: isSecondTapOfDoubleTap)
        return isSecondTapOfDoubleTap ? .doubleTapped : .pressBegan
    }

    public mutating func shortcutReleased(at releaseTime: ShortcutEventTime) -> ShortcutGesture? {
        guard case .pressed(let pressTime, let isSecondTapOfDoubleTap) = pressState else { return nil }
        pressState = .notPressed

        let pressDuration = releaseTime.secondsSince(pressTime)
        guard pressDuration <= Self.maximumTapDuration else {
            return .holdConfirmed
        }
        // The second tap of a double tap ends the sequence, so it can't also start one.
        if !isSecondTapOfDoubleTap {
            firstTapReleaseTime = releaseTime
        }
        return .tapped
    }

    // Any key going down, whether or not the shortcut is held. While held it cancels the
    // press; between taps it means the user is typing, so the next press is a fresh one.
    public mutating func otherKeyPressed() -> ShortcutGesture? {
        firstTapReleaseTime = nil
        return cancelPressInProgress()
    }

    // Ends a press without a release: when the app stops listening, or when another
    // shortcut's press already holds the microphone. Its release is then ignored.
    public mutating func cancelPressInProgress() -> ShortcutGesture? {
        guard case .pressed = pressState else { return nil }
        pressState = .notPressed
        firstTapReleaseTime = nil
        return .cancelled
    }
}

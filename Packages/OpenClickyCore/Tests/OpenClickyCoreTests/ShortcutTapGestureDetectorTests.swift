import Foundation
import Testing
@testable import OpenClickyCore

struct ShortcutTapGestureDetectorTests {
    // What the detector is fed in these tests, with times in seconds.
    private enum InputEvent {
        case press(at: TimeInterval)
        case release(at: TimeInterval)
        case otherKey
        case cancel
    }

    // A double-click interval that differs from macOS's default (0.5 s), so a test can't
    // pass by matching a constant inside the detector.
    private static let doubleTapInterval: TimeInterval = 0.42
    private static let longestTap = ShortcutTapGestureDetector.maximumTapDuration

    private func gestures(_ inputEvents: [InputEvent], doubleTapInterval: TimeInterval = doubleTapInterval) -> [ShortcutGesture?] {
        var detector = ShortcutTapGestureDetector()
        return inputEvents.map { inputEvent in
            switch inputEvent {
            case .press(let pressSeconds):
                return detector.shortcutPressed(
                    at: ShortcutEventTime(secondsSinceSystemStartup: pressSeconds),
                    doubleTapInterval: doubleTapInterval
                )
            case .release(let releaseSeconds):
                return detector.shortcutReleased(at: ShortcutEventTime(secondsSinceSystemStartup: releaseSeconds))
            case .otherKey:
                return detector.otherKeyPressed()
            case .cancel:
                return detector.cancelPressInProgress()
            }
        }
    }

    @Test func aLongPressIsAHoldAndAShortOneATap() {
        #expect(gestures([.press(at: 10), .release(at: 12)]) == [.pressBegan, .holdConfirmed])
        #expect(gestures([.press(at: 10), .release(at: 10.1)]) == [.pressBegan, .tapped])
    }

    // The maximum tap length is its own constant: the boundary is inclusive, and a press
    // just past it is a hold even though it is well inside the double-click interval.
    @Test func theTapLengthBoundaryIsTheMaximumTapDuration() {
        // Pressed at zero, so the release time is exactly the duration (no rounding).
        #expect(gestures([.press(at: 0), .release(at: Self.longestTap)]) == [.pressBegan, .tapped])
        #expect(gestures([.press(at: 0), .release(at: Self.longestTap + 0.001)]) == [.pressBegan, .holdConfirmed])
        #expect(Self.longestTap + 0.001 < Self.doubleTapInterval)
    }

    @Test func aSecondPressWithinTheIntervalOfATapIsADoubleTap() {
        #expect(gestures([
            .press(at: 10), .release(at: 10.1), .press(at: 10.1 + Self.doubleTapInterval), .release(at: 11),
        ]) == [.pressBegan, .tapped, .doubleTapped, .holdConfirmed])
    }

    @Test func aSecondPressAfterTheIntervalIsAFreshPress() {
        #expect(gestures([
            .press(at: 10), .release(at: 10.1), .press(at: 10.1 + Self.doubleTapInterval + 0.001), .release(at: 10.6),
        ]) == [.pressBegan, .tapped, .pressBegan, .tapped])
    }

    // The interval comes from the caller (the user's double-click speed), not a constant.
    @Test func theIntervalIsReadFromEachPress() {
        let taps: [InputEvent] = [.press(at: 10), .release(at: 10.1), .press(at: 10.8), .release(at: 10.9)]
        #expect(gestures(taps, doubleTapInterval: 0.5)[2] == .pressBegan)
        #expect(gestures(taps, doubleTapInterval: 0.8)[2] == .doubleTapped)
    }

    @Test func onlyATapCanStartADoubleTap() {
        #expect(gestures([
            .press(at: 10), .release(at: 11), .press(at: 11.1), .release(at: 11.2),
        ]) == [.pressBegan, .holdConfirmed, .pressBegan, .tapped])
    }

    // The second tap ends the sequence, so tapping on doesn't keep reporting double taps.
    @Test func aThirdQuickTapIsNotAnotherDoubleTap() {
        #expect(gestures([
            .press(at: 10), .release(at: 10.1),
            .press(at: 10.2), .release(at: 10.3),
            .press(at: 10.4), .release(at: 10.5),
            .press(at: 10.6),
        ]) == [.pressBegan, .tapped, .doubleTapped, .tapped, .pressBegan, .tapped, .doubleTapped])
    }

    // ⌃⌥ then an arrow: the press is cancelled and its release does nothing.
    @Test func anotherKeyWhileHeldCancelsThePress() {
        #expect(gestures([
            .press(at: 10), .otherKey, .otherKey, .release(at: 10.1),
        ]) == [.pressBegan, .cancelled, nil, nil])
    }

    @Test func aKeyBetweenTapsBreaksTheDoubleTap() {
        #expect(gestures([
            .press(at: 10), .release(at: 10.1), .otherKey, .press(at: 10.2),
        ]) == [.pressBegan, .tapped, nil, .pressBegan])
    }

    @Test func aCancelledPressCanNotStartADoubleTap() {
        #expect(gestures([
            .press(at: 10), .otherKey, .release(at: 10.1), .press(at: 10.2), .release(at: 10.3),
        ]) == [.pressBegan, .cancelled, nil, .pressBegan, .tapped])
    }

    @Test func cancellingEndsOnlyAPressInProgress() {
        #expect(gestures([.cancel, .press(at: 10), .cancel, .cancel, .release(at: 11)])
            == [nil, .pressBegan, .cancelled, nil, nil])
    }

    // A release with no press (the keys were down when listening started) and a repeated
    // press are ignored.
    @Test func ignoresReleasesWithoutAPressAndRepeatedPresses() {
        #expect(gestures([.release(at: 9), .press(at: 10), .press(at: 10.5), .release(at: 11)])
            == [nil, .pressBegan, nil, .holdConfirmed])
    }

    @Test func eventTimesFromBothListenersMeanTheSameSeconds() {
        let fromEventTap = ShortcutEventTime(cgEventTimestampNanoseconds: 62_492_386_369_708)
        let fromCarbon = ShortcutEventTime(carbonEventTimeSeconds: 62_492.386369708)
        #expect(abs(fromEventTap.secondsSinceSystemStartup - fromCarbon.secondsSinceSystemStartup) < 0.000_001)
    }
}

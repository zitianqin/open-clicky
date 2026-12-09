// What the app's listener saw, in the form the press tracker needs.
public enum PushToTalkShortcutInputEvent: Equatable, Sendable {
    // The CGEvent tap saw the held modifiers change (only used for a modifier-only shortcut).
    case modifierKeysChanged(heldModifierKeys: Set<PushToTalkModifierKey>)
    // The Carbon hot key for a shortcut with a key went down or up. Carbon matches the
    // key and modifiers itself, so no key code or flags come with these.
    case hotKeyPressed
    case hotKeyReleased
}

public enum PushToTalkShortcutTransition: Equatable, Sendable {
    case none
    case pressed
    case released
}

// Decides when the push-to-talk shortcut is pressed and released. One tracker per
// listener: the app makes a new one whenever the shortcut or listener changes, so a
// press can't leak from an old shortcut into a new one.
//
// - Modifier-only: pressed when exactly the shortcut's modifiers are held (holding
//   ⌃⌥⌘ isn't ⌃⌥, so another app's ⌃⌥⌘ shortcut doesn't start listening if those keys
//   go down together). Once pressed, adding a modifier doesn't release it; letting go of
//   any of the shortcut's modifiers does.
// - With a key: pressed and released by the Carbon hot key's events. Releasing the
//   modifiers before the key still waits for the key, which is when Carbon reports it.
//
// Repeated presses while pressed, and releases while not pressed (such as the release of
// a key that was already down when the hot key was registered), are ignored.
public struct PushToTalkShortcutPressTracker: Sendable {
    public let pushToTalkShortcut: PushToTalkShortcut
    public private(set) var isPressed = false

    public init(pushToTalkShortcut: PushToTalkShortcut) {
        self.pushToTalkShortcut = pushToTalkShortcut
    }

    public mutating func handle(_ inputEvent: PushToTalkShortcutInputEvent) -> PushToTalkShortcutTransition {
        let isShortcutHeld: Bool
        switch inputEvent {
        case .modifierKeysChanged(let heldModifierKeys):
            guard pushToTalkShortcut.isModifierOnly else { return .none }
            isShortcutHeld = isPressed
                ? heldModifierKeys.isSuperset(of: pushToTalkShortcut.modifierKeys)
                : heldModifierKeys == pushToTalkShortcut.modifierKeys
        case .hotKeyPressed:
            guard !pushToTalkShortcut.isModifierOnly else { return .none }
            isShortcutHeld = true
        case .hotKeyReleased:
            guard !pushToTalkShortcut.isModifierOnly else { return .none }
            isShortcutHeld = false
        }

        switch (isPressed, isShortcutHeld) {
        case (false, true):
            isPressed = true
            return .pressed
        case (true, false):
            isPressed = false
            return .released
        default:
            return .none
        }
    }
}

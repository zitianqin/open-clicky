import Carbon.HIToolbox

// What the settings window's recorder should do after a key event.
public enum PushToTalkShortcutRecordingStep: Equatable, Sendable {
    // Keep recording; show `heldModifierKeys` as the combination so far.
    case continueRecording(heldModifierKeys: Set<PushToTalkModifierKey>)
    // The user finished a combination. It still has to be checked before it's used.
    case recorded(PushToTalkShortcut)
    // The user pressed Esc on its own.
    case cancelled
}

// One recording of a new push-to-talk shortcut, fed the key events the settings window
// sees while recording:
//
// - Pressing a key records it with the modifiers held at that moment (⇧⌘ then Space
//   records ⇧⌘Space). Key repeats should not be passed in.
// - Esc with no modifiers cancels, so Esc on its own can't become the shortcut.
// - Holding modifiers and letting all of them go, with no key, records a modifier-only
//   shortcut: the largest set held at one time, so letting go of ⌃ a moment before ⌥
//   still records ⌃⌥.
public struct PushToTalkShortcutRecording: Sendable {
    private var largestHeldModifierKeys: Set<PushToTalkModifierKey> = []

    public init() {}

    public mutating func modifierKeysChanged(heldModifierKeys: Set<PushToTalkModifierKey>) -> PushToTalkShortcutRecordingStep {
        if heldModifierKeys.isEmpty && !largestHeldModifierKeys.isEmpty {
            return .recorded(PushToTalkShortcut(modifierKeys: largestHeldModifierKeys, keyCode: nil))
        }
        if heldModifierKeys.count >= largestHeldModifierKeys.count {
            largestHeldModifierKeys = heldModifierKeys
        }
        return .continueRecording(heldModifierKeys: heldModifierKeys)
    }

    public mutating func keyPressed(keyCode: UInt16, heldModifierKeys: Set<PushToTalkModifierKey>) -> PushToTalkShortcutRecordingStep {
        if keyCode == UInt16(kVK_Escape) && heldModifierKeys.isEmpty {
            return .cancelled
        }
        return .recorded(PushToTalkShortcut(modifierKeys: heldModifierKeys, keyCode: keyCode))
    }
}

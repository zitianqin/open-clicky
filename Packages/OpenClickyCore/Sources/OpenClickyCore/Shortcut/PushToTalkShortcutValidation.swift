import Carbon.HIToolbox
import Foundation

// A keyboard shortcut macOS itself uses (Spotlight's ⌘Space, the screenshot keys, Mission
// Control and so on), as `CopySymbolicHotKeys` lists it.
public struct SystemKeyboardShortcut: Equatable, Sendable {
    public let keyCode: UInt16
    public let modifierKeys: Set<PushToTalkModifierKey>

    public init(keyCode: UInt16, modifierKeys: Set<PushToTalkModifierKey>) {
        self.keyCode = keyCode
        self.modifierKeys = modifierKeys
    }

    // The enabled shortcuts in `CopySymbolicHotKeys`'s dictionaries. Disabled ones are
    // free to use, and entries with no key (key code 0xFFFF) are actions the user hasn't
    // given a shortcut. Fn and other bits macOS adds to arrow and function keys are dropped,
    // since a push-to-talk shortcut never includes them.
    public static func enabledShortcuts(fromSymbolicHotKeyDictionaries symbolicHotKeyDictionaries: [[String: Any]]) -> [SystemKeyboardShortcut] {
        symbolicHotKeyDictionaries.compactMap { symbolicHotKeyDictionary in
            guard (symbolicHotKeyDictionary[kHISymbolicHotKeyEnabled as String] as? Bool) == true,
                  let keyCodeNumber = symbolicHotKeyDictionary[kHISymbolicHotKeyCode as String] as? NSNumber,
                  let carbonModifiersNumber = symbolicHotKeyDictionary[kHISymbolicHotKeyModifiers as String] as? NSNumber,
                  keyCodeNumber.intValue != Int(UInt16.max) else {
                return nil
            }
            return SystemKeyboardShortcut(
                keyCode: keyCodeNumber.uint16Value,
                modifierKeys: PushToTalkModifierKey.modifierKeys(carbonModifiers: carbonModifiersNumber.uint32Value)
            )
        }
    }
}

// Why a shortcut can't be used for its purpose. The previous shortcut stays in place.
public enum PushToTalkShortcutRejection: Error, Equatable, Sendable {
    // A bare key, Shift plus a key, or Option (with or without Shift) plus a key: that's
    // typing. Option plus a key types a character on a Mac (⌥Space is a non-breaking space,
    // ⌥L is @ on a German layout), and the exclusive hot key would take it from every app.
    case keyNeedsControlOrCommand
    // Command plus one key is the territory of every app's menus (⌘C, ⌘V, ⌘S). The hot key
    // would take it away from all of them.
    case commandWithOnlyOneKeyIsAnAppShortcut
    // A single held modifier is part of ordinary typing and of every shortcut that uses it.
    case modifierOnlyNeedsTwoModifiers
    // An enabled macOS shortcut, from `CopySymbolicHotKeys`. macOS would act on it first.
    case usedByMacOS
    // Another app registered the same Carbon hot key exclusively (`eventHotKeyExistsErr`).
    // Apps that register without exclusivity can't be detected.
    case usedByAnotherApp
    // `RegisterEventHotKey` failed for another reason.
    case hotKeyRegistrationFailed(status: Int32)
    // Another purpose (push to talk, dictation) already has exactly this shortcut.
    case sameAsShortcut(for: ShortcutPurpose)
    // Pressing one of the two shortcuts would also press the other, so both would start:
    // see `conflictRejection(withShortcut:usedFor:)`.
    case overlapsShortcut(for: ShortcutPurpose)

    // One line for the settings window, saying what's wrong and, where it helps, what to do.
    public var explanation: String {
        switch self {
        case .keyNeedsControlOrCommand:
            return "Add Control or Command, so typing can't trigger it."
        case .commandWithOnlyOneKeyIsAnAppShortcut:
            return "Command plus one key belongs to apps (like ⌘C). Add another modifier."
        case .modifierOnlyNeedsTwoModifiers:
            return "Hold at least two modifier keys, or add a key."
        case .usedByMacOS:
            return "macOS already uses this shortcut."
        case .usedByAnotherApp:
            return "Another app already uses this shortcut."
        case .hotKeyRegistrationFailed(let status):
            return "macOS refused this shortcut (error \(status))."
        case .sameAsShortcut(let otherPurpose):
            return "Already used for \(otherPurpose.displayName)."
        case .overlapsShortcut(let otherPurpose):
            return "Holding it would also start \(otherPurpose.displayName). Use other modifiers."
        }
    }
}

extension PushToTalkShortcut {
    // Checks the rules that don't need to register anything: whether macOS already uses
    // the shortcut (checked first, because "macOS uses ⌘Space" says more than "⌘ plus one
    // key belongs to apps"), then its shape. The app checks other apps separately, by
    // trying to register the hot key. Returns nil if the shortcut is fine.
    public func rejection(systemKeyboardShortcuts: [SystemKeyboardShortcut]) -> PushToTalkShortcutRejection? {
        if let keyCode, systemKeyboardShortcuts.contains(SystemKeyboardShortcut(keyCode: keyCode, modifierKeys: modifierKeys)) {
            return .usedByMacOS
        }
        return shapeRejection
    }

    // The rules about the keys themselves. Also used to refuse a saved shortcut that's
    // been edited by hand into something unusable.
    public var shapeRejection: PushToTalkShortcutRejection? {
        guard !isModifierOnly else {
            return modifierKeys.count >= 2 ? nil : .modifierOnlyNeedsTwoModifiers
        }
        if modifierKeys.isDisjoint(with: [.control, .command]) {
            return .keyNeedsControlOrCommand
        }
        if modifierKeys == [.command] {
            return .commandWithOnlyOneKeyIsAnAppShortcut
        }
        return nil
    }

    // Whether this shortcut can sit next to `otherShortcut`, which `otherPurpose` uses.
    // Returns nil if both can be pressed without one starting the other.
    //
    // A modifier-only shortcut is pressed the moment exactly its modifiers are held, and
    // stays pressed while more are added. So it overlaps any other shortcut whose
    // modifiers include all of its own: ⌃⌥ starts on the way to ⌃⌥⇧ or to ⌃⌥K, depending
    // only on which key the fingers reach first. Two shortcuts with keys overlap only
    // when they are the same, because Carbon matches the key and modifiers exactly.
    //
    // Holding ⌃⌥ then pressing K does cancel ⌃⌥ (another key went down), but only where
    // key presses can be seen (not under secure input, not without the permission), and
    // the two listeners' events don't arrive in a promised order. So overlaps are refused
    // rather than left to that.
    public func conflictRejection(withShortcut otherShortcut: PushToTalkShortcut, usedFor otherPurpose: ShortcutPurpose) -> PushToTalkShortcutRejection? {
        if self == otherShortcut {
            return .sameAsShortcut(for: otherPurpose)
        }
        if isModifierOnly && otherShortcut.modifierKeys.isSuperset(of: modifierKeys) {
            return .overlapsShortcut(for: otherPurpose)
        }
        if otherShortcut.isModifierOnly && modifierKeys.isSuperset(of: otherShortcut.modifierKeys) {
            return .overlapsShortcut(for: otherPurpose)
        }
        return nil
    }
}

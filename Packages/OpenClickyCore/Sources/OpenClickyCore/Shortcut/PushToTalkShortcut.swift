import Carbon.HIToolbox
import CoreGraphics
import Foundation

// One of the four modifier keys a push-to-talk shortcut can use. Left and right keys
// count as the same modifier (macOS reports a side only in device-dependent bits that
// Carbon hot keys can't match on). Fn and Caps Lock are never part of a shortcut: Fn
// is the Globe key on current keyboards (it opens the emoji picker or dictation on its
// own), and Caps Lock is a held state, not a key the user presses for the shortcut.
public enum PushToTalkModifierKey: String, Codable, CaseIterable, Sendable {
    case control
    case option
    case shift
    case command

    // The order macOS draws modifier symbols in menus and System Settings: ⌃⌥⇧⌘.
    static let displayOrder: [PushToTalkModifierKey] = [.control, .option, .shift, .command]

    // The order people say them out loud: "control option", "command shift space",
    // "option command escape". Shift comes last because "command shift" is how a
    // shortcut like ⇧⌘4 is usually read.
    static let spokenOrder: [PushToTalkModifierKey] = [.control, .option, .command, .shift]

    var displaySymbol: String {
        switch self {
        case .control: return "⌃"
        case .option: return "⌥"
        case .shift: return "⇧"
        case .command: return "⌘"
        }
    }

    var spokenName: String {
        switch self {
        case .control: return "control"
        case .option: return "option"
        case .shift: return "shift"
        case .command: return "command"
        }
    }

    // The bit for this key in a CGEvent's flags. NSEvent.ModifierFlags uses the same bits,
    // so an NSEvent's `modifierFlags.rawValue` works too.
    var eventFlagsMask: UInt64 {
        switch self {
        case .control: return CGEventFlags.maskControl.rawValue
        case .option: return CGEventFlags.maskAlternate.rawValue
        case .shift: return CGEventFlags.maskShift.rawValue
        case .command: return CGEventFlags.maskCommand.rawValue
        }
    }

    // The bit for this key in Carbon's modifier format, used by `RegisterEventHotKey` and
    // by `CopySymbolicHotKeys`.
    var carbonModifierMask: UInt32 {
        switch self {
        case .control: return UInt32(controlKey)
        case .option: return UInt32(optionKey)
        case .shift: return UInt32(shiftKey)
        case .command: return UInt32(cmdKey)
        }
    }

    // The modifiers held in a CGEvent's or NSEvent's flags. Other bits (Fn, Caps Lock,
    // the left/right side bits) are ignored.
    public static func heldModifierKeys(eventFlagsRawValue: UInt64) -> Set<PushToTalkModifierKey> {
        Set(allCases.filter { eventFlagsRawValue & $0.eventFlagsMask != 0 })
    }

    // The modifiers in Carbon's format. Other bits, such as the Fn bit macOS sets on
    // arrow and function keys in `CopySymbolicHotKeys`, are ignored.
    public static func modifierKeys(carbonModifiers: UInt32) -> Set<PushToTalkModifierKey> {
        Set(allCases.filter { carbonModifiers & $0.carbonModifierMask != 0 })
    }
}

// The push-to-talk shortcut: modifier keys, plus an optional key.
//
// - Modifier-only (`keyCode == nil`), like the default ⌃⌥: pressed while exactly those
//   modifiers are held. The app listens with a listen-only CGEvent tap, because Carbon
//   hot keys need a key.
// - With a key, like ⇧⌘Space: the app registers a Carbon hot key, which reports press
//   and release and keeps the key from reaching the app in front.
//
// Saved as JSON in UserDefaults; with nothing saved, `defaultShortcut` (⌃⌥) is used, so
// people who never change it see no difference.
public struct PushToTalkShortcut: Codable, Hashable, Sendable {
    public let modifierKeys: Set<PushToTalkModifierKey>
    // A virtual key code (`kVK_…`): the physical key, whatever the keyboard layout.
    public let keyCode: UInt16?

    public init(modifierKeys: Set<PushToTalkModifierKey>, keyCode: UInt16?) {
        self.modifierKeys = modifierKeys
        self.keyCode = keyCode
    }

    public static let defaultShortcut = PushToTalkShortcut(modifierKeys: [.control, .option], keyCode: nil)

    public var isModifierOnly: Bool { keyCode == nil }

    public var carbonModifiers: UInt32 {
        modifierKeys.reduce(UInt32(0)) { carbonModifiers, modifierKey in
            carbonModifiers | modifierKey.carbonModifierMask
        }
    }

    // The shortcut as macOS draws it, like "⌃⌥" or "⇧⌘Space". `keyName` names the key
    // (see `PushToTalkKeyName`); it is ignored for a modifier-only shortcut.
    public func displayText(keyName: PushToTalkKeyName?) -> String {
        let modifierSymbols = PushToTalkModifierKey.displayOrder
            .filter { modifierKeys.contains($0) }
            .map(\.displaySymbol)
            .joined()
        guard !isModifierOnly, let keyName else { return modifierSymbols }
        return modifierSymbols + keyName.displayName
    }

    // The shortcut as it reads in a sentence: "control option", "command shift space" or
    // "option command K". A letter key stays uppercase so a lone "k" isn't misread.
    public func spokenText(keyName: PushToTalkKeyName?) -> String {
        var spokenParts = PushToTalkModifierKey.spokenOrder
            .filter { modifierKeys.contains($0) }
            .map(\.spokenName)
        if !isModifierOnly, let keyName {
            spokenParts.append(keyName.spokenName)
        }
        return spokenParts.joined(separator: " ")
    }
}

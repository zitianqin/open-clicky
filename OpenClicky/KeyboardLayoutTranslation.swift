//
//  KeyboardLayoutTranslation.swift
//  OpenClicky
//
//  Reads which character a key types in a keyboard layout, and which key
//  types a character, with `UCKeyTranslate`. Shortcut names and the paste
//  key dictation presses both come from here, so nothing names or presses a
//  key by its US position.
//

import Carbon.HIToolbox
import Foundation

enum KeyboardLayoutTranslation {
    /// Virtual key codes are seven bits: the `kVK_` constants run from 0x00
    /// to 0x7E, so every key a layout can map is below this.
    private static let virtualKeyCodeCount: UInt16 = 128

    /// The character `keyCode` types in `keyboardLayoutInputSource` with
    /// `carbonModifiers` held (Carbon's format, like `cmdKey`). `keyAction`
    /// is `kUCKeyActionDisplay` for the label on the key, or
    /// `kUCKeyActionDown` for what pressing it types. Nil if the source has
    /// no key map (some input methods) or the key types nothing.
    static func characterTyped(
        byKeyCode keyCode: UInt16,
        carbonModifiers: UInt32,
        keyAction: Int,
        in keyboardLayoutInputSource: TISInputSource
    ) -> String? {
        withKeyboardLayout(of: keyboardLayoutInputSource) { keyboardLayout in
            characterTyped(byKeyCode: keyCode, carbonModifiers: carbonModifiers, keyAction: keyAction, in: keyboardLayout)
        } ?? nil
    }

    /// The key that types `character` when pressed in
    /// `keyboardLayoutInputSource` with `carbonModifiers` held, or nil if no
    /// key does. Dvorak types "v" with a different key than QWERTY, and
    /// "Dvorak – QWERTY ⌘" types it with yet another key while Command is
    /// held (measured: key codes 47 and 9), so the modifiers matter.
    static func keyCode(
        typing character: String,
        carbonModifiers: UInt32,
        in keyboardLayoutInputSource: TISInputSource
    ) -> UInt16? {
        withKeyboardLayout(of: keyboardLayoutInputSource) { keyboardLayout in
            (0..<virtualKeyCodeCount).first { keyCode in
                characterTyped(
                    byKeyCode: keyCode,
                    carbonModifiers: carbonModifiers,
                    keyAction: kUCKeyActionDown,
                    in: keyboardLayout
                ) == character
            }
        } ?? nil
    }

    private static func withKeyboardLayout<Result>(
        of keyboardLayoutInputSource: TISInputSource,
        _ body: (UnsafePointer<UCKeyboardLayout>) -> Result
    ) -> Result? {
        guard let keyboardLayoutDataPointer = TISGetInputSourceProperty(keyboardLayoutInputSource, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let keyboardLayoutData = Unmanaged<CFData>.fromOpaque(keyboardLayoutDataPointer).takeUnretainedValue() as Data
        return keyboardLayoutData.withUnsafeBytes { keyboardLayoutBytes -> Result? in
            guard let keyboardLayout = keyboardLayoutBytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else {
                return nil
            }
            return body(keyboardLayout)
        }
    }

    private static func characterTyped(
        byKeyCode keyCode: UInt16,
        carbonModifiers: UInt32,
        keyAction: Int,
        in keyboardLayout: UnsafePointer<UCKeyboardLayout>
    ) -> String? {
        // A dead key (like ´ on many layouts) would otherwise type nothing
        // and wait for the next key; this asks for the key's own character.
        var deadKeyState: UInt32 = 0
        let maximumCharacterCount = 4
        var typedCharacters = [UniChar](repeating: 0, count: maximumCharacterCount)
        var typedCharacterCount = 0
        // UCKeyTranslate takes the modifiers shifted down to one byte.
        let modifierKeyState = (carbonModifiers >> 8) & 0xFF
        let translateStatus = UCKeyTranslate(
            keyboardLayout,
            keyCode,
            UInt16(keyAction),
            modifierKeyState,
            UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysMask),
            &deadKeyState,
            maximumCharacterCount,
            &typedCharacterCount,
            &typedCharacters
        )
        guard translateStatus == noErr, typedCharacterCount > 0 else { return nil }
        return String(utf16CodeUnits: typedCharacters, count: typedCharacterCount)
    }
}

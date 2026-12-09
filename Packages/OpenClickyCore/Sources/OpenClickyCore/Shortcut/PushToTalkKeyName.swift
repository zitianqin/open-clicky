import Carbon.HIToolbox

// How a shortcut's key is drawn ("K", "Space", "↩") and said ("k", "space", "return").
//
// Keys that type a visible character take their name from the user's keyboard layout:
// the app reads the character with `UCKeyTranslate` and passes it in as
// `layoutCharacter`, so the key at the US "Z" position is "Y" on a German layout.
// Keys that type nothing visible (Space, Return, arrows, F-keys and so on) have no
// character in any layout, so they're named here by their virtual key code: these
// codes are the physical keys and are the same on every layout.
public struct PushToTalkKeyName: Equatable, Sendable {
    public let displayName: String
    public let spokenName: String

    public init(displayName: String, spokenName: String) {
        self.displayName = displayName
        self.spokenName = spokenName
    }

    // Names `keyCode`, given the character the current layout types for it (nil if the
    // layout couldn't be read). Falls back to the key code itself rather than guessing.
    public static func forKey(keyCode: UInt16, layoutCharacter: String?) -> PushToTalkKeyName {
        if let nonPrintingKeyName = nonPrintingKeyNamesByKeyCode[Int(keyCode)] {
            return nonPrintingKeyName
        }
        if let layoutCharacter, isVisibleCharacter(layoutCharacter) {
            // Keycaps show capitals, but only where the capital is still one character:
            // ß would otherwise become "SS".
            let uppercasedLayoutCharacter = layoutCharacter.uppercased()
            let keycapName = uppercasedLayoutCharacter.count == 1 ? uppercasedLayoutCharacter : layoutCharacter
            return PushToTalkKeyName(displayName: keycapName, spokenName: keycapName)
        }
        return PushToTalkKeyName(displayName: "Key \(keyCode)", spokenName: "key \(keyCode)")
    }

    // A layout gives control characters (or a space) for keys that print nothing, so
    // only a character with something to see names the key.
    private static func isVisibleCharacter(_ layoutCharacter: String) -> Bool {
        !layoutCharacter.isEmpty && layoutCharacter.unicodeScalars.allSatisfy { unicodeScalar in
            !CharacterSet.controlCharacters.contains(unicodeScalar)
                && !CharacterSet.whitespacesAndNewlines.contains(unicodeScalar)
        }
    }

    // Symbols are the ones macOS menus use for these keys.
    private static let nonPrintingKeyNamesByKeyCode: [Int: PushToTalkKeyName] = {
        var namesByKeyCode: [Int: PushToTalkKeyName] = [
            kVK_Space: PushToTalkKeyName(displayName: "Space", spokenName: "space"),
            kVK_Return: PushToTalkKeyName(displayName: "↩", spokenName: "return"),
            kVK_ANSI_KeypadEnter: PushToTalkKeyName(displayName: "⌤", spokenName: "enter"),
            kVK_Tab: PushToTalkKeyName(displayName: "⇥", spokenName: "tab"),
            kVK_Delete: PushToTalkKeyName(displayName: "⌫", spokenName: "delete"),
            kVK_ForwardDelete: PushToTalkKeyName(displayName: "⌦", spokenName: "forward delete"),
            kVK_Escape: PushToTalkKeyName(displayName: "⎋", spokenName: "escape"),
            kVK_LeftArrow: PushToTalkKeyName(displayName: "←", spokenName: "left arrow"),
            kVK_RightArrow: PushToTalkKeyName(displayName: "→", spokenName: "right arrow"),
            kVK_UpArrow: PushToTalkKeyName(displayName: "↑", spokenName: "up arrow"),
            kVK_DownArrow: PushToTalkKeyName(displayName: "↓", spokenName: "down arrow"),
            kVK_Home: PushToTalkKeyName(displayName: "↖", spokenName: "home"),
            kVK_End: PushToTalkKeyName(displayName: "↘", spokenName: "end"),
            kVK_PageUp: PushToTalkKeyName(displayName: "⇞", spokenName: "page up"),
            kVK_PageDown: PushToTalkKeyName(displayName: "⇟", spokenName: "page down"),
            kVK_Help: PushToTalkKeyName(displayName: "Help", spokenName: "help"),
            kVK_ANSI_KeypadClear: PushToTalkKeyName(displayName: "⌧", spokenName: "clear"),
        ]
        let functionKeyCodesInOrder = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
            kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
        ]
        for (functionKeyIndex, functionKeyCode) in functionKeyCodesInOrder.enumerated() {
            let functionKeyNumber = functionKeyIndex + 1
            namesByKeyCode[functionKeyCode] = PushToTalkKeyName(
                displayName: "F\(functionKeyNumber)",
                spokenName: "f\(functionKeyNumber)"
            )
        }
        return namesByKeyCode
    }()
}

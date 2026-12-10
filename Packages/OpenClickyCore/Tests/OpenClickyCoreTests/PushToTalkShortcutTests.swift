import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import OpenClickyCore

struct PushToTalkShortcutPressTrackerTests {
    private func transitions(
        for pushToTalkShortcut: PushToTalkShortcut,
        _ inputEvents: [PushToTalkShortcutInputEvent]
    ) -> [PushToTalkShortcutTransition] {
        var pressTracker = PushToTalkShortcutPressTracker(pushToTalkShortcut: pushToTalkShortcut)
        return inputEvents.map { pressTracker.handle($0) }
    }

    private static func held(_ heldModifierKeys: Set<PushToTalkModifierKey>) -> PushToTalkShortcutInputEvent {
        .modifierKeysChanged(heldModifierKeys: heldModifierKeys)
    }

    // The default behaves like the hardcoded control + option it replaces: pressed once
    // both are down (in either order), not released by adding a modifier, released by
    // letting go of either one.
    @Test func defaultControlOptionPressesAndReleasesLikeBefore() {
        let defaultShortcut = PushToTalkShortcut.defaultShortcut
        #expect(transitions(for: defaultShortcut, [
            Self.held([.control]), Self.held([.control, .option]), Self.held([.option]), Self.held([]),
        ]) == [.none, .pressed, .released, .none])
        #expect(transitions(for: defaultShortcut, [
            Self.held([.option]), Self.held([.option, .control]), Self.held([.control]),
        ]) == [.none, .pressed, .released])
        #expect(transitions(for: defaultShortcut, [
            Self.held([.control, .option]), Self.held([.control, .option, .shift]),
            Self.held([.control, .option]), Self.held([.control]),
        ]) == [.pressed, .none, .none, .released])
    }

    @Test func modifierOnlyIgnoresHotKeyEventsAndRepeats() {
        #expect(transitions(for: .defaultShortcut, [
            .hotKeyPressed, Self.held([.control, .option]), Self.held([.control, .option]), .hotKeyReleased,
        ]) == [.none, .pressed, .none, .none])
    }

    // Holding extra modifiers isn't the shortcut, so another app's ⌃⌥⌘ shortcut with all
    // three keys going down together doesn't start listening.
    @Test func modifierOnlyNeedsExactlyItsModifiersToPress() {
        #expect(transitions(for: .defaultShortcut, [
            Self.held([.control, .option, .command]), Self.held([.control, .option]),
        ]) == [.none, .pressed])
        let shiftCommand = PushToTalkShortcut(modifierKeys: [.shift, .command], keyCode: nil)
        #expect(transitions(for: shiftCommand, [
            Self.held([.control, .option]), Self.held([.command]), Self.held([.command, .shift]), Self.held([]),
        ]) == [.none, .none, .pressed, .released])
    }

    @Test func keyShortcutFollowsTheHotKeyAndIgnoresModifierChanges() {
        let commandShiftSpace = PushToTalkShortcut(modifierKeys: [.command, .shift], keyCode: UInt16(kVK_Space))
        #expect(transitions(for: commandShiftSpace, [
            Self.held([.command, .shift]), .hotKeyPressed, .hotKeyPressed, .hotKeyReleased,
        ]) == [.none, .pressed, .none, .released])
    }

    // Letting go of the modifiers before the key keeps it pressed until the key comes up,
    // and a release without a press (the key was down when the hot key was registered)
    // does nothing.
    @Test func keyShortcutReleasesOnKeyUpEvenAfterModifiersAreReleased() {
        let commandShiftSpace = PushToTalkShortcut(modifierKeys: [.command, .shift], keyCode: UInt16(kVK_Space))
        #expect(transitions(for: commandShiftSpace, [
            .hotKeyReleased, .hotKeyPressed, Self.held([]), .hotKeyReleased,
        ]) == [.none, .pressed, .none, .released])
    }
}

struct PushToTalkShortcutValidationTests {
    private static let systemKeyboardShortcuts = [
        SystemKeyboardShortcut(keyCode: UInt16(kVK_Space), modifierKeys: [.command]),
        SystemKeyboardShortcut(keyCode: UInt16(kVK_Escape), modifierKeys: [.option, .command]),
    ]

    private func rejection(_ modifierKeys: Set<PushToTalkModifierKey>, _ keyCode: Int?) -> PushToTalkShortcutRejection? {
        PushToTalkShortcut(modifierKeys: modifierKeys, keyCode: keyCode.map { UInt16($0) })
            .rejection(systemKeyboardShortcuts: Self.systemKeyboardShortcuts)
    }

    @Test func acceptsUsableShortcuts() {
        #expect(rejection([.control, .option], nil) == nil)
        #expect(rejection([.shift, .command], nil) == nil)
        #expect(rejection([.command, .shift], kVK_Space) == nil)
        #expect(rejection([.control, .option], kVK_Space) == nil)
        #expect(rejection([.control], kVK_ANSI_K) == nil)
        #expect(rejection([.option, .command], kVK_ANSI_K) == nil)
    }

    @Test func refusesKeysThatAreTyping() {
        #expect(rejection([], kVK_ANSI_A) == .keyNeedsControlOrCommand)
        #expect(rejection([.shift], kVK_ANSI_A) == .keyNeedsControlOrCommand)
        #expect(rejection([], kVK_F5) == .keyNeedsControlOrCommand)
        #expect(rejection([.option], kVK_Space) == .keyNeedsControlOrCommand)
        #expect(rejection([.option, .shift], kVK_ANSI_L) == .keyNeedsControlOrCommand)
    }

    @Test func refusesCommandWithOnlyOneKey() {
        #expect(rejection([.command], kVK_ANSI_C) == .commandWithOnlyOneKeyIsAnAppShortcut)
    }

    @Test func refusesASingleModifierOnItsOwn() {
        #expect(rejection([.option], nil) == .modifierOnlyNeedsTwoModifiers)
        #expect(rejection([.command], nil) == .modifierOnlyNeedsTwoModifiers)
        #expect(rejection([], nil) == .modifierOnlyNeedsTwoModifiers)
    }

    private func conflict(
        _ modifierKeys: Set<PushToTalkModifierKey>, _ keyCode: Int?,
        with otherModifierKeys: Set<PushToTalkModifierKey>, _ otherKeyCode: Int?
    ) -> PushToTalkShortcutRejection? {
        PushToTalkShortcut(modifierKeys: modifierKeys, keyCode: keyCode.map { UInt16($0) })
            .conflictRejection(
                withShortcut: PushToTalkShortcut(modifierKeys: otherModifierKeys, keyCode: otherKeyCode.map { UInt16($0) }),
                usedFor: .pushToTalk
            )
    }

    @Test func refusesTheSameShortcutAsAnotherPurpose() {
        #expect(conflict([.control, .option], nil, with: [.control, .option], nil) == .sameAsShortcut(for: .pushToTalk))
        #expect(conflict([.command, .shift], kVK_Space, with: [.shift, .command], kVK_Space) == .sameAsShortcut(for: .pushToTalk))
        #expect(PushToTalkShortcutRejection.sameAsShortcut(for: .pushToTalk).explanation == "Already used for push to talk.")
    }

    // ⌃⌥ is pressed on the way to ⌃⌥⇧ and to ⌃⌥K, whichever is the new shortcut.
    @Test func refusesShortcutsThatPassThroughAModifierOnlyOne() {
        #expect(conflict([.control, .option, .shift], nil, with: [.control, .option], nil) == .overlapsShortcut(for: .pushToTalk))
        #expect(conflict([.control, .option], nil, with: [.control, .option, .shift], nil) == .overlapsShortcut(for: .pushToTalk))
        #expect(conflict([.control, .option], kVK_ANSI_K, with: [.control, .option], nil) == .overlapsShortcut(for: .pushToTalk))
        #expect(conflict([.control, .option, .command], kVK_ANSI_K, with: [.control, .option], nil) == .overlapsShortcut(for: .pushToTalk))
        #expect(conflict([.control, .option], nil, with: [.control, .option, .command], kVK_ANSI_K) == .overlapsShortcut(for: .pushToTalk))
    }

    @Test func acceptsShortcutsThatCanBePressedApart() {
        // Neither set of modifiers contains the other.
        #expect(conflict([.control, .shift], nil, with: [.control, .option], nil) == nil)
        #expect(conflict([.control, .command], kVK_ANSI_K, with: [.control, .option], nil) == nil)
        // Keys are matched exactly by Carbon, so only the same key and modifiers clash.
        #expect(conflict([.control, .option], kVK_ANSI_K, with: [.control, .option], kVK_ANSI_J) == nil)
        #expect(conflict([.control, .option, .shift], kVK_ANSI_K, with: [.control, .option], kVK_ANSI_K) == nil)
    }

    @Test func refusesShortcutsMacOSUses() {
        #expect(rejection([.command], kVK_Space) == .usedByMacOS)
        #expect(rejection([.option, .command], kVK_Escape) == .usedByMacOS)
        // Same key, different modifiers, is free.
        #expect(rejection([.option, .command], kVK_Space) == nil)
    }

    // Shapes CopySymbolicHotKeys returns on macOS: Carbon modifier bits, sometimes with
    // the Fn bit (1 << 17) on arrow keys, disabled entries, and 0xFFFF for "no key".
    @Test func readsEnabledSystemShortcutsFromSymbolicHotKeys() {
        let symbolicHotKeyDictionaries: [[String: Any]] = [
            [kHISymbolicHotKeyCode as String: kVK_Space, kHISymbolicHotKeyModifiers as String: cmdKey, kHISymbolicHotKeyEnabled as String: true],
            [kHISymbolicHotKeyCode as String: kVK_LeftArrow, kHISymbolicHotKeyModifiers as String: controlKey | (1 << 17), kHISymbolicHotKeyEnabled as String: true],
            [kHISymbolicHotKeyCode as String: kVK_ANSI_3, kHISymbolicHotKeyModifiers as String: cmdKey | shiftKey, kHISymbolicHotKeyEnabled as String: false],
            [kHISymbolicHotKeyCode as String: 0xFFFF, kHISymbolicHotKeyModifiers as String: 0, kHISymbolicHotKeyEnabled as String: true],
        ]
        #expect(SystemKeyboardShortcut.enabledShortcuts(fromSymbolicHotKeyDictionaries: symbolicHotKeyDictionaries) == [
            SystemKeyboardShortcut(keyCode: UInt16(kVK_Space), modifierKeys: [.command]),
            SystemKeyboardShortcut(keyCode: UInt16(kVK_LeftArrow), modifierKeys: [.control]),
        ])
    }
}

struct PushToTalkShortcutRecordingTests {
    @Test func pressingAKeyRecordsItWithTheHeldModifiers() {
        var recording = PushToTalkShortcutRecording()
        #expect(recording.modifierKeysChanged(heldModifierKeys: [.shift]) == .continueRecording(heldModifierKeys: [.shift]))
        #expect(recording.modifierKeysChanged(heldModifierKeys: [.shift, .command]) == .continueRecording(heldModifierKeys: [.shift, .command]))
        #expect(recording.keyPressed(keyCode: UInt16(kVK_Space), heldModifierKeys: [.shift, .command])
            == .recorded(PushToTalkShortcut(modifierKeys: [.shift, .command], keyCode: UInt16(kVK_Space))))
    }

    @Test func releasingEveryModifierRecordsTheLargestSetHeldTogether() {
        var recording = PushToTalkShortcutRecording()
        _ = recording.modifierKeysChanged(heldModifierKeys: [.control])
        _ = recording.modifierKeysChanged(heldModifierKeys: [.control, .option])
        #expect(recording.modifierKeysChanged(heldModifierKeys: [.option]) == .continueRecording(heldModifierKeys: [.option]))
        #expect(recording.modifierKeysChanged(heldModifierKeys: []) == .recorded(.defaultShortcut))
    }

    @Test func escapeAloneCancelsButEscapeWithModifiersRecords() {
        var recording = PushToTalkShortcutRecording()
        #expect(recording.keyPressed(keyCode: UInt16(kVK_Escape), heldModifierKeys: []) == .cancelled)
        #expect(recording.keyPressed(keyCode: UInt16(kVK_Escape), heldModifierKeys: [.control, .option])
            == .recorded(PushToTalkShortcut(modifierKeys: [.control, .option], keyCode: UInt16(kVK_Escape))))
    }

    @Test func noModifiersHeldYetIsStillRecording() {
        var recording = PushToTalkShortcutRecording()
        #expect(recording.modifierKeysChanged(heldModifierKeys: []) == .continueRecording(heldModifierKeys: []))
    }
}

struct PushToTalkShortcutFormattingTests {
    private static let spaceKeyName = PushToTalkKeyName.forKey(keyCode: UInt16(kVK_Space), layoutCharacter: " ")

    @Test func modifiersAreDrawnInMacOSOrderAndSpokenNaturally() {
        #expect(PushToTalkShortcut.defaultShortcut.displayText(keyName: nil) == "⌃⌥")
        #expect(PushToTalkShortcut.defaultShortcut.spokenText(keyName: nil) == "control option")

        let commandShiftSpace = PushToTalkShortcut(modifierKeys: [.command, .shift], keyCode: UInt16(kVK_Space))
        #expect(commandShiftSpace.displayText(keyName: Self.spaceKeyName) == "⇧⌘Space")
        #expect(commandShiftSpace.spokenText(keyName: Self.spaceKeyName) == "command shift space")

        let everyModifier = PushToTalkShortcut(modifierKeys: Set(PushToTalkModifierKey.allCases), keyCode: nil)
        #expect(everyModifier.displayText(keyName: nil) == "⌃⌥⇧⌘")
        #expect(everyModifier.spokenText(keyName: nil) == "control option command shift")
    }

    // Printing keys are named by the layout's character, whatever key code they are.
    @Test func printingKeysUseTheLayoutCharacter() {
        let germanZKeyName = PushToTalkKeyName.forKey(keyCode: UInt16(kVK_ANSI_Y), layoutCharacter: "z")
        #expect(germanZKeyName == PushToTalkKeyName(displayName: "Z", spokenName: "Z"))
        let optionCommandZ = PushToTalkShortcut(modifierKeys: [.option, .command], keyCode: UInt16(kVK_ANSI_Y))
        #expect(optionCommandZ.displayText(keyName: germanZKeyName) == "⌥⌘Z")
        #expect(optionCommandZ.spokenText(keyName: germanZKeyName) == "option command Z")

        // ß has no single-character capital, so it keeps its own name rather than "SS".
        let germanSharpSKeyName = PushToTalkKeyName.forKey(keyCode: UInt16(kVK_ANSI_Minus), layoutCharacter: "ß")
        #expect(germanSharpSKeyName == PushToTalkKeyName(displayName: "ß", spokenName: "ß"))
    }

    // Layouts give control characters (or a space) for these keys, never a name.
    @Test func nonPrintingKeysAreNamedByKeyCode() {
        #expect(Self.spaceKeyName == PushToTalkKeyName(displayName: "Space", spokenName: "space"))
        #expect(PushToTalkKeyName.forKey(keyCode: UInt16(kVK_Return), layoutCharacter: "\r") == PushToTalkKeyName(displayName: "↩", spokenName: "return"))
        #expect(PushToTalkKeyName.forKey(keyCode: UInt16(kVK_F5), layoutCharacter: "\u{10}") == PushToTalkKeyName(displayName: "F5", spokenName: "f5"))
        #expect(PushToTalkKeyName.forKey(keyCode: UInt16(kVK_F20), layoutCharacter: nil) == PushToTalkKeyName(displayName: "F20", spokenName: "f20"))
    }

    @Test func aKeyWithNoNameFallsBackToItsCode() {
        #expect(PushToTalkKeyName.forKey(keyCode: 200, layoutCharacter: "\u{1}") == PushToTalkKeyName(displayName: "Key 200", spokenName: "key 200"))
        #expect(PushToTalkKeyName.forKey(keyCode: 200, layoutCharacter: nil) == PushToTalkKeyName(displayName: "Key 200", spokenName: "key 200"))
    }
}

struct PushToTalkShortcutCodableTests {
    @Test func roundTripsThroughJSON() throws {
        let pushToTalkShortcuts = [
            PushToTalkShortcut.defaultShortcut,
            PushToTalkShortcut(modifierKeys: [.command, .shift], keyCode: UInt16(kVK_Space)),
        ]
        for pushToTalkShortcut in pushToTalkShortcuts {
            let encodedShortcut = try JSONEncoder().encode(pushToTalkShortcut)
            #expect(try JSONDecoder().decode(PushToTalkShortcut.self, from: encodedShortcut) == pushToTalkShortcut)
        }
    }

    @Test func decodesTheSavedFormat() throws {
        let savedShortcut = Data(#"{"modifierKeys":["option","control"]}"#.utf8)
        #expect(try JSONDecoder().decode(PushToTalkShortcut.self, from: savedShortcut) == .defaultShortcut)
    }

    @Test func refusesAnUnknownModifier() {
        let savedShortcut = Data(#"{"modifierKeys":["hyper"],"keyCode":49}"#.utf8)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(PushToTalkShortcut.self, from: savedShortcut)
        }
    }

    @Test func readsModifierKeysFromEventAndCarbonFlags() {
        let eventFlags = CGEventFlags([.maskControl, .maskAlternate, .maskSecondaryFn, .maskAlphaShift])
        #expect(PushToTalkModifierKey.heldModifierKeys(eventFlagsRawValue: eventFlags.rawValue) == [.control, .option])
        #expect(PushToTalkShortcut(modifierKeys: [.command, .shift], keyCode: 49).carbonModifiers == UInt32(cmdKey | shiftKey))
        #expect(PushToTalkModifierKey.modifierKeys(carbonModifiers: UInt32(optionKey | cmdKey)) == [.option, .command])
    }
}

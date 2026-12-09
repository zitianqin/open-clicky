//
//  PushToTalkShortcutRecorder.swift
//  OpenClicky
//
//  Records a new push-to-talk shortcut in the Settings window, and names
//  shortcuts with the user's keyboard layout for everything that shows or
//  says them.
//

import AppKit
import Carbon.HIToolbox
import Combine
import OpenClickyCore

extension PushToTalkShortcut {
    /// How the UI draws the shortcut, like "⌃⌥" or "⇧⌘Space". Read on every
    /// use, so a keyboard layout change shows up the next time it's drawn.
    var displayTextForCurrentKeyboardLayout: String {
        displayText(keyName: keyNameForCurrentKeyboardLayout)
    }

    /// How a sentence says the shortcut, like "control option" or "command
    /// shift space": the onboarding prompt and VoiceOver use it.
    var spokenTextForCurrentKeyboardLayout: String {
        spokenText(keyName: keyNameForCurrentKeyboardLayout)
    }

    private var keyNameForCurrentKeyboardLayout: PushToTalkKeyName? {
        guard let keyCode else { return nil }
        return PushToTalkKeyName.forKey(
            keyCode: keyCode,
            layoutCharacter: Self.characterTypedByKeyInCurrentKeyboardLayout(keyCode: keyCode)
        )
    }

    /// The character `keyCode` types with no modifiers in the user's current
    /// keyboard layout, the way the layout labels its keys (so the key at
    /// the US "Z" position reads "Y" on a German layout). Nil if the layout
    /// has no key map, as with some input methods.
    private static func characterTypedByKeyInCurrentKeyboardLayout(keyCode: UInt16) -> String? {
        guard let currentKeyboardLayoutInputSource = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let keyboardLayoutDataPointer = TISGetInputSourceProperty(currentKeyboardLayoutInputSource, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let keyboardLayoutData = Unmanaged<CFData>.fromOpaque(keyboardLayoutDataPointer).takeUnretainedValue() as Data

        return keyboardLayoutData.withUnsafeBytes { keyboardLayoutBytes -> String? in
            guard let keyboardLayout = keyboardLayoutBytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else {
                return nil
            }
            // A dead key (like ´ on many layouts) would otherwise type nothing
            // and wait for the next key; this asks for the key's own character.
            var deadKeyState: UInt32 = 0
            let maximumCharacterCount = 4
            var typedCharacters = [UniChar](repeating: 0, count: maximumCharacterCount)
            var typedCharacterCount = 0
            let translateStatus = UCKeyTranslate(
                keyboardLayout,
                keyCode,
                UInt16(kUCKeyActionDisplay),
                0,
                UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                maximumCharacterCount,
                &typedCharacterCount,
                &typedCharacters
            )
            guard translateStatus == noErr else { return nil }
            return String(utf16CodeUnits: typedCharacters, count: typedCharacterCount)
        }
    }
}

/// Runs one recording at a time for the Shortcut tab. While recording:
/// - the global listener is suspended, so the old shortcut can't start
///   dictation;
/// - macOS's own shortcuts are switched off (`PushSymbolicHotKeyMode`), so
///   pressing one, like ⌘Space, reaches this window and can be refused,
///   instead of opening Spotlight; macOS turns them back on by itself if
///   OpenClicky stops being the active app;
/// - key events in OpenClicky are captured and kept from the window, so Esc
///   or ⌘W record (or cancel) instead of closing it.
/// Recording ends on a recorded combination, Esc, the Cancel button, leaving
/// the tab, closing the window or switching to another app.
@MainActor
final class PushToTalkShortcutRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    /// The modifiers held right now while recording, shown as they're pressed.
    @Published private(set) var heldModifierKeysWhileRecording: Set<PushToTalkModifierKey> = []
    /// Why the last recorded combination was refused; cleared by the next
    /// recording or reset.
    @Published private(set) var lastRejectionExplanation: String?

    private let globalPushToTalkShortcutMonitor: GlobalPushToTalkShortcutMonitor
    private var shortcutRecording = PushToTalkShortcutRecording()
    private var localKeyEventMonitor: Any?
    private var symbolicHotKeyModeToken: UnsafeMutableRawPointer?
    private var applicationResignActiveCancellable: AnyCancellable?

    init(globalPushToTalkShortcutMonitor: GlobalPushToTalkShortcutMonitor) {
        self.globalPushToTalkShortcutMonitor = globalPushToTalkShortcutMonitor
    }

    func startRecording() {
        guard !isRecording else { return }
        // Recording reads keys with a local monitor and ends when the app resigns active,
        // so it only makes sense while OpenClicky is the active app. Starting it from a
        // background window (VoiceOver can press Record without activating) would suspend
        // push-to-talk with nothing to end the recording.
        guard NSApp.isActive else {
            NSApp.activate()
            return
        }
        isRecording = true
        heldModifierKeysWhileRecording = []
        lastRejectionExplanation = nil
        shortcutRecording = PushToTalkShortcutRecording()

        globalPushToTalkShortcutMonitor.suspendForShortcutRecording()
        // OpenClicky is active here (checked above), which is what lets macOS undo this
        // mode by itself if the app stops being frontmost before recording ends.
        symbolicHotKeyModeToken = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabled))

        localKeyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] keyEvent in
            guard let self else { return keyEvent }
            self.handleKeyEventWhileRecording(keyEvent)
            // Swallowed, so the window doesn't act on keys being recorded.
            return nil
        }

        // Local monitors only see OpenClicky's events, and macOS restores its
        // shortcuts when OpenClicky stops being active, so recording can't go on.
        applicationResignActiveCancellable = NotificationCenter.default
            .publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                self?.cancelRecording()
            }
    }

    func cancelRecording() {
        guard isRecording else { return }
        endRecording()
    }

    func resetToDefaultShortcut() {
        cancelRecording()
        lastRejectionExplanation = globalPushToTalkShortcutMonitor
            .changePushToTalkShortcut(to: .defaultShortcut)?
            .explanation
    }

    private func handleKeyEventWhileRecording(_ keyEvent: NSEvent) {
        let heldModifierKeys = PushToTalkModifierKey.heldModifierKeys(eventFlagsRawValue: UInt64(keyEvent.modifierFlags.rawValue))
        let recordingStep: PushToTalkShortcutRecordingStep
        switch keyEvent.type {
        case .flagsChanged:
            recordingStep = shortcutRecording.modifierKeysChanged(heldModifierKeys: heldModifierKeys)
        case .keyDown:
            guard !keyEvent.isARepeat else { return }
            recordingStep = shortcutRecording.keyPressed(keyCode: keyEvent.keyCode, heldModifierKeys: heldModifierKeys)
        default:
            return
        }

        switch recordingStep {
        case .continueRecording(let currentlyHeldModifierKeys):
            heldModifierKeysWhileRecording = currentlyHeldModifierKeys
        case .cancelled:
            endRecording()
        case .recorded(let recordedShortcut):
            // Recording ends first, so macOS's shortcuts are switched back on
            // before they're read for the check, and a refused shortcut leaves
            // the old one listening again.
            endRecording()
            if let rejection = globalPushToTalkShortcutMonitor.changePushToTalkShortcut(to: recordedShortcut) {
                lastRejectionExplanation = "\(recordedShortcut.displayTextForCurrentKeyboardLayout): \(rejection.explanation)"
            }
        }
    }

    private func endRecording() {
        if let localKeyEventMonitor {
            NSEvent.removeMonitor(localKeyEventMonitor)
            self.localKeyEventMonitor = nil
        }
        if let symbolicHotKeyModeToken {
            PopSymbolicHotKeyMode(symbolicHotKeyModeToken)
            self.symbolicHotKeyModeToken = nil
        }
        applicationResignActiveCancellable = nil
        isRecording = false
        heldModifierKeysWhileRecording = []
        globalPushToTalkShortcutMonitor.resumeAfterShortcutRecording()
    }
}

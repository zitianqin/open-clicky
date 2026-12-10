//
//  ShortcutRecorder.swift
//  OpenClicky
//
//  Records a new shortcut for one purpose (push to talk, dictation) in the
//  Settings window, and names shortcuts with the user's keyboard layout for
//  everything that shows or says them.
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

    /// The key named the way the user's current layout labels it (the key at
    /// the US "Z" position reads "Y" on a German layout).
    private var keyNameForCurrentKeyboardLayout: PushToTalkKeyName? {
        guard let keyCode else { return nil }
        let layoutCharacter = TISCopyCurrentKeyboardLayoutInputSource().flatMap { currentKeyboardLayoutInputSource in
            KeyboardLayoutTranslation.characterTyped(
                byKeyCode: keyCode,
                carbonModifiers: 0,
                keyAction: kUCKeyActionDisplay,
                in: currentKeyboardLayoutInputSource.takeRetainedValue()
            )
        }
        return PushToTalkKeyName.forKey(keyCode: keyCode, layoutCharacter: layoutCharacter)
    }
}

/// Runs one recording at a time for the Shortcut tab, for whichever purpose's
/// Record button was pressed. While recording:
/// - the global listener is suspended, so an old shortcut can't start
///   listening while the user is pressing keys;
/// - macOS's own shortcuts are switched off (`PushSymbolicHotKeyMode`), so
///   pressing one, like ⌘Space, reaches this window and can be refused,
///   instead of opening Spotlight; macOS turns them back on by itself if
///   OpenClicky stops being the active app;
/// - key events in OpenClicky are captured and kept from the window, so Esc
///   or ⌘W record (or cancel) instead of closing it.
/// Recording ends on a recorded combination, Esc, the Cancel button, another
/// purpose's Record button, leaving the tab, closing the window or switching
/// to another app.
@MainActor
final class ShortcutRecorder: ObservableObject {
    /// The purpose being recorded for, or nil while not recording.
    @Published private(set) var recordingPurpose: ShortcutPurpose?
    /// The modifiers held right now while recording, shown as they're pressed.
    @Published private(set) var heldModifierKeysWhileRecording: Set<PushToTalkModifierKey> = []
    /// Why the last change to each purpose's shortcut was refused; cleared
    /// by that purpose's next recording or reset.
    @Published private(set) var lastRejectionExplanationsByPurpose: [ShortcutPurpose: String] = [:]

    private let globalShortcutMonitor: GlobalShortcutMonitor
    private var shortcutRecording = PushToTalkShortcutRecording()
    private var localKeyEventMonitor: Any?
    private var symbolicHotKeyModeToken: UnsafeMutableRawPointer?
    private var applicationResignActiveCancellable: AnyCancellable?

    init(globalShortcutMonitor: GlobalShortcutMonitor) {
        self.globalShortcutMonitor = globalShortcutMonitor
    }

    func startRecording(for shortcutPurpose: ShortcutPurpose) {
        // One recording at a time: the listener is suspended once, and the
        // key monitor can serve only one purpose.
        cancelRecording()
        // Recording reads keys with a local monitor and ends when the app resigns active,
        // so it only makes sense while OpenClicky is the active app. Starting it from a
        // background window (VoiceOver can press Record without activating) would suspend
        // the shortcuts with nothing to end the recording.
        guard NSApp.isActive else {
            NSApp.activate()
            return
        }
        recordingPurpose = shortcutPurpose
        heldModifierKeysWhileRecording = []
        lastRejectionExplanationsByPurpose[shortcutPurpose] = nil
        shortcutRecording = PushToTalkShortcutRecording()

        globalShortcutMonitor.suspendForShortcutRecording()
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
        guard recordingPurpose != nil else { return }
        endRecording()
    }

    /// Push to talk goes back to ⌃⌥; dictation, which has no default, is
    /// turned off.
    func resetShortcutToDefault(for shortcutPurpose: ShortcutPurpose) {
        cancelRecording()
        lastRejectionExplanationsByPurpose[shortcutPurpose] = globalShortcutMonitor
            .resetShortcutToDefault(for: shortcutPurpose)?
            .explanation
    }

    private func handleKeyEventWhileRecording(_ keyEvent: NSEvent) {
        guard let recordingPurpose else { return }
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
            if let rejection = globalShortcutMonitor.changeShortcut(for: recordingPurpose, to: recordedShortcut) {
                lastRejectionExplanationsByPurpose[recordingPurpose] = "\(recordedShortcut.displayTextForCurrentKeyboardLayout): \(rejection.explanation)"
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
        recordingPurpose = nil
        heldModifierKeysWhileRecording = []
        globalShortcutMonitor.resumeAfterShortcutRecording()
    }
}

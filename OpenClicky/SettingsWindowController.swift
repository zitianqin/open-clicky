//
//  SettingsWindowController.swift
//  OpenClicky
//
//  Owns OpenClicky's one Settings window: an ordinary titled NSWindow that
//  hosts SettingsView. Opened from the panel's "Settings…" button and from
//  the app menu's Settings… command (cmd+,), which OpenClickyApp points here.
//

import AppKit
import SwiftUI

/// Created once by CompanionAppDelegate; the window is made on first use and
/// kept (hidden) after it's closed, so reopening it keeps the last tab.
///
/// Why an NSWindow and not SwiftUI's `Settings` scene: OpenClicky is a menu
/// bar app that is almost never the active app, so opening settings has to
/// activate the app first or the window opens behind the app the user is in,
/// and the launch-at-login status has to be re-read on every opening (it
/// can't be observed). Owning the window gives both one obvious place, and
/// the panel's button and the menu command share one `showSettingsWindow()`
/// instead of reaching for the scene's `openSettings` action, which isn't
/// available to the panel's view (it's hosted outside any SwiftUI scene).
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let companionManager: CompanionManager
    private let launchAtLoginManager = LaunchAtLoginManager()
    private var settingsWindow: NSWindow?

    init(companionManager: CompanionManager) {
        self.companionManager = companionManager
        super.init()
    }

    /// Brings the settings window to the front, creating it the first time.
    func showSettingsWindow() {
        let settingsWindow = settingsWindow ?? makeSettingsWindow()
        self.settingsWindow = settingsWindow

        if !settingsWindow.isVisible {
            launchAtLoginManager.refreshRegistrationStatusWhenSettingsWindowOpens()
        }

        // OpenClicky has no Dock icon and is usually not the active app, so
        // without activating it the window would open behind the user's app.
        NSApp.activate()
        settingsWindow.makeKeyAndOrderFront(nil)
    }

    /// The user may have changed Login Items in System Settings while this
    /// window stayed open in the background (for example to approve
    /// OpenClicky), so the status is re-read whenever they come back to it.
    func windowDidBecomeKey(_ notification: Notification) {
        launchAtLoginManager.refreshRegistrationStatus()
    }

    private func makeSettingsWindow() -> NSWindow {
        let settingsView = SettingsView(
            companionManager: companionManager,
            launchAtLoginManager: launchAtLoginManager,
            localSpeechSynthesizer: companionManager.localSpeechSynthesizer
        )
        // The hosting controller sizes the window to the SwiftUI content, so
        // switching tabs or showing a hint line re-fits the window.
        let settingsHostingController = NSHostingController(rootView: settingsView)

        let window = KeyboardClosableSettingsWindow(contentViewController: settingsHostingController)
        window.styleMask = [.titled, .closable]
        window.title = "OpenClicky Settings"
        // The title bar takes the content's dark DS background, so the
        // window reads as one surface like the menu bar panel.
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(DS.Colors.background)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }
}

/// SwiftUI's main menu for this menu bar app has no File menu, so there is
/// no Close item to give the window cmd+W. The window handles cmd+W and Esc
/// itself, so it closes from the keyboard like any settings window.
private final class KeyboardClosableSettingsWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let pressedModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if pressedModifierFlags == .command && event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

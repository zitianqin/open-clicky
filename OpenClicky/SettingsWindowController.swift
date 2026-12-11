//
//  SettingsWindowController.swift
//  OpenClicky
//
//  Owns OpenClicky's one Settings window: an ordinary titled NSWindow that
//  hosts SettingsView. Opened from the panel's "Settings…" button and from
//  the app menu's Settings… command (cmd+,), which OpenClickyApp points here.
//

import AppKit
import Combine
import OpenClickyCore
import SwiftUI

/// What the settings window is showing, owned by SettingsWindowController so
/// it knows when the Voice tab is actually on screen.
@MainActor
final class SettingsWindowState: ObservableObject {
    @Published var selectedSettingsTab: SettingsTab = .general
    @Published var isSettingsWindowVisible = false
    /// The routine the Routines tab marks and scrolls to, so a routine the
    /// user just asked for by voice is found at once (S6 sets it with the
    /// tab). Cleared when the window closes or the user leaves the tab.
    @Published var highlightedRoutineID: RoutineID?
}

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
    private let appUpdater: AppUpdater
    private let launchAtLoginManager = LaunchAtLoginManager()
    private let shortcutRecorder: ShortcutRecorder
    private let settingsWindowState = SettingsWindowState()
    private var settingsWindow: NSWindow?
    private var microphoneLevelMeterVisibilityCancellable: AnyCancellable?
    private var routineReviewRequestCancellable: AnyCancellable?

    init(companionManager: CompanionManager, appUpdater: AppUpdater) {
        self.companionManager = companionManager
        self.appUpdater = appUpdater
        self.shortcutRecorder = ShortcutRecorder(
            globalShortcutMonitor: companionManager.globalShortcutMonitor
        )
        super.init()
        bindMicrophoneLevelMeterToVoiceTabVisibility()
        routineReviewRequestCancellable = companionManager.routineReviewRequested
            .sink { [weak self] routineReviewRequest in
                self?.presentRoutineForReview(routineReviewRequest.createdRoutineID, opening: routineReviewRequest.opening)
            }
    }

    /// A routine the chat just created waits for the user's Turn on. When
    /// the user isn't busy (`RoutineReviewOpening`), the window opens on
    /// Routines with its row highlighted: they asked for it a moment ago, and
    /// the brief is read before it can ever run. Otherwise nothing is opened
    /// or activated; the row is only marked, so it's highlighted the next
    /// time they open Settings. The highlight is set before the tab, so the
    /// tab scrolls to the row as it appears. A window already open on another
    /// tab keeps that tab: switching it under the user would be its own
    /// interruption, and the highlight shows when they go to Routines.
    private func presentRoutineForReview(_ createdRoutineID: RoutineID, opening: RoutineReviewOpening) {
        settingsWindowState.highlightedRoutineID = createdRoutineID
        switch opening {
        case .openSettingsOnRoutine:
            settingsWindowState.selectedSettingsTab = .routines
            showSettingsWindow()
        case .highlightRoutineForNextOpening:
            if !settingsWindowState.isSettingsWindowVisible {
                settingsWindowState.selectedSettingsTab = .routines
            }
        }
    }

    /// The Microphone row's level meter listens only while the Voice tab is on
    /// screen and microphone access is granted (granting it while the tab is
    /// open starts the meter). The window is kept, hidden, after it closes, so
    /// SwiftUI's appear and disappear events can't be relied on for this; the
    /// window's own close and show are.
    private func bindMicrophoneLevelMeterToVoiceTabVisibility() {
        let buddyDictationManager = companionManager.buddyDictationManager
        microphoneLevelMeterVisibilityCancellable = Publishers.CombineLatest3(
            settingsWindowState.$selectedSettingsTab,
            settingsWindowState.$isSettingsWindowVisible,
            companionManager.$hasMicrophonePermission
        )
        .map { selectedSettingsTab, isSettingsWindowVisible, hasMicrophonePermission in
            selectedSettingsTab == .voice && isSettingsWindowVisible && hasMicrophonePermission
        }
        .removeDuplicates()
        .sink { shouldShowMicrophoneLevel in
            if shouldShowMicrophoneLevel {
                buddyDictationManager.startMicrophoneLevelMeter()
            } else {
                buddyDictationManager.stopMicrophoneLevelMeter()
            }
        }
    }

    /// Brings the settings window to the front, creating it the first time.
    /// The one way in, for the panel's button and cmd+,: the menu bar panel
    /// steps aside so it doesn't float over the window.
    func showSettingsWindow() {
        NotificationCenter.default.post(name: .openClickyDismissPanel, object: nil)

        let settingsWindow = settingsWindow ?? makeSettingsWindow()
        self.settingsWindow = settingsWindow

        // The on-device languages aren't read here: the window becoming key
        // reads them. From the panel's button the panel's opening has just
        // read them too, in case activation is declined and the window only
        // becomes key on the first click.
        if !settingsWindow.isVisible {
            launchAtLoginManager.refreshRegistrationStatusWhenSettingsWindowOpens()
            companionManager.calendarAccessState.refreshCalendarAccessStatus()
            companionManager.macAppsConnectorSettings.refreshAccessStates()
        }

        // OpenClicky has no Dock icon and is usually not the active app, so
        // it asks to be activated, or the window would open behind the
        // user's app. Since macOS 14 activation is cooperative: `activate()`
        // is only a request the system may decline (Apple's docs: it
        // "doesn't guarantee app activation"), and the old
        // `activate(ignoringOtherApps:)` is deprecated. So the window is also
        // ordered front regardless of activation: if the request is
        // declined, the window still appears above the user's app and
        // becomes key on the first click.
        NSApp.activate()
        settingsWindow.makeKeyAndOrderFront(nil)
        settingsWindow.orderFrontRegardless()
        settingsWindowState.isSettingsWindowVisible = true
    }

    /// Replays the onboarding tour and closes this window, so the tour and
    /// the demo's pointing aren't hidden behind it (the demo's screenshot
    /// leaves OpenClicky's own windows out, so the agent can point at
    /// something this window covers).
    private func replayOnboardingAndCloseSettingsWindow() {
        companionManager.replayOnboarding()
        settingsWindow?.performClose(nil)
    }

    /// The user may have changed Login Items, Dictation languages or
    /// calendar, reminders or contacts access in System Settings while this window stayed open in
    /// the background (for example to approve OpenClicky, download a
    /// language or revoke Calendars), or added a skill folder in Finder after
    /// Open skills folder, so all of them are re-read whenever they come back
    /// to it.
    func windowDidBecomeKey(_ notification: Notification) {
        launchAtLoginManager.refreshRegistrationStatus()
        companionManager.calendarAccessState.refreshCalendarAccessStatus()
        companionManager.macAppsConnectorSettings.refreshAccessStates()
        companionManager.speechRecognitionSettings.refreshOnDeviceListeningLanguages()
        companionManager.skillsSettings.refreshSkillLibrary()
        companionManager.browserSettings.refresh()
    }

    /// A shortcut recording only captures keys while this window is key, so
    /// it ends when the window loses focus or closes (for example when the
    /// menu bar panel opens), rather than leaving the shortcuts switched off.
    func windowDidResignKey(_ notification: Notification) {
        shortcutRecorder.cancelRecording()
    }

    func windowWillClose(_ notification: Notification) {
        shortcutRecorder.cancelRecording()
        settingsWindowState.isSettingsWindowVisible = false
        settingsWindowState.highlightedRoutineID = nil
    }

    private func makeSettingsWindow() -> NSWindow {
        let settingsView = SettingsView(
            companionManager: companionManager,
            settingsWindowState: settingsWindowState,
            launchAtLoginManager: launchAtLoginManager,
            appUpdater: appUpdater,
            localSpeechSynthesizer: companionManager.localSpeechSynthesizer,
            audioDeviceCatalog: companionManager.audioDeviceCatalog,
            speechRecognitionSettings: companionManager.speechRecognitionSettings,
            buddyDictationManager: companionManager.buddyDictationManager,
            globalShortcutMonitor: companionManager.globalShortcutMonitor,
            shortcutRecorder: shortcutRecorder,
            skillsSettings: companionManager.skillsSettings,
            connectorsSettings: companionManager.connectorsSettings,
            replayOnboarding: { [weak self] in
                self?.replayOnboardingAndCloseSettingsWindow()
            }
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
        // Caps Lock is a held state, not part of the shortcut, so it's
        // removed before comparing; otherwise cmd+W would do nothing while
        // Caps Lock is on.
        let pressedModifierFlags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting(.capsLock)
        if pressedModifierFlags == .command && event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

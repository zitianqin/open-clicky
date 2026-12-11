//
//  OpenClickyApp.swift
//  OpenClicky
//
//  Menu bar-only companion app. No dock icon, no main window — just an
//  always-available status item in the macOS menu bar. Clicking the icon
//  opens a floating panel with companion voice controls.
//

import SwiftUI

@main
struct OpenClickyApp: App {
    @NSApplicationDelegateAdaptor(CompanionAppDelegate.self) var appDelegate

    var body: some Scene {
        // The app lives in the menu bar panel and the settings window, both
        // owned by the AppDelegate. This empty Settings scene satisfies
        // SwiftUI's requirement for at least one scene and is never shown.
        //
        // LSUIElement hides the menu bar, but SwiftUI still installs its
        // standard main menu, and its key equivalents reach whichever
        // OpenClicky window is key (measured on macOS 27.2 with a key
        // non-activating panel). So text fields already get the Edit menu's
        // Undo, Redo, Cut, Copy, Paste and Select All, and no menu of our own
        // is installed. Only Settings… (cmd+,) is replaced, to open
        // OpenClicky's settings window instead of this empty scene.
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appDelegate.showSettingsWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

/// Manages the companion lifecycle: creates the menu bar panel and starts
/// the companion voice pipeline on launch, and owns the settings window.
@MainActor
final class CompanionAppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarPanelManager: MenuBarPanelManager?
    private var shelfPanelManager: ShelfPanelManager?
    private let companionManager: CompanionManager
    /// Made with the delegate, not on first use: it opens Settings on a
    /// routine the chat creates, even if Settings was never opened before.
    private let settingsWindowController: SettingsWindowController
    /// Starts Sparkle's daily update check as the app launches.
    private let appUpdater = AppUpdater()

    override init() {
        let companionManager = CompanionManager()
        self.companionManager = companionManager
        settingsWindowController = SettingsWindowController(companionManager: companionManager, appUpdater: appUpdater)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        print("🎯 OpenClicky: Starting...")
        print("🎯 OpenClicky: Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")")

        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 0])

        let appUpdater = appUpdater
        menuBarPanelManager = MenuBarPanelManager(
            companionManager: companionManager,
            scheduledUpdateReminder: appUpdater.scheduledUpdateReminder,
            checkForUpdates: { appUpdater.checkForUpdates() },
            openSettingsWindow: { [weak self] in
                self?.showSettingsWindow()
            }
        )
        shelfPanelManager = ShelfPanelManager(
            companionManager: companionManager,
            jobsModel: companionManager.jobsModel
        )
        // Also starts the background jobs: launch recovery, then the jobs
        // still waiting.
        companionManager.start()
        // Auto-open the panel if the user still needs to do something:
        // either they haven't onboarded yet, or permissions were revoked.
        if !companionManager.hasCompletedOnboarding || !companionManager.allPermissionsGranted {
            menuBarPanelManager?.showPanelOnLaunch()
        }
    }

    /// Opens the settings window, from the panel's button or cmd+,.
    func showSettingsWindow() {
        settingsWindowController.showSettingsWindow()
    }

    /// Quitting waits for the agent CLI's process and every running job's
    /// to exit, so none is left running after OpenClicky is gone (running
    /// jobs become interrupted, with Resume). `applicationWillTerminate`
    /// can't wait for async work, hence the deferred reply here.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await companionManager.shutDownAgentAndJobs()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        companionManager.stop()
    }
}

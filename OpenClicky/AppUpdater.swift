//
//  AppUpdater.swift
//  OpenClicky
//
//  Automatic updates. Sparkle runs in "OpenClicky Updater", a small app in
//  Contents/Helpers (see OpenClickyUpdater/main.swift for why), which updates
//  this app. The feed (SUFeedURL), the EdDSA public key (SUPublicEDKey) and
//  the default for automatic checks (SUEnableAutomaticChecks) stay in this
//  app's Info.plist, where Sparkle reads them; scripts/release.sh signs each
//  release and publishes its appcast.
//
//  Only builds compiled with OPENCLICKY_SELF_UPDATE (the Release
//  configuration) ever start the updater. A Debug build shares the release's
//  defaults domain, so it would otherwise follow the user's switch and could
//  install a release over itself.
//

import AppKit
import Combine
import OpenClickyUpdaterMessages
import os

/// Created once by CompanionAppDelegate and shared with the settings window
/// (the automatic-checks switch and Check for Updates) and the menu bar panel
/// (the line for an update that's waiting).
///
/// The automatic-checks choice lives only in Sparkle's own user default,
/// `SUEnableAutomaticChecks`, in this app's defaults, which is where Sparkle
/// in the updater reads it (falling back to Info.plist). This class writes
/// that key and keeps a published copy for SwiftUI; nothing else writes it.
@MainActor
final class AppUpdater: ObservableObject {
    /// False in development builds, which never start the updater.
    static let canUpdateThisBuild: Bool = {
        #if OPENCLICKY_SELF_UPDATE
        return true
        #else
        return false
        #endif
    }()

    @Published private(set) var automaticallyChecksForUpdates: Bool
    /// The version of an update a scheduled check found that the user hasn't
    /// looked at yet, as the updater reports it; nil otherwise.
    @Published private(set) var waitingUpdateVersion: String?

    private static let automaticChecksDefaultsKey = "SUEnableAutomaticChecks"
    private let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "AppUpdater")
    /// Whether the updater is not running, starting or listening, so it is
    /// never opened twice (two updaters would install over each other) and a
    /// check asked for while it starts is sent once it listens.
    private var updaterLaunchTracker = UpdaterLaunchTracker()
    private var updaterApplication: NSRunningApplication?
    private var updaterTerminationObservation: NSKeyValueObservation?
    private var distributedNotificationObservers: [NSObjectProtocol] = []

    init() {
        automaticallyChecksForUpdates = Self.savedAutomaticallyChecksForUpdates()
        guard Self.canUpdateThisBuild else { return }
        observeUpdater()
        // Only scheduled checks need the updater running from launch; a
        // manual check or turning the switch on opens it later.
        if automaticallyChecksForUpdates {
            perform(updaterLaunchTracker.updaterNeeded())
        }
    }

    func setAutomaticallyChecksForUpdates(_ automaticallyChecksForUpdates: Bool) {
        guard Self.canUpdateThisBuild else { return }
        UserDefaults.standard.set(automaticallyChecksForUpdates, forKey: Self.automaticChecksDefaultsKey)
        self.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        if automaticallyChecksForUpdates {
            perform(updaterLaunchTracker.updaterNeeded())
        }
    }

    /// Checks now and shows the result; also brings a waiting update's alert
    /// to the front. The updater's window can only come forward if this app
    /// is active and hands it the activation (cooperative activation, macOS
    /// 14). The panel and the click that got here don't activate the app, so
    /// it activates itself first, which macOS honours during a click.
    func checkForUpdates() {
        guard Self.canUpdateThisBuild else { return }
        NSApp.activate()
        perform(updaterLaunchTracker.checkRequested())
    }

    private func perform(_ action: UpdaterLaunchTracker.Action) {
        switch action {
        case .nothing:
            break
        case .launch(let checkingForUpdates):
            launchUpdater(checkingForUpdatesAtLaunch: checkingForUpdates)
        case .postCheck:
            if let updaterApplication {
                NSApp.yieldActivation(to: updaterApplication)
            }
            DistributedNotificationCenter.default().postNotificationName(
                UpdaterMessage.checkForUpdatesNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }
    }

    /// Starts the updater through LaunchServices, never as a child process:
    /// a child would be attributed to OpenClicky and share its privacy grants
    /// (measured: an app opened with NSWorkspace is its own responsible
    /// process, a spawned child is its parent's).
    private func launchUpdater(checkingForUpdatesAtLaunch: Bool) {
        let updaterURL = Bundle.main.bundleURL
            .appending(path: UpdaterMessage.updaterPathInApp, directoryHint: .isDirectory)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = checkingForUpdatesAtLaunch
        configuration.addsToRecentItems = false
        // A new instance, so the arguments always reach it. The updater quits
        // at once if another copy of it is already running.
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [UpdaterMessage.hostProcessIdentifierArgument, String(getpid())]
        if checkingForUpdatesAtLaunch {
            configuration.arguments.append(UpdaterMessage.checkForUpdatesArgument)
        }
        NSWorkspace.shared.openApplication(at: updaterURL, configuration: configuration) { [weak self] updaterApplication, error in
            let appUpdater = self
            let errorDescription = error?.localizedDescription
            Task { @MainActor in
                appUpdater?.updaterDidLaunch(updaterApplication, errorDescription: errorDescription)
            }
        }
    }

    private func updaterDidLaunch(_ updaterApplication: NSRunningApplication?, errorDescription: String?) {
        guard let updaterApplication, errorDescription == nil else {
            logger.error("Couldn't start the updater: \(errorDescription ?? "no application", privacy: .public)")
            updaterLaunchTracker.updaterGone()
            return
        }
        self.updaterApplication = updaterApplication
        // It quits with OpenClicky, but also by itself (another copy running,
        // Sparkle failing to start); then the next need opens it again.
        updaterTerminationObservation = updaterApplication.observe(\.isTerminated, options: [.initial, .new]) { [weak self] observedApplication, _ in
            guard observedApplication.isTerminated else { return }
            let appUpdater = self
            Task { @MainActor in
                appUpdater?.updaterDidTerminate(observedApplication)
            }
        }
    }

    private func updaterDidTerminate(_ terminatedApplication: NSRunningApplication) {
        guard updaterApplication == terminatedApplication else { return }
        updaterApplication = nil
        updaterLaunchTracker.updaterGone()
    }

        private func observeUpdater() {
        let distributedNotificationCenter = DistributedNotificationCenter.default()
        distributedNotificationObservers.append(distributedNotificationCenter.addObserver(
            forName: UpdaterMessage.updaterReadyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Only this OpenClicky's updater: another copy of OpenClicky has its own.
            guard UpdaterMessage.hostProcessIdentifier(fromReadyUserInfo: notification.userInfo) == getpid() else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.perform(self.updaterLaunchTracker.updaterReady())
            }
        })
        distributedNotificationObservers.append(distributedNotificationCenter.addObserver(
            forName: UpdaterMessage.updateWaitingNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Any local process can post this, so only a version-shaped
            // string is ever shown.
            guard let waitingUpdateVersion = UpdaterMessage.waitingUpdateVersion(fromUserInfo: notification.userInfo) else { return }
            MainActor.assumeIsolated {
                self?.waitingUpdateVersion = waitingUpdateVersion
            }
        })
        distributedNotificationObservers.append(distributedNotificationCenter.addObserver(
            forName: UpdaterMessage.updateNoLongerWaitingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.waitingUpdateVersion = nil
            }
        })
    }

    /// Read the way Sparkle reads it: the user default if set, else Info.plist.
    private static func savedAutomaticallyChecksForUpdates() -> Bool {
        let savedValue = UserDefaults.standard.object(forKey: automaticChecksDefaultsKey)
            ?? Bundle.main.object(forInfoDictionaryKey: automaticChecksDefaultsKey)
        return (savedValue as? NSNumber)?.boolValue ?? false
    }
}

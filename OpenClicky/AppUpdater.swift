//
//  AppUpdater.swift
//  OpenClicky
//
//  Automatic updates. Sparkle runs in "OpenClicky Updater", a small app in
//  Contents/Helpers (see OpenClickyUpdater/main.swift for why), which updates
//  this app. The feed (SUFeedURL), the EdDSA public key (SUPublicEDKey) and
//  the default for automatic checks (SUEnableAutomaticChecks, from the
//  OPENCLICKY_AUTOMATIC_UPDATE_CHECKS build setting) stay in this app's
//  Info.plist, where Sparkle reads them; scripts/release.sh signs each release
//  and publishes its appcast.
//

import AppKit
import Combine
import OpenClickyCore
import os

/// Created once by CompanionAppDelegate, which starts the updater with it, and
/// shared with the settings window (the automatic-checks switch and Check for
/// Updates) and the menu bar panel (the line for an update that's waiting).
///
/// The automatic-checks choice lives only in Sparkle's own user default,
/// `SUEnableAutomaticChecks`, in this app's defaults, which is where Sparkle
/// in the updater reads it (falling back to Info.plist). This class writes
/// that key and keeps a published copy for SwiftUI; nothing else writes it.
@MainActor
final class AppUpdater: ObservableObject {
    @Published private(set) var automaticallyChecksForUpdates: Bool
    /// The version of an update a scheduled check found that the user hasn't
    /// looked at yet, as the updater reports it; nil otherwise.
    @Published private(set) var waitingUpdateVersion: String?

    private static let automaticChecksDefaultsKey = "SUEnableAutomaticChecks"
    private let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "AppUpdater")
    private var updaterApplication: NSRunningApplication?
    private var waitingUpdateObservers: [NSObjectProtocol] = []

    init() {
        automaticallyChecksForUpdates = Self.savedAutomaticallyChecksForUpdates()
        observeWaitingUpdate()
        launchUpdater(checkingForUpdatesAtLaunch: false)
    }

    func setAutomaticallyChecksForUpdates(_ automaticallyChecksForUpdates: Bool) {
        UserDefaults.standard.set(automaticallyChecksForUpdates, forKey: Self.automaticChecksDefaultsKey)
        self.automaticallyChecksForUpdates = automaticallyChecksForUpdates
    }

    /// Checks now and shows the result; also brings a waiting update's alert
    /// to the front. The updater's window can only come forward if this app
    /// hands it the activation (cooperative activation, macOS 14).
    func checkForUpdates() {
        guard let updaterApplication, !updaterApplication.isTerminated else {
            launchUpdater(checkingForUpdatesAtLaunch: true)
            return
        }
        NSApp.yieldActivation(to: updaterApplication)
        DistributedNotificationCenter.default().postNotificationName(
            UpdaterMessage.checkForUpdatesNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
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
        // A new instance, so the arguments always reach it.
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
        if let errorDescription {
            logger.error("Couldn't start the updater: \(errorDescription, privacy: .public)")
            return
        }
        self.updaterApplication = updaterApplication
    }

    private func observeWaitingUpdate() {
        let distributedNotificationCenter = DistributedNotificationCenter.default()
        waitingUpdateObservers.append(distributedNotificationCenter.addObserver(
            forName: UpdaterMessage.updateWaitingNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let waitingUpdateVersion = notification.userInfo?[UpdaterMessage.waitingUpdateVersionKey] as? String
            MainActor.assumeIsolated {
                self?.waitingUpdateVersion = waitingUpdateVersion
            }
        })
        waitingUpdateObservers.append(distributedNotificationCenter.addObserver(
            forName: UpdaterMessage.updateNoLongerWaitingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.waitingUpdateVersion = nil
            }
        })
    }

    /// Read the way Sparkle reads it: the user default if set, else Info.plist,
    /// either a boolean or a string such as "YES" (the build setting gives a
    /// string).
    private static func savedAutomaticallyChecksForUpdates() -> Bool {
        let savedValue = UserDefaults.standard.object(forKey: automaticChecksDefaultsKey)
            ?? Bundle.main.object(forInfoDictionaryKey: automaticChecksDefaultsKey)
        switch savedValue {
        case let number as NSNumber:
            return number.boolValue
        case let string as NSString:
            return string.boolValue
        default:
            return false
        }
    }
}

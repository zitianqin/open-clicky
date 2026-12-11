//
//  UpdaterAppDelegate.swift
//  OpenClicky Updater
//

import AppKit
import Combine
import OpenClickyUpdaterMessages
import os
import Sparkle

/// Runs one `SPUUpdater` for the OpenClicky.app this updater is inside, while
/// that OpenClicky runs. Sparkle reads the feed, the public key and the
/// automatic-checks setting from OpenClicky's Info.plist and user defaults,
/// shows its own update windows (with OpenClicky's name and icon), and its
/// installer quits and relaunches OpenClicky.
final class UpdaterAppDelegate: NSObject, NSApplicationDelegate {
    private let logger = Logger(subsystem: "com.openclicky.OpenClicky.Updater", category: "Updater")
    private let scheduledUpdateReminder = ScheduledUpdateReminder()
    private var updater: SPUUpdater?
    private var userDriver: SPUStandardUserDriver?
    private var hostTerminationObservation: NSKeyValueObservation?
    private var automaticChecksObservation: AnyCancellable?
    private var checkForUpdatesObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // OpenClicky opens a new instance each time; one is enough, and two
        // installers would undo each other's install.
        // One still exiting doesn't count. (Whether another copy's host has
        // exited isn't checked: its arguments aren't readable without
        // sysctl(KERN_PROCARGS2), and it quits with its host anyway.)
        let isAnotherCopyRunning = NSWorkspace.shared.runningApplications.contains { runningApplication in
            runningApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier
                && !runningApplication.isTerminated
                && runningApplication.bundleURL?.resolvingSymlinksInPath() == Bundle.main.bundleURL.resolvingSymlinksInPath()
        }
        if isAnotherCopyRunning {
            logger.info("Another copy of the updater is running; quitting")
            NSApp.terminate(nil)
            return
        }

        let arguments = CommandLine.arguments
        guard let hostProcessIdentifierIndex = arguments.firstIndex(of: UpdaterMessage.hostProcessIdentifierArgument),
              arguments.indices.contains(hostProcessIdentifierIndex + 1),
              let hostProcessIdentifier = pid_t(arguments[hostProcessIdentifierIndex + 1]),
              let hostApplication = NSRunningApplication(processIdentifier: hostProcessIdentifier),
              let hostBundleURL = hostApplication.bundleURL,
              hostBundleURL.resolvingSymlinksInPath() == Self.enclosingAppBundleURL.resolvingSymlinksInPath(),
              let hostBundle = Bundle(url: hostBundleURL)
        else {
            logger.error("Not started by the OpenClicky it is inside; quitting")
            NSApp.terminate(nil)
            return
        }

        // Quit with OpenClicky. Sparkle's installer is a process of its own,
        // so an update being installed carries on without this one.
        hostTerminationObservation = hostApplication.observe(\.isTerminated, options: [.initial, .new]) { observedApplication, _ in
            guard observedApplication.isTerminated else { return }
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }

        let userDriver = SPUStandardUserDriver(hostBundle: hostBundle, delegate: scheduledUpdateReminder)
        let updater = SPUUpdater(hostBundle: hostBundle, applicationBundle: hostBundle, userDriver: userDriver, delegate: nil)
        do {
            try updater.start()
        } catch {
            logger.error("Sparkle didn't start: \(error.localizedDescription, privacy: .public)")
            NSApp.terminate(nil)
            return
        }
        self.userDriver = userDriver
        self.updater = updater

        // OpenClicky's Settings switch writes Sparkle's own user default.
        // Sparkle sees the change but only reschedules its checks when the
        // change is made through this process's updater, so reschedule here.
        automaticChecksObservation = updater.publisher(for: \.automaticallyChecksForUpdates)
            .dropFirst()
            .sink { [weak updater] _ in
                updater?.resetUpdateCycleAfterShortDelay()
            }

        checkForUpdatesObserver = DistributedNotificationCenter.default().addObserver(
            forName: UpdaterMessage.checkForUpdatesNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updater?.checkForUpdates()
            }
        }

        // Listening now, so OpenClicky can send a check it was holding.
        DistributedNotificationCenter.default().postNotificationName(
            UpdaterMessage.updaterReadyNotification,
            object: nil,
            userInfo: [UpdaterMessage.hostProcessIdentifierKey: NSNumber(value: hostProcessIdentifier)],
            deliverImmediately: true
        )

        if arguments.contains(UpdaterMessage.checkForUpdatesArgument) {
            updater.checkForUpdates()
        }
    }

    /// OpenClicky.app: this bundle with `UpdaterMessage.updaterPathInApp`'s
    /// components taken off the end.
    private static var enclosingAppBundleURL: URL {
        let updaterPathComponentCount = UpdaterMessage.updaterPathInApp.split(separator: "/").count
        var enclosingAppBundleURL = Bundle.main.bundleURL
        for _ in 0..<updaterPathComponentCount {
            enclosingAppBundleURL.deleteLastPathComponent()
        }
        return enclosingAppBundleURL
    }
}

/// Sparkle's gentle reminders. The updater is a background app, so Sparkle
/// shows an update it found on a scheduled check behind the user's windows
/// (see SPUStandardUserDriverDelegate). Meanwhile OpenClicky's panel offers it
/// in a line, until the user has looked at it or the session ends.
final class ScheduledUpdateReminder: NSObject, SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool {
        true
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        // A check the user started shows its alert in front, so there's
        // nothing to remind them of.
        guard !state.userInitiated else { return }
        DistributedNotificationCenter.default().postNotificationName(
            UpdaterMessage.updateWaitingNotification,
            object: nil,
            userInfo: [UpdaterMessage.waitingUpdateVersionKey: update.displayVersionString],
            deliverImmediately: true
        )
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        postUpdateNoLongerWaiting()
    }

    func standardUserDriverWillFinishUpdateSession() {
        postUpdateNoLongerWaiting()
    }

    private func postUpdateNoLongerWaiting() {
        DistributedNotificationCenter.default().postNotificationName(
            UpdaterMessage.updateNoLongerWaitingNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}

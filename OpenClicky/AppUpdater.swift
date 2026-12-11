//
//  AppUpdater.swift
//  OpenClicky
//
//  Automatic updates through Sparkle. The feed (SUFeedURL), the EdDSA public
//  key (SUPublicEDKey) and the default for automatic checks
//  (SUEnableAutomaticChecks, on) are in Info.plist; scripts/release.sh signs
//  each release and publishes its appcast.
//

import Combine
import Sparkle

/// Created once by CompanionAppDelegate, which starts Sparkle with it, and
/// shared with the settings window (the automatic-checks switch and Check for
/// Updates) and the menu bar panel (the line for an update that's waiting).
///
/// Sparkle keeps the automatic-checks choice in its own user default; this
/// class only mirrors it for SwiftUI through KVO and writes changes straight
/// back to the updater, so there is no second copy to drift.
@MainActor
final class AppUpdater: ObservableObject {
    @Published private(set) var automaticallyChecksForUpdates: Bool
    /// False while a check or an update is already under way.
    @Published private(set) var canCheckForUpdates: Bool

    let scheduledUpdateReminder = ScheduledUpdateReminder()
    private let updaterController: SPUStandardUpdaterController
    private var updaterObservations: Set<AnyCancellable> = []

    init() {
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: scheduledUpdateReminder
        )
        let updater = updaterController.updater
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        canCheckForUpdates = updater.canCheckForUpdates
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .sink { [weak self] automaticallyChecksForUpdates in
                self?.automaticallyChecksForUpdates = automaticallyChecksForUpdates
            }
            .store(in: &updaterObservations)
        updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] canCheckForUpdates in
                self?.canCheckForUpdates = canCheckForUpdates
            }
            .store(in: &updaterObservations)
    }

    func setAutomaticallyChecksForUpdates(_ automaticallyChecksForUpdates: Bool) {
        updaterController.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
    }

    /// Checks now and shows the result; also brings a waiting update's alert
    /// to the front.
    func checkForUpdates() {
        updaterController.checkForUpdates(nil)
    }
}

/// Sparkle's gentle reminders for a menu bar app. OpenClicky is rarely the
/// active app, so Sparkle shows an update it found on its daily check behind
/// the user's windows (see SPUStandardUserDriverDelegate). Meanwhile the
/// panel shows `waitingUpdateVersion`, which brings the alert forward, until
/// the user has looked at it or the update session ends.
@MainActor
final class ScheduledUpdateReminder: NSObject, ObservableObject, @preconcurrency SPUStandardUserDriverDelegate {
    /// The version of an update found by a scheduled check that the user
    /// hasn't looked at yet; nil otherwise.
    @Published private(set) var waitingUpdateVersion: String?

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
        waitingUpdateVersion = update.displayVersionString
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        waitingUpdateVersion = nil
    }

    func standardUserDriverWillFinishUpdateSession() {
        waitingUpdateVersion = nil
    }
}

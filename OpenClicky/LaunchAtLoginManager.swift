//
//  LaunchAtLoginManager.swift
//  OpenClicky
//
//  Owns the settings window's "Launch at login" state. The system is the only source
//  of truth: registration status is always read from SMAppService.mainApp,
//  never stored, so the toggle can't drift from System Settings › Login Items.
//

import Combine
import ServiceManagement

/// Created once by SettingsWindowController and observed by SettingsView.
/// `SMAppService.mainApp.status` can't be observed, so the controller calls
/// `refreshRegistrationStatusWhenSettingsWindowOpens()` each time it shows the
/// window and `refreshRegistrationStatus()` each time the window becomes key
/// (the user may have changed Login Items in System Settings meanwhile), and
/// `setLaunchAtLoginEnabled(_:)` re-reads it after every register/unregister.
@MainActor
final class LaunchAtLoginManager: ObservableObject {
    @Published private(set) var registrationStatus: SMAppService.Status = SMAppService.mainApp.status

    /// Message from the last register/unregister attempt that failed, shown
    /// under the toggle until the user tries again or reopens the window.
    @Published private(set) var lastRegistrationFailureMessage: String?

    /// True only when a register attempt in this app session ended in
    /// `.requiresApproval`, so the approval hint answers that attempt. A user
    /// who switched the login item off in System Settings also reads as
    /// `.requiresApproval`, and must not get a permanent hint for it. Cleared
    /// by the next status read that isn't `.requiresApproval`.
    @Published private(set) var isAwaitingApprovalAfterRegisterAttempt = false

    var isLaunchAtLoginEnabled: Bool {
        registrationStatus == .enabled
    }

    /// One line to show under the toggle, or nil when everything is as the
    /// user asked. The approval hint goes away on its own once a status read
    /// shows the user allowed OpenClicky in System Settings.
    var launchAtLoginHintText: String? {
        if let lastRegistrationFailureMessage {
            return lastRegistrationFailureMessage
        }
        if isAwaitingApprovalAfterRegisterAttempt {
            return "Allow OpenClicky in System Settings › Login Items"
        }
        return nil
    }

    var isLaunchAtLoginHintAFailure: Bool {
        lastRegistrationFailureMessage != nil
    }

    /// Re-reads the status for a freshly opened settings window. A failure
    /// message is about an attempt from an earlier opening, so it is cleared
    /// rather than shown against a status that may have changed since.
    func refreshRegistrationStatusWhenSettingsWindowOpens() {
        lastRegistrationFailureMessage = nil
        refreshRegistrationStatus()
    }

    /// Re-reads the status while keeping the last failure message, for when
    /// the user comes back to the open settings window (for example from
    /// approving OpenClicky in Login Items, which clears the approval hint).
    func refreshRegistrationStatus() {
        registrationStatus = SMAppService.mainApp.status
        if registrationStatus != .requiresApproval {
            isAwaitingApprovalAfterRegisterAttempt = false
        }
    }

    /// Registers or unregisters OpenClicky as a login item, then re-reads the
    /// real status. If macOS needs the user's approval, opens Login Items in
    /// System Settings so they can allow it right away.
    func setLaunchAtLoginEnabled(_ shouldLaunchAtLogin: Bool) {
        var registrationFailureMessage: String?

        do {
            if shouldLaunchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            registrationFailureMessage = error.localizedDescription
        }

        refreshRegistrationStatus()

        switch registrationStatus {
        case .requiresApproval:
            if shouldLaunchAtLogin {
                isAwaitingApprovalAfterRegisterAttempt = true
                SMAppService.openSystemSettingsLoginItems()
            }
        case .notFound:
            // Registration didn't throw but macOS still can't find the login
            // item, so the toggle would silently stay off without this.
            if registrationFailureMessage == nil {
                registrationFailureMessage = "macOS couldn't find OpenClicky's login item"
            }
        case .enabled, .notRegistered:
            break
        @unknown default:
            break
        }

        // Set after the status is re-read, so this attempt's failure (or its
        // absence) is what shows under the toggle.
        lastRegistrationFailureMessage = registrationFailureMessage
    }
}

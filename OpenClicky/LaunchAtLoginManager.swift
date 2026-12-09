//
//  LaunchAtLoginManager.swift
//  OpenClicky
//
//  Owns the panel's "Launch at login" state. The system is the only source
//  of truth: registration status is always read from SMAppService.mainApp,
//  never stored, so the toggle can't drift from System Settings › Login Items.
//

import Combine
import ServiceManagement

/// Created once by MenuBarPanelManager and observed by CompanionPanelView.
/// `SMAppService.mainApp.status` can't be observed, so the panel manager calls
/// `refreshRegistrationStatus()` every time the panel opens (the user may have
/// changed Login Items in System Settings meanwhile), and
/// `setLaunchAtLoginEnabled(_:)` re-reads it after every register/unregister.
@MainActor
final class LaunchAtLoginManager: ObservableObject {
    @Published private(set) var registrationStatus: SMAppService.Status = SMAppService.mainApp.status

    /// Message from the last register/unregister attempt that failed, shown
    /// under the toggle until the user tries again.
    @Published private(set) var lastRegistrationFailureMessage: String?

    var isLaunchAtLoginEnabled: Bool {
        registrationStatus == .enabled
    }

    /// One line to show under the toggle, or nil when everything is as the
    /// user asked. Approval is derived from the live status so the hint goes
    /// away on its own once the user allows OpenClicky in System Settings.
    var launchAtLoginHintText: String? {
        if let lastRegistrationFailureMessage {
            return lastRegistrationFailureMessage
        }
        if registrationStatus == .requiresApproval {
            return "Allow OpenClicky in System Settings › Login Items"
        }
        return nil
    }

    var isLaunchAtLoginHintAFailure: Bool {
        lastRegistrationFailureMessage != nil
    }

    func refreshRegistrationStatus() {
        registrationStatus = SMAppService.mainApp.status
    }

    /// Registers or unregisters OpenClicky as a login item, then re-reads the
    /// real status. If macOS needs the user's approval, opens Login Items in
    /// System Settings so they can allow it right away.
    func setLaunchAtLoginEnabled(_ shouldLaunchAtLogin: Bool) {
        lastRegistrationFailureMessage = nil

        do {
            if shouldLaunchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            lastRegistrationFailureMessage = error.localizedDescription
        }

        refreshRegistrationStatus()

        switch registrationStatus {
        case .requiresApproval:
            SMAppService.openSystemSettingsLoginItems()
        case .notFound:
            // Registration didn't throw but macOS still can't find the login
            // item, so the toggle would silently stay off without this.
            if lastRegistrationFailureMessage == nil {
                lastRegistrationFailureMessage = "macOS couldn't find OpenClicky's login item"
            }
        case .enabled, .notRegistered:
            break
        @unknown default:
            break
        }
    }
}

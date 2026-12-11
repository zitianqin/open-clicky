import Contacts
import EventKit
import Foundation
import os

// Whether OpenClicky may use a Mac apps group's data, as the framework reports it. Only
// `granted` lets the group's tools work (the tools read the status again on every call).
public enum MacToolGroupAccessState: Hashable, Sendable {
    case granted
    case notAsked
    // Denied in the prompt or in System Settings, or (calendar, reminders) write-only.
    case denied
    // Set by a configuration profile or Screen Time: the user can't change it here.
    case restricted
}

// The status of each group's permission, read fresh every time, and the one request per
// permission, made only from the user's click on the group's switch in Settings (plan D5).
// Files and the browser have no permission of their own (the browser's is the user
// sharing a tab in the extension): Spotlight reads its index without one, and the
// consent-protected folders are asked about by `ConsentProtectedFolders`.
public enum MacToolGroupAccess {
    private static let logger = Logger(subsystem: "com.openclicky.core", category: "MacToolGroupAccess")

    // Nil for a group that needs no permission.
    public static func currentState(of toolGroup: MacToolGroup) -> MacToolGroupAccessState? {
        switch toolGroup {
        case .calendar:
            return state(fromEventKitStatus: EKEventStore.authorizationStatus(for: .event))
        case .reminders:
            return state(fromEventKitStatus: EKEventStore.authorizationStatus(for: .reminder))
        case .contacts:
            return state(fromContactsStatus: CNContactStore.authorizationStatus(for: .contacts))
        case .files, .browserRead:
            return nil
        }
    }

    // Shows the system's prompt the first time; afterwards answers at once with the user's
    // earlier choice. Call only from a click in Settings. Returns the status afterwards,
    // read again rather than assumed from the answer; a failed request is logged.
    @MainActor
    public static func requestAccessFromUserClick(to toolGroup: MacToolGroup) async -> MacToolGroupAccessState? {
        do {
            switch toolGroup {
            case .calendar:
                logAnswer(try await EKEventStore().requestFullAccessToEvents(), toolGroup: toolGroup)
            case .reminders:
                logAnswer(try await EKEventStore().requestFullAccessToReminders(), toolGroup: toolGroup)
            case .contacts:
                logAnswer(try await CNContactStore().requestAccess(for: .contacts), toolGroup: toolGroup)
            case .files, .browserRead:
                return nil
            }
        } catch {
            logger.error("\(toolGroup.displayName, privacy: .public) access request failed: \(String(describing: error), privacy: .public)")
        }
        return currentState(of: toolGroup)
    }

    private static func logAnswer(_ isGranted: Bool, toolGroup: MacToolGroup) {
        logger.notice("\(toolGroup.displayName, privacy: .public) access request answered: \(isGranted ? "granted" : "not granted", privacy: .public)")
    }

    // Full access only: write-only access can't list events or reminders.
    static func state(fromEventKitStatus authorizationStatus: EKAuthorizationStatus) -> MacToolGroupAccessState {
        switch authorizationStatus {
        case .fullAccess: return .granted
        case .notDetermined: return .notAsked
        case .denied, .writeOnly: return .denied
        case .restricted: return .restricted
        @unknown default:
            // A status this version doesn't know reads as denied: fail closed.
            logger.error("Unknown EventKit authorization status \(authorizationStatus.rawValue, privacy: .public), treated as denied")
            return .denied
        }
    }

    static func state(fromContactsStatus authorizationStatus: CNAuthorizationStatus) -> MacToolGroupAccessState {
        switch authorizationStatus {
        case .authorized: return .granted
        case .notDetermined: return .notAsked
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default:
            // Includes limited access, which `ContactsFrameworkAccess` doesn't read with.
            logger.error("Unknown or limited Contacts authorization status \(authorizationStatus.rawValue, privacy: .public), treated as denied")
            return .denied
        }
    }
}

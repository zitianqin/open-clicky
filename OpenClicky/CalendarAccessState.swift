//
//  CalendarAccessState.swift
//  OpenClicky
//
//  Whether OpenClicky may read the user's calendars: the one status that
//  Calendar in chat and Meeting heads-up both read, and the one request.
//

import Combine
import Foundation
import OpenClickyCore

/// Created once by CompanionManager and held by `CalendarInChatSettings`,
/// `MeetingHeadsUpSettings`, the meeting heads-up scheduler and the settings
/// window: the single source of truth for calendar access.
///
/// Access is only ever asked for from a click (D5): turning on a switch that
/// needs it, or the status line's Allow access. The status can't be
/// observed, so it is re-read when the settings window opens or becomes key
/// (a revoke in System Settings shows there), and a read that finds it
/// changed (a chat turn, a meeting fetch) reports what it found.
@MainActor
final class CalendarAccessState: ObservableObject {
    /// System Settings › Privacy & Security › Calendars.
    static let calendarsPrivacySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")

    @Published private(set) var calendarAccessStatus = EventKitCalendarAccess.currentStatus()
    /// While the system's prompt is up, so a second click can't ask twice.
    @Published private(set) var isRequestingCalendarAccess = false

    /// A switch that needs access (Calendar in chat, Meeting heads-up) was
    /// clicked. Turned on, it asks when access was never asked (the system
    /// shows its prompt once; later answers come back at once).
    func switchNeedingAccessClicked(isOn: Bool) {
        refreshCalendarAccessStatus()
        if isOn && calendarAccessStatus == .notDetermined {
            requestCalendarAccessFromUserClick()
        }
    }

    /// A switch's click, or the status line's Allow access.
    func requestCalendarAccessFromUserClick() {
        guard !isRequestingCalendarAccess else { return }
        isRequestingCalendarAccess = true
        Task {
            calendarAccessStatus = await EventKitCalendarAccess.requestFullAccessFromUserClick()
            isRequestingCalendarAccess = false
        }
    }

    /// Called when the settings window opens or becomes key.
    func refreshCalendarAccessStatus() {
        calendarAccessStatus = EventKitCalendarAccess.currentStatus()
    }

    /// A read was refused with this status (access revoked since it was last
    /// read), so the Context tab's line and every reader follow it.
    func noteAccessStatusFoundByRead(_ foundAccessStatus: CalendarAccessStatus) {
        calendarAccessStatus = foundAccessStatus
    }
}

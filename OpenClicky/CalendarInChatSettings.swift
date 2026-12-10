//
//  CalendarInChatSettings.swift
//  OpenClicky
//
//  Settings › Context › Calendar in chat: whether each chat turn carries the
//  user's next calendar events (OpenClickyCore's `CalendarAgendaReader`), and
//  whether OpenClicky may read their calendars at all.
//

import AppKit
import Combine
import Foundation
import OpenClickyCore
import os

/// Created once by CompanionManager and shared with the turn pipeline and the
/// settings window: the single source of truth for the Calendar in chat
/// switch and the calendar access status the Context tab shows.
///
/// Access is only ever asked for from a click (D5): turning the switch on, or
/// the status line's Allow access. A chat turn never asks; without full
/// access it leaves the agenda out. The status can't be observed, so it is
/// re-read when the settings window opens or becomes key (a revoke in System
/// Settings shows there) and at every turn, by the reader itself.
@MainActor
final class CalendarInChatSettings: ObservableObject {
    /// Off by default (D10): turning it on asks a new permission.
    private static let isCalendarInChatEnabledUserDefaultsKey = "isCalendarInChatEnabled"

    /// System Settings › Privacy & Security › Calendars.
    static let calendarsPrivacySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")

    /// What the user chose. It stays on when access is denied, so granting it
    /// in System Settings is all that's left to do; the status line says so.
    @Published private(set) var isCalendarInChatEnabled: Bool
    @Published private(set) var calendarAccessStatus: CalendarAccessStatus
    /// While the system's prompt is up, so a second click can't ask twice.
    @Published private(set) var isRequestingCalendarAccess = false

    private let calendarAgendaReader = CalendarAgendaReader(eventSource: EventKitCalendarEventSource())

    private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "CalendarInChatSettings")

    init() {
        isCalendarInChatEnabled = UserDefaults.standard.bool(forKey: Self.isCalendarInChatEnabledUserDefaultsKey)
        calendarAccessStatus = EventKitCalendarAccess.currentStatus()
    }

    /// The switch. Turning it on asks for access when it was never asked
    /// (the system shows its prompt once; later answers come back at once).
    func setCalendarInChatEnabled(_ isEnabled: Bool) {
        isCalendarInChatEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: Self.isCalendarInChatEnabledUserDefaultsKey)
        refreshCalendarAccessStatus()
        if isEnabled && calendarAccessStatus == .notDetermined {
            requestCalendarAccessFromUserClick()
        }
    }

    /// The switch's click, or the status line's Allow access.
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

    /// The agenda for a chat turn, or nil when the switch is off, access
    /// isn't full, or EventKit doesn't answer within the reader's budget (the
    /// reader logs why). Never asks for access.
    func agendaForChatTurn() async -> CalendarAgenda? {
        guard isCalendarInChatEnabled else { return nil }
        switch await calendarAgendaReader.chatAgenda(at: Date(), timeZone: .current) {
        case .read(let calendarAgenda):
            return calendarAgenda
        case .accessNotGranted(let accessStatus):
            // Keeps the Context tab's line true if access was revoked since
            // the window last read it.
            calendarAccessStatus = accessStatus
            return nil
        case .timedOut, .earlierReadStillRunning:
            return nil
        }
    }
}

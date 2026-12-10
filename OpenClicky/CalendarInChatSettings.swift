//
//  CalendarInChatSettings.swift
//  OpenClicky
//
//  Settings › Context › Calendar in chat: whether each chat turn carries the
//  user's next calendar events (OpenClickyCore's `CalendarAgendaReader`).
//

import Combine
import Foundation
import OpenClickyCore

/// Created once by CompanionManager and shared with the turn pipeline and the
/// settings window: the single source of truth for the Calendar in chat
/// switch. Whether OpenClicky may read the calendars is `CalendarAccessState`'s.
///
/// A chat turn never asks for access; without full access it leaves the
/// agenda out, and the reader checks the status at every turn.
@MainActor
final class CalendarInChatSettings: ObservableObject {
    /// Off by default (D10): turning it on asks a new permission.
    private static let isCalendarInChatEnabledUserDefaultsKey = "isCalendarInChatEnabled"

    /// What the user chose. It stays on when access is denied, so granting it
    /// in System Settings is all that's left to do; the status line says so.
    @Published private(set) var isCalendarInChatEnabled: Bool

    let calendarAccessState: CalendarAccessState
    private let calendarAgendaReader = CalendarAgendaReader(eventSource: EventKitCalendarEventSource())

    init(calendarAccessState: CalendarAccessState) {
        self.calendarAccessState = calendarAccessState
        isCalendarInChatEnabled = UserDefaults.standard.bool(forKey: Self.isCalendarInChatEnabledUserDefaultsKey)
    }

    /// The switch. Turning it on asks for access when it was never asked.
    func setCalendarInChatEnabled(_ isEnabled: Bool) {
        isCalendarInChatEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: Self.isCalendarInChatEnabledUserDefaultsKey)
        calendarAccessState.switchNeedingAccessClicked(isOn: isEnabled)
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
            calendarAccessState.noteAccessStatusFoundByRead(accessStatus)
            return nil
        case .timedOut, .earlierReadStillRunning:
            return nil
        }
    }
}

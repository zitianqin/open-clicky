//
//  MacToolGroupSettingsText.swift
//  OpenClicky
//
//  Each Mac apps group's icon and line in Settings, shared by the Connectors
//  tab (Calendar, Reminders, Contacts, Files) and the Browser tab (Read pages).
//

import OpenClickyCore

/// Each Mac apps group's row in Settings: its icon and what jobs can do with it.
extension MacToolGroup {
    /// Calendar's says it adds events: its permission prompt only mentions
    /// reading, and macOS doesn't ask again before a write (M5 S4 review).
    var whatJobsCanDo: String {
        switch self {
        case .calendar: return "Jobs can read your events and add new ones."
        case .reminders: return "Jobs can list, add and complete reminders."
        case .contacts: return "Jobs can look up names, emails and phone numbers."
        case .files: return "Jobs can search with Spotlight and copy a file they found."
        case .browserRead: return "Jobs can list the tabs you share in the extension and read one's text. They ask you before every read."
        }
    }

    var settingsSystemImageName: String {
        switch self {
        case .calendar: return "calendar"
        case .reminders: return "checklist"
        case .contacts: return "person.crop.circle"
        case .files: return "doc.text.magnifyingglass"
        case .browserRead: return "doc.text"
        }
    }
}

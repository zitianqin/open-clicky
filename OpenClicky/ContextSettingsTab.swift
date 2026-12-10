//
//  ContextSettingsTab.swift
//  OpenClicky
//
//  Settings › Context: what OpenClicky adds to a chat turn besides the
//  screenshots. For now the Calendar in chat switch, its access status, and
//  the line saying that whatever OpenClicky may read, the processes it starts
//  may read too.
//

import AppKit
import OpenClickyCore
import SwiftUI

struct ContextSettingsTab: View {
    @ObservedObject var calendarInChatSettings: CalendarInChatSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            calendarInChatRow

            // Measured (spike R1): every process OpenClicky starts (the chat
            // CLI, background jobs and every connector program) is given
            // OpenClicky's privacy permissions, so the user should know before
            // granting one.
            Text("Background jobs and connectors can read whatever OpenClicky is allowed to.")
                .font(.system(size: 10))
                .foregroundColor(DS.Colors.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
        }
    }

    /// The switch, then, while it's on without full access, one line saying
    /// why the agenda is left out and, where the user can fix it from here,
    /// the one link that does.
    private var calendarInChatRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsToggleRow(
                systemImageName: "calendar",
                title: "Calendar in chat",
                isOn: Binding(
                    get: { calendarInChatSettings.isCalendarInChatEnabled },
                    set: { calendarInChatSettings.setCalendarInChatEnabled($0) }
                ),
                hintText: accessStatusLine,
                isHintAFailure: accessStatusLine != nil && !calendarInChatSettings.isRequestingCalendarAccess
            )

            if let accessFixLink {
                PanelLinkButton(title: accessFixLink.title, color: DS.Colors.blue400, action: accessFixLink.action)
                    .padding(.leading, SettingsRowLayout.hintLeadingInset)
                    .padding(.bottom, 4)
            }
        }
    }

    /// Nil while the switch is off or access is full.
    private var accessStatusLine: String? {
        guard calendarInChatSettings.isCalendarInChatEnabled else { return nil }
        switch calendarInChatSettings.calendarAccessStatus {
        case .fullAccess:
            return nil
        case .notDetermined:
            return calendarInChatSettings.isRequestingCalendarAccess
                ? "Waiting for your answer"
                : "OpenClicky hasn't been allowed to read your calendars yet"
        case .denied, .writeOnly:
            return "OpenClicky isn't allowed to read your calendars"
        case .restricted:
            return "Calendar access is restricted on this Mac"
        }
    }

    /// Restricted access is set by a profile or Screen Time, so there's
    /// nothing to link to.
    private var accessFixLink: (title: String, action: () -> Void)? {
        guard calendarInChatSettings.isCalendarInChatEnabled else { return nil }
        switch calendarInChatSettings.calendarAccessStatus {
        case .notDetermined where !calendarInChatSettings.isRequestingCalendarAccess:
            return ("Allow access", { calendarInChatSettings.requestCalendarAccessFromUserClick() })
        case .denied, .writeOnly:
            return ("Open System Settings", {
                if let calendarsPrivacySettingsURL = CalendarInChatSettings.calendarsPrivacySettingsURL {
                    NSWorkspace.shared.open(calendarsPrivacySettingsURL)
                }
            })
        case .notDetermined, .restricted, .fullAccess:
            return nil
        }
    }
}

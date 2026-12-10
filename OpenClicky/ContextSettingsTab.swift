//
//  ContextSettingsTab.swift
//  OpenClicky
//
//  Settings › Context: what OpenClicky reads from the user's Mac besides the
//  screenshots. The Calendar in chat and Meeting heads-up switches, the lead
//  time and whether the heads-up is spoken, the calendar access status once under them while either is on, and
//  the line saying that whatever OpenClicky may read, the processes it
//  starts may read too.
//

import AppKit
import OpenClickyCore
import SwiftUI

struct ContextSettingsTab: View {
    @ObservedObject var calendarAccessState: CalendarAccessState
    @ObservedObject var calendarInChatSettings: CalendarInChatSettings
    @ObservedObject var meetingHeadsUpSettings: MeetingHeadsUpSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            SettingsToggleRow(
                systemImageName: "calendar",
                title: "Calendar in chat",
                isOn: Binding(
                    get: { calendarInChatSettings.isCalendarInChatEnabled },
                    set: { calendarInChatSettings.setCalendarInChatEnabled($0) }
                )
            )

            SettingsToggleRow(
                systemImageName: "bell",
                title: "Meeting heads-up",
                isOn: Binding(
                    get: { meetingHeadsUpSettings.isMeetingHeadsUpEnabled },
                    set: { meetingHeadsUpSettings.setMeetingHeadsUpEnabled($0) }
                )
            )

            if meetingHeadsUpSettings.isMeetingHeadsUpEnabled {
                leadTimeRow

                SettingsToggleRow(
                    systemImageName: "speaker.wave.2",
                    title: "Speak meeting heads-up",
                    isOn: Binding(
                        get: { meetingHeadsUpSettings.isMeetingHeadsUpSpoken },
                        set: { meetingHeadsUpSettings.setMeetingHeadsUpSpoken($0) }
                    )
                )
            }

            calendarAccessRows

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

    /// How long before a meeting its heads-up comes, from the fixed menu.
    private var leadTimeRow: some View {
        let selectedLeadTime = meetingHeadsUpSettings.leadTime
        return SettingsRow(systemImageName: "clock", title: "Lead time") {
            PanelMenu(selectedOptionDisplayName: selectedLeadTime.displayText) {
                Picker("Lead time", selection: Binding(
                    get: { meetingHeadsUpSettings.leadTime },
                    set: { meetingHeadsUpSettings.setLeadTime($0) }
                )) {
                    ForEach(MeetingHeadsUpLeadTime.allCases, id: \.self) { leadTime in
                        Text(leadTime.displayText).tag(leadTime)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            .accessibilityLabel("Lead time")
            .accessibilityValue(selectedLeadTime.displayText)
        }
    }

    /// Both switches need the one calendar access, so while either is on
    /// without it, one line under them says why the calendars can't be read
    /// and, where the user can fix it from here, the one link that does.
    @ViewBuilder
    private var calendarAccessRows: some View {
        if let accessStatusLine {
            SettingsHintText(text: accessStatusLine, isFailure: !calendarAccessState.isRequestingCalendarAccess)
        }
        if let accessFixLink {
            PanelLinkButton(title: accessFixLink.title, color: DS.Colors.blue400, action: accessFixLink.action)
                .padding(.leading, SettingsRowLayout.hintLeadingInset)
                .padding(.bottom, 4)
        }
    }

    private var isAnyCalendarSwitchOn: Bool {
        calendarInChatSettings.isCalendarInChatEnabled || meetingHeadsUpSettings.isMeetingHeadsUpEnabled
    }

    /// Nil while both switches are off or access is full.
    private var accessStatusLine: String? {
        guard isAnyCalendarSwitchOn else { return nil }
        switch calendarAccessState.calendarAccessStatus {
        case .fullAccess:
            return nil
        case .notDetermined:
            return calendarAccessState.isRequestingCalendarAccess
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
        guard isAnyCalendarSwitchOn else { return nil }
        switch calendarAccessState.calendarAccessStatus {
        case .notDetermined where !calendarAccessState.isRequestingCalendarAccess:
            return ("Allow access", { calendarAccessState.requestCalendarAccessFromUserClick() })
        case .denied, .writeOnly:
            return ("Open System Settings", {
                if let calendarsPrivacySettingsURL = CalendarAccessState.calendarsPrivacySettingsURL {
                    NSWorkspace.shared.open(calendarsPrivacySettingsURL)
                }
            })
        case .notDetermined, .restricted, .fullAccess:
            return nil
        }
    }
}

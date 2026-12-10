//
//  MeetingHeadsUpSettings.swift
//  OpenClicky
//
//  Settings › Context › Meeting heads-up: whether OpenClicky shows a card
//  shortly before a meeting starts, how long before, and whether it also
//  plays a sound and says a line.
//

import Combine
import Foundation
import OpenClickyCore
import os

/// Created once by CompanionManager and shared with `MeetingHeadsUpScheduler`,
/// `JobAnnouncer` and the settings window: the single source of truth for
/// the switch, the lead time and whether the heads-up is spoken. Independent of Calendar in chat (that one sends events to
/// the model; this one sends nothing anywhere), so either can be on alone.
@MainActor
final class MeetingHeadsUpSettings: ObservableObject {
    /// Off by default: turning it on asks a new permission.
    private static let isMeetingHeadsUpEnabledUserDefaultsKey = "isMeetingHeadsUpEnabled"
    /// The lead time in minutes (`MeetingHeadsUpLeadTime.rawValue`).
    private static let meetingHeadsUpLeadMinutesUserDefaultsKey = "meetingHeadsUpLeadMinutes"
    /// On by default: the card alone is easy to miss in another app.
    private static let isMeetingHeadsUpSpokenUserDefaultsKey = "isMeetingHeadsUpSpoken"

    private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "MeetingHeadsUpSettings")

    /// What the user chose. It stays on when access is denied, like Calendar
    /// in chat, so granting it in System Settings is all that's left to do.
    @Published private(set) var isMeetingHeadsUpEnabled: Bool
    @Published private(set) var leadTime: MeetingHeadsUpLeadTime
    /// "Speak meeting heads-up": the sound and the spoken line (a caption and
    /// VoiceOver during a call). The jobs' sound and speech settings don't
    /// apply: this isn't a job.
    @Published private(set) var isMeetingHeadsUpSpoken: Bool

    let calendarAccessState: CalendarAccessState

    init(calendarAccessState: CalendarAccessState) {
        self.calendarAccessState = calendarAccessState
        isMeetingHeadsUpEnabled = UserDefaults.standard.bool(forKey: Self.isMeetingHeadsUpEnabledUserDefaultsKey)
        let savedLeadMinutes = UserDefaults.standard.object(forKey: Self.meetingHeadsUpLeadMinutesUserDefaultsKey) as? Int
        leadTime = MeetingHeadsUpLeadTime(savedMinutes: savedLeadMinutes)
        isMeetingHeadsUpSpoken = UserDefaults.standard.object(forKey: Self.isMeetingHeadsUpSpokenUserDefaultsKey) as? Bool ?? true
        if let savedLeadMinutes, savedLeadMinutes != leadTime.rawValue {
            Self.logger.error("Saved meeting heads-up lead time \(savedLeadMinutes, privacy: .public) minutes isn't on the menu; using \(self.leadTime.rawValue, privacy: .public)")
        }
    }

    /// The switch. Turning it on asks for access when it was never asked.
    func setMeetingHeadsUpEnabled(_ isEnabled: Bool) {
        isMeetingHeadsUpEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: Self.isMeetingHeadsUpEnabledUserDefaultsKey)
        calendarAccessState.switchNeedingAccessClicked(isOn: isEnabled)
    }

    func setLeadTime(_ newLeadTime: MeetingHeadsUpLeadTime) {
        leadTime = newLeadTime
        UserDefaults.standard.set(newLeadTime.rawValue, forKey: Self.meetingHeadsUpLeadMinutesUserDefaultsKey)
    }

    func setMeetingHeadsUpSpoken(_ isSpoken: Bool) {
        isMeetingHeadsUpSpoken = isSpoken
        UserDefaults.standard.set(isSpoken, forKey: Self.isMeetingHeadsUpSpokenUserDefaultsKey)
    }
}

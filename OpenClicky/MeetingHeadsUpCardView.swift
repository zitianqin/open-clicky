//
//  MeetingHeadsUpCardView.swift
//  OpenClicky
//
//  One meeting heads-up card on the shelf: the meetings starting in one
//  minute, when, and Dismiss. Its text is OpenClickyCore's
//  `MeetingHeadsUpText`.
//

import OpenClickyCore
import SwiftUI

/// Hosted by `ShelfView` above the job cards, in the job cards' style.
///
/// Both flags are read on every render (`ShelfState`); the titles and
/// locations are someone else's text, so during a call:
/// - `areDetailsHiddenOnScreen` (another app may hear and windows show in
///   screen recordings: the user may be sharing their screen): the card shows
///   only the line without details;
/// - `areDetailsHiddenFromVoiceOver` (another app may hear, whatever windows
///   show: VoiceOver's voice reaches the call's microphone): VoiceOver gets
///   only the line without details, and the title and location rows are
///   hidden from it.
/// The card changes back as soon as the call ends, with nothing said again.
struct MeetingHeadsUpCardView: View {
    let group: MeetingHeadsUpGroup
    let areDetailsHiddenOnScreen: Bool
    let areDetailsHiddenFromVoiceOver: Bool
    let dismiss: () -> Void

    var body: some View {
        // `autoupdatingCurrent`: a time-zone or 24-hour clock change shows at
        // the next render.
        let card = MeetingHeadsUpText.card(for: group, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
        let lineWithoutDetails = MeetingHeadsUpText.lineWithoutDetails(for: group, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
        VStack(alignment: .leading, spacing: 8) {
            if areDetailsHiddenOnScreen {
                Text(lineWithoutDetails)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(DS.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            } else {
                ForEach(Array(card.meetings.enumerated()), id: \.offset) { _, cardMeeting in
                    meetingRow(cardMeeting)
                        .accessibilityHidden(areDetailsHiddenFromVoiceOver)
                }
                if let moreMeetingsText = card.moreMeetingsText {
                    Text(moreMeetingsText)
                        .font(.system(size: 11))
                        .foregroundColor(DS.Colors.textSecondary)
                }
            }

            HStack(spacing: 8) {
                // Counts down by itself; the card goes at the start.
                Text("in \(Text(group.startDate, style: .relative))")
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                JobCardButton(title: "Dismiss", accessibilityLabel: "Dismiss the heads-up", action: dismiss)
            }
        }
        .shelfCardChrome()
        .accessibilityElement(children: .contain)
        // Labelled by its title, or by the line without details while they're
        // hidden from VoiceOver.
        .accessibilityLabel(areDetailsHiddenFromVoiceOver ? lineWithoutDetails : card.meetings[0].title)
        // Escape on a focused card dismisses it.
        .onExitCommand(perform: dismiss)
    }

    private func meetingRow(_ cardMeeting: MeetingHeadsUpText.CardMeeting) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(cardMeeting.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(DS.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(cardMeeting.timeRange)
                .font(.system(size: 11))
                .foregroundColor(DS.Colors.textSecondary)
            if let location = cardMeeting.location {
                Text(location)
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

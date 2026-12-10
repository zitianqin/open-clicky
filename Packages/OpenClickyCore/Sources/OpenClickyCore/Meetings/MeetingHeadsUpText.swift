import Foundation

// Everything a heads-up shows or says (plan D4 with Revision 1 item 8). Titles and
// locations come from whoever sent the invitation. They never reach a model, so directive
// tags aren't removed; what matters is that they can't read as something else:
// - on the card, every invisible scalar is shown as `\u{XXXX}`
//   (`JobApprovalCardText.showingInvisibleScalars`), so a bidi override can't reorder
//   the text, and the text is capped in whole characters;
// - spoken, invisible scalars are dropped (a voice can't say "\u{202E}"), and the title is
//   capped shorter, since a line read aloud must stay short.
// Times are absolute ("starts at 10:30"), so a line said a minute late is still true.
public enum MeetingHeadsUpText {
    // Shown for a meeting with no title, or one made only of whitespace (or, spoken, only
    // of invisible scalars).
    static let untitledMeetingTitle = "A meeting"
    // The card's caps are the chat agenda's: a title or a location's first line is a line,
    // and past 200 scalars it is someone writing a message into it.
    static let maximumCardTitleUnicodeScalarCount = CalendarAgendaQuoting.maximumEventTitleUnicodeScalarCount
    static let maximumCardLocationUnicodeScalarCount = CalendarAgendaQuoting.maximumEventLocationUnicodeScalarCount
    // About five seconds of speech: a title past it is a description, not a name.
    static let maximumSpokenTitleUnicodeScalarCount = 80
    // A card lists this many meetings of its minute, then "and n more", so a flood of
    // invitations at one time can't grow the shelf without limit.
    public static let maximumCardMeetingCount = 3
    // Appended to a card text that was cut, so the user knows there is more.
    static let truncationMarker = "…"
    // Joins the start and end times on the card.
    static let timeRangeSeparator = " – "
    // Kept when speaking: the zero-width joiner and non-joiner change how emoji and some
    // scripts (Persian, the Indic scripts) are spelled, as `UntrustedTextQuoting` keeps them.
    private static let keptSpokenFormatScalars: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]

    // One meeting as the card shows it.
    public struct CardMeeting: Hashable, Sendable {
        public let title: String
        // "10:30 – 11:00", in the user's locale and time zone.
        public let timeRange: String
        // The location's first line, nil when there is none.
        public let location: String?
    }

    // A card's text: its first meetings, and how many more its minute holds.
    public struct Card: Hashable, Sendable {
        public let meetings: [CardMeeting]
        public let moreMeetingCount: Int
        // "and 2 more", nil when every meeting is listed.
        public var moreMeetingsText: String? { moreMeetingCount > 0 ? "and \(moreMeetingCount) more" : nil }
    }

    // Pass `Calendar.autoupdatingCurrent` and `Locale.autoupdatingCurrent`: the calendar's
    // time zone places the times, and the locale's hour cycle (which carries the system's
    // 24-hour setting) writes them.
    public static func card(for group: MeetingHeadsUpGroup, calendar: Calendar, locale: Locale) -> Card {
        let listedMeetings = group.meetings.prefix(maximumCardMeetingCount).map { meeting in
            CardMeeting(
                title: cardTitle(of: meeting.title),
                timeRange: timeText(of: meeting.startDate, calendar: calendar, locale: locale)
                    + timeRangeSeparator
                    + timeText(of: meeting.endDate, calendar: calendar, locale: locale),
                location: meeting.location
                    .flatMap(CalendarAgendaQuoting.firstLine(of:))
                    .map { shownOnCard($0, maximumUnicodeScalarCount: maximumCardLocationUnicodeScalarCount) }
            )
        }
        return Card(meetings: listedMeetings, moreMeetingCount: group.meetings.count - listedMeetings.count)
    }

    // The line said aloud (and captioned and given to VoiceOver when nothing stops it):
    // "“Design review” starts at 10:30." or "“Design review” and 2 other meetings start at
    // 10:30."
    public static func spokenLine(for group: MeetingHeadsUpGroup, calendar: Calendar, locale: Locale) -> String {
        let quotedTitle = "“" + spokenTitle(of: group.meetings[0].title) + "”"
        let startText = timeText(of: group.startDate, calendar: calendar, locale: locale)
        let otherMeetingCount = group.meetings.count - 1
        switch otherMeetingCount {
        case 0:
            return "\(quotedTitle) starts at \(startText)."
        case 1:
            return "\(quotedTitle) and 1 other meeting start at \(startText)."
        default:
            return "\(quotedTitle) and \(otherMeetingCount) other meetings start at \(startText)."
        }
    }

    // The line for while another app uses the microphone: no title and no location, since
    // the user may be sharing their screen and the title is someone else's text.
    public static func lineWithoutDetails(for group: MeetingHeadsUpGroup, calendar: Calendar, locale: Locale) -> String {
        let startText = timeText(of: group.startDate, calendar: calendar, locale: locale)
        return group.meetings.count == 1
            ? "\(untitledMeetingTitle) starts at \(startText)."
            : "\(group.meetings.count) meetings start at \(startText)."
    }

    // MARK: - Pieces

    static func cardTitle(of title: String?) -> String {
        guard let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedTitle.isEmpty else {
            return untitledMeetingTitle
        }
        return shownOnCard(trimmedTitle, maximumUnicodeScalarCount: maximumCardTitleUnicodeScalarCount)
    }

    static func spokenTitle(of title: String?) -> String {
        let speakableTitle = droppingInvisibleScalars(from: title ?? "")
        guard !speakableTitle.isEmpty else { return untitledMeetingTitle }
        return UntrustedTextQuoting.wholeCharacterPrefix(of: speakableTitle, maximumUnicodeScalarCount: maximumSpokenTitleUnicodeScalarCount).text
    }

    // Capped first, then escaped: cutting the escaped text could split a `\u{XXXX}` in two.
    // The cap counts the text's own scalars, so an escaped title shows longer than the cap.
    private static func shownOnCard(_ text: String, maximumUnicodeScalarCount: Int) -> String {
        let cut = UntrustedTextQuoting.wholeCharacterPrefix(of: text, maximumUnicodeScalarCount: maximumUnicodeScalarCount)
        let shownText = JobApprovalCardText.showingInvisibleScalars(in: cut.text)
        return cut.isTruncated ? shownText + truncationMarker : shownText
    }

    // Format characters dropped (but the joiners), controls and line breaks turned into a
    // space so words either side stay apart, whitespace runs made one space, then trimmed.
    private static func droppingInvisibleScalars(from text: String) -> String {
        var speakableText = ""
        for unicodeScalar in text.unicodeScalars {
            switch unicodeScalar.properties.generalCategory {
            case .format where !keptSpokenFormatScalars.contains(unicodeScalar):
                continue
            case .control, .lineSeparator, .paragraphSeparator:
                speakableText.unicodeScalars.append(" ")
            default:
                speakableText.unicodeScalars.append(unicodeScalar)
            }
        }
        return speakableText
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    // "10:30 AM" or "10:30": the hour and minute style routines use, whose hour follows
    // the locale's hour cycle.
    static func timeText(of date: Date, calendar: Calendar, locale: Locale) -> String {
        date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute())
    }
}

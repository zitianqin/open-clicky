import Foundation

// The seams between the Mac apps tools and the frameworks that hold the data, so the
// tools are tested with fakes and never touch the user's real calendars, reminders or
// contacts. Every implementation reads the permission's current status first and fails
// with `accessNotGranted` rather than asking: a tool call never shows a prompt (plan D5).

// Calendar events are read through `CalendarAgendaReader` (MacData), the one agenda
// reader chat uses too. Adding one goes through this writer, which the helper's EventKit
// implementation (S6) provides.
public protocol CalendarEventWriting: Sendable {
    func createEvent(_ creationRequest: CalendarEventCreationRequest) async throws(MacDataAccessError) -> CalendarEvent
}

public protocol MacRemindersAccess: Sendable {
    func reminders(matching listRequest: RemindersListRequest) async throws(MacDataAccessError) -> [MacReminder]
    func createReminder(_ creationRequest: ReminderCreationRequest) async throws(MacDataAccessError) -> MacReminder
    func completeReminder(identifier: String) async throws(MacDataAccessError) -> MacReminder
}

public protocol MacContactsAccess: Sendable {
    func contacts(matchingName name: String, maximumContactCount: Int) async throws(MacDataAccessError) -> [MacContact]
}

public protocol MacFileSearch: Sendable {
    func files(matching spotlightQuery: SpotlightQuery) async throws(MacDataAccessError) -> [MacFileSearchResult]
}

// A day with no time of day (all-day events, a reminder due on a day), or a moment.
public enum MacToolDate: Hashable, Sendable {
    case day(MacToolDay)
    case moment(Date)
}

// A calendar day in the user's time zone, already checked to exist (no 30 February).
public struct MacToolDay: Hashable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int

    public var dateComponents: DateComponents {
        DateComponents(year: year, month: month, day: day)
    }
}

public struct CalendarEventListRequest: Hashable, Sendable {
    public let startDate: Date
    // Exclusive.
    public let endDate: Date
    // Only events whose title or location contains it (ignoring case), when given.
    public let matchingText: String?
    public let maximumEventCount: Int
}

public struct CalendarEventCreationRequest: Hashable, Sendable {
    public enum Timing: Hashable, Sendable {
        case timed(startDate: Date, endDate: Date)
        // Both days included.
        case allDay(firstDay: MacToolDay, lastDay: MacToolDay)
    }

    public let title: String
    public let timing: Timing
    // The calendar's title; the user's default calendar for new events when nil.
    public let calendarName: String?
    public let location: String?
    public let notes: String?
}

public struct RemindersListRequest: Hashable, Sendable {
    // The list's title; every list when nil.
    public let listName: String?
    public let includesCompleted: Bool
    // Only reminders due before it, when given.
    public let dueBefore: Date?
    public let maximumReminderCount: Int
}

public struct ReminderCreationRequest: Hashable, Sendable {
    public let title: String
    public let due: MacToolDate?
    // The list's title; the user's default list for new reminders when nil.
    public let listName: String?
    public let notes: String?
}

public struct MacReminder: Hashable, Sendable {
    // EventKit's `calendarItemIdentifier`, which `reminders_complete` takes.
    public let identifier: String
    public let title: String
    public let listName: String
    public let due: MacToolDate?
    public let isCompleted: Bool

    public init(identifier: String, title: String, listName: String, due: MacToolDate?, isCompleted: Bool) {
        self.identifier = identifier
        self.title = title
        self.listName = listName
        self.due = due
        self.isCompleted = isCompleted
    }
}

// Name, organisation, emails and phone numbers only: the smallest set a job needs to
// reach someone (plan D11). No notes, addresses or birthdays.
public struct MacContact: Hashable, Sendable {
    public let name: String
    public let organization: String?
    public let emailAddresses: [String]
    public let phoneNumbers: [String]

    public init(name: String, organization: String?, emailAddresses: [String], phoneNumbers: [String]) {
        self.name = name
        self.organization = organization
        self.emailAddresses = emailAddresses
        self.phoneNumbers = phoneNumbers
    }
}

public struct MacFileSearchResult: Hashable, Sendable {
    public let path: String
    public let displayName: String
    // The Uniform Type Identifier Spotlight recorded, when it has one.
    public let contentTypeIdentifier: String?
    public let modificationDate: Date?

    public init(path: String, displayName: String, contentTypeIdentifier: String?, modificationDate: Date?) {
        self.path = path
        self.displayName = displayName
        self.contentTypeIdentifier = contentTypeIdentifier
        self.modificationDate = modificationDate
    }
}

// Why a framework call didn't give an answer. Each description is the tool's error text,
// written for the job's model, which relays it to the user.
public enum MacDataAccessError: Error, Hashable, Sendable, CustomStringConvertible {
    // Not granted, denied, revoked or never asked: all the same to a tool, which never asks.
    case accessNotGranted(MacToolGroup)
    case calendarNotFound(name: String, availableNames: [String])
    case reminderListNotFound(name: String, availableNames: [String])
    case reminderNotFound(identifier: String)
    case failed(detail: String)

    public var description: String {
        switch self {
        case .accessNotGranted(let toolGroup):
            return "OpenClicky isn't allowed to use \(toolGroup.displayName). The user can allow it by turning on \(toolGroup.displayName) for Mac apps in OpenClicky's Settings › Connectors."
        case .calendarNotFound(let name, let availableNames):
            return "There's no calendar named \(Self.quoted(name)). Calendars: \(availableNames.map(Self.quoted).joined(separator: ", "))."
        case .reminderListNotFound(let name, let availableNames):
            return "There's no reminders list named \(Self.quoted(name)). Lists: \(availableNames.map(Self.quoted).joined(separator: ", "))."
        case .reminderNotFound(let identifier):
            return "There's no reminder with id \(Self.quoted(identifier))."
        case .failed(let detail):
            return "It didn't work: \(detail)"
        }
    }

    // JSON string quoting, so a name holding quotes or line breaks reads unambiguously.
    private static func quoted(_ text: String) -> String {
        MCPStdioServer.encodedLine(.string(text))
    }
}

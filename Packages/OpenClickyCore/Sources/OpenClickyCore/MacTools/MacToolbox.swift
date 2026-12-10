import Foundation

// What the Mac apps tools read and write through. A group's backends are needed only
// when the group is enabled.
public struct MacToolBackends: Sendable {
    // The one agenda reader (MacData), shared with chat: its deadline, single fetch at a
    // time, and cancelled and declined events left out apply to jobs too.
    public var calendarReader: CalendarAgendaReader?
    public var calendarWriter: (any CalendarEventWriting)?
    public var reminders: (any MacRemindersAccess)?
    public var contacts: (any MacContactsAccess)?
    public var fileSearch: (any MacFileSearch)?
    public var attachmentCopy: JobAttachmentCopy?

    public init(calendarReader: CalendarAgendaReader? = nil, calendarWriter: (any CalendarEventWriting)? = nil, reminders: (any MacRemindersAccess)? = nil, contacts: (any MacContactsAccess)? = nil, fileSearch: (any MacFileSearch)? = nil, attachmentCopy: JobAttachmentCopy? = nil) {
        self.calendarReader = calendarReader
        self.calendarWriter = calendarWriter
        self.reminders = reminders
        self.contacts = contacts
        self.fileSearch = fileSearch
        self.attachmentCopy = attachmentCopy
    }
}

public enum MacToolboxConfigurationError: Error, Hashable, Sendable, CustomStringConvertible {
    case missingBackend(MacToolGroup)

    public var description: String {
        switch self {
        case .missingBackend(let toolGroup):
            return "\(toolGroup.displayName) is enabled but has nothing to read it through"
        }
    }
}

// The Mac apps connector's tools for one job turn (the helper lives as long as the CLI's
// turn): only the enabled groups' tools are listed or callable. Every call's arguments are
// checked by `MacToolInput` before a backend is touched, and every failure is an `isError`
// result the model can read.
//
// Two rules hold across calls within the turn, so a tool can only act on what this turn
// itself was shown: `copy_file_into_job` takes only a path `spotlight_search` returned
// (Revision 1 item 6), and `reminders_complete` only an id `reminders_list` or
// `reminders_create` returned. The model can't name an arbitrary file or reminder.
public actor MacToolbox: MCPToolProvider {
    // How long `calendar_list_events` waits for EventKit. A job can wait far longer than a
    // chat turn (`CalendarAgendaReader.maximumChatAgendaWait`), and a year's range is many
    // times R8's 6–31 ms for a day; the bound only keeps a stuck fetch from holding the
    // call, which the reader then lets run on.
    static let maximumCalendarListWait: Duration = .seconds(10)

    public nonisolated let toolDefinitions: [MCPToolDefinition]
    private let enabledToolNames: Set<MacToolName>
    private let backends: MacToolBackends
    private let input: MacToolInput
    private let jobFolderURL: URL
    private let timeZone: TimeZone
    private var pathsFoundBySpotlight: Set<String> = []
    private var reminderIdentifiersShown: Set<String> = []

    public init(enabledGroups: Set<MacToolGroup>, backends: MacToolBackends, jobFolderURL: URL, timeZone: TimeZone) throws(MacToolboxConfigurationError) {
        for toolGroup in MacToolGroup.allCases where enabledGroups.contains(toolGroup) {
            let hasBackend: Bool
            switch toolGroup {
            case .calendar: hasBackend = backends.calendarReader != nil && backends.calendarWriter != nil
            case .reminders: hasBackend = backends.reminders != nil
            case .contacts: hasBackend = backends.contacts != nil
            case .files: hasBackend = backends.fileSearch != nil && backends.attachmentCopy != nil
            }
            guard hasBackend else { throw .missingBackend(toolGroup) }
        }
        let enabledToolNames = MacToolName.allCases.filter { enabledGroups.contains($0.group) }
        self.enabledToolNames = Set(enabledToolNames)
        self.toolDefinitions = enabledToolNames.map(MacToolCatalog.definition(of:))
        self.backends = backends
        self.input = MacToolInput(timeZone: timeZone)
        self.jobFolderURL = jobFolderURL
        self.timeZone = timeZone
    }

    public func callTool(named toolName: String, arguments: [String: JobJSONValue]) async -> MCPToolCallResult? {
        guard let macToolName = MacToolName(rawValue: toolName), enabledToolNames.contains(macToolName) else { return nil }
        let request: MacToolRequest
        do {
            request = try input.request(for: macToolName, arguments: arguments)
        } catch {
            return .failure(error.description)
        }
        do {
            return .success(MCPStdioServer.encodedLine(try await perform(request)))
        } catch let dataAccessError as MacDataAccessError {
            return .failure(dataAccessError.description)
        } catch let attachmentCopyError as JobAttachmentCopyError {
            return .failure(attachmentCopyError.description)
        } catch let toolboxRefusal as ToolboxRefusal {
            return .failure(toolboxRefusal.description)
        } catch {
            return .failure("It didn't work: \(error)")
        }
    }

    private struct ToolboxRefusal: Error, CustomStringConvertible {
        let description: String
    }

    // The backend for an enabled group; `init` refused a configuration without one.
    private func backend<Backend>(_ backend: Backend?, of toolGroup: MacToolGroup) throws -> Backend {
        guard let backend else { throw ToolboxRefusal(description: MacToolboxConfigurationError.missingBackend(toolGroup).description) }
        return backend
    }

    private func perform(_ request: MacToolRequest) async throws -> JobJSONValue {
        switch request {
        case .calendarListEvents(let listRequest):
            let calendarAgenda = try await agenda(for: listRequest)
            return .object([
                "events": .array(calendarAgenda.events.map(value(of:))),
                "moreEventCount": .integer(Int64(calendarAgenda.leftOutEventCount)),
            ])
        case .calendarCreateEvent(let creationRequest):
            let event = try await backend(backends.calendarWriter, of: .calendar).createEvent(creationRequest)
            return .object(["created": value(of: event)])
        case .remindersList(let listRequest):
            let reminders = try await backend(backends.reminders, of: .reminders).reminders(matching: listRequest).prefix(listRequest.maximumReminderCount)
            reminderIdentifiersShown.formUnion(reminders.map(\.identifier))
            return .object([
                "reminders": .array(reminders.map(value(of:))),
                "mayHaveMore": .bool(reminders.count >= listRequest.maximumReminderCount),
            ])
        case .remindersCreate(let creationRequest):
            let reminder = try await backend(backends.reminders, of: .reminders).createReminder(creationRequest)
            reminderIdentifiersShown.insert(reminder.identifier)
            return .object(["created": value(of: reminder)])
        case .remindersComplete(let identifier):
            guard reminderIdentifiersShown.contains(identifier) else {
                throw ToolboxRefusal(description: "Only a reminder that reminders_list or reminders_create gave in this job turn can be completed; list the reminders first")
            }
            let reminder = try await backend(backends.reminders, of: .reminders).completeReminder(identifier: identifier)
            return .object(["completed": value(of: reminder)])
        case .contactsSearch(let name):
            let contacts = try await backend(backends.contacts, of: .contacts).contacts(matchingName: name, maximumContactCount: MacToolInput.maximumContactCount).prefix(MacToolInput.maximumContactCount)
            return .object(["contacts": .array(contacts.map(value(of:)))])
        case .spotlightSearch(let spotlightQuery):
            let files = try await backend(backends.fileSearch, of: .files).files(matching: spotlightQuery).prefix(spotlightQuery.maximumResultCount)
            pathsFoundBySpotlight.formUnion(files.map(\.path))
            return .object(["files": .array(files.map(value(of:)))])
        case .copyFileIntoJob(let path):
            guard pathsFoundBySpotlight.contains(path) else {
                throw ToolboxRefusal(description: "Only a path that spotlight_search gave in this job turn can be copied; search for the file first")
            }
            let attachmentCopy = try backend(backends.attachmentCopy, of: .files)
            let checkedSource = try attachmentCopy.checkSource(atPath: path)
            let copiedAttachment = try attachmentCopy.copy(checkedSource, intoJobFolder: jobFolderURL)
            return .object(["copied": .object([
                "path": .string(copiedAttachment.relativePath),
                "byteCount": .integer(copiedAttachment.byteCount),
            ])])
        }
    }

    // Every event in the range from the shared reader, then those matching the text, sorted
    // and capped by `CalendarAgenda` (which also counts the ones left out).
    private func agenda(for listRequest: CalendarEventListRequest) async throws -> CalendarAgenda {
        let calendarReader = try backend(backends.calendarReader, of: .calendar)
        let readOutcome = await calendarReader.agenda(
            from: listRequest.startDate,
            lookingAhead: .seconds(listRequest.endDate.timeIntervalSince(listRequest.startDate)),
            timeZone: timeZone,
            maximumEventCount: Int.max,
            waitingAtMost: Self.maximumCalendarListWait)
        switch readOutcome {
        case .read(let everyEventAgenda):
            let matchingEvents = everyEventAgenda.events.filter { event in
                guard let matchingText = listRequest.matchingText else { return true }
                return [event.title, event.location].contains { $0?.localizedCaseInsensitiveContains(matchingText) ?? false }
            }
            return CalendarAgenda(events: matchingEvents, windowStart: everyEventAgenda.windowStart, windowEnd: everyEventAgenda.windowEnd, timeZone: timeZone, maximumEventCount: listRequest.maximumEventCount)
        case .accessNotGranted:
            throw MacDataAccessError.accessNotGranted(.calendar)
        case .timedOut, .earlierReadStillRunning:
            throw MacDataAccessError.failed(detail: "Calendar didn't answer in time; try again shortly")
        }
    }

    // MARK: Results as JSON

    private func value(of event: CalendarEvent) -> JobJSONValue {
        var fields: [String: JobJSONValue] = ["allDay": .bool(event.isAllDay)]
        if let title = event.title { fields["title"] = .string(title) }
        if event.isAllDay {
            // EventKit ends an all-day event at the end of its last day, so that is the day shown.
            fields["start"] = .string(dayText(of: event.startDate))
            fields["end"] = .string(dayText(of: event.endDate))
        } else {
            fields["start"] = .string(momentText(of: event.startDate))
            fields["end"] = .string(momentText(of: event.endDate))
        }
        if let location = event.location { fields["location"] = .string(location) }
        return .object(fields)
    }

    private func value(of reminder: MacReminder) -> JobJSONValue {
        var fields: [String: JobJSONValue] = [
            "id": .string(reminder.identifier),
            "title": .string(reminder.title),
            "list": .string(reminder.listName),
            "completed": .bool(reminder.isCompleted),
        ]
        if let due = reminder.due { fields["due"] = .string(text(of: due)) }
        return .object(fields)
    }

    private func value(of contact: MacContact) -> JobJSONValue {
        var fields: [String: JobJSONValue] = [
            "name": .string(contact.name),
            "emails": .array(contact.emailAddresses.map { .string($0) }),
            "phones": .array(contact.phoneNumbers.map { .string($0) }),
        ]
        if let organization = contact.organization { fields["organization"] = .string(organization) }
        return .object(fields)
    }

    private func value(of file: MacFileSearchResult) -> JobJSONValue {
        var fields: [String: JobJSONValue] = [
            "path": .string(file.path),
            "name": .string(file.displayName),
        ]
        if let contentTypeIdentifier = file.contentTypeIdentifier { fields["kind"] = .string(contentTypeIdentifier) }
        if let modificationDate = file.modificationDate { fields["modified"] = .string(momentText(of: modificationDate)) }
        return .object(fields)
    }

    private func text(of macToolDate: MacToolDate) -> String {
        switch macToolDate {
        case .day(let calendarDay):
            return String(format: "%04d-%02d-%02d", calendarDay.year, calendarDay.month, calendarDay.day)
        case .moment(let momentDate):
            return momentText(of: momentDate)
        }
    }

    // In the user's time zone with its offset, the form the tools take.
    private func momentText(of date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private func dayText(of date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withFullDate]
        return formatter.string(from: date)
    }
}

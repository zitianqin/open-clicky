import Foundation
@testable import OpenClickyCore

// Fakes behind the Mac apps protocols, so no test touches the real Calendar, Reminders,
// Contacts or Spotlight. Each records what it was asked.
// Fixed events, read the way EventKit's source is (synchronously, never asking).
struct FakeCalendarEventSource: CalendarEventSource {
    let events: [CalendarEvent]
    var accessStatus: CalendarAccessStatus = .fullAccess

    func events(from start: Date, to end: Date) throws(CalendarEventFetchFailure) -> [CalendarEvent] {
        guard accessStatus == .fullAccess else { throw .accessNotGranted(accessStatus) }
        return events
    }
}

actor FakeCalendarWriter: CalendarEventWriting {
    private(set) var creationRequests: [CalendarEventCreationRequest] = []

    func createEvent(_ creationRequest: CalendarEventCreationRequest) async throws(MacDataAccessError) -> CalendarEvent {
        creationRequests.append(creationRequest)
        guard case .timed(let startDate, let endDate) = creationRequest.timing else {
            return CalendarEvent(title: creationRequest.title, startDate: .distantPast, endDate: .distantPast, isAllDay: true, location: nil)
        }
        return CalendarEvent(title: creationRequest.title, startDate: startDate, endDate: endDate, isAllDay: false, location: creationRequest.location)
    }
}

actor FakeRemindersAccess: MacRemindersAccess {
    var remindersToReturn: [MacReminder] = []
    var accessError: MacDataAccessError?
    private(set) var completedIdentifiers: [String] = []

    func setReminders(_ reminders: [MacReminder]) { remindersToReturn = reminders }
    func setAccessError(_ error: MacDataAccessError?) { accessError = error }

    func reminders(matching listRequest: RemindersListRequest) async throws(MacDataAccessError) -> [MacReminder] {
        if let accessError { throw accessError }
        return remindersToReturn
    }

    func createReminder(_ creationRequest: ReminderCreationRequest) async throws(MacDataAccessError) -> MacReminder {
        if let accessError { throw accessError }
        return MacReminder(identifier: "created-1", title: creationRequest.title, listName: creationRequest.listName ?? "Reminders", due: creationRequest.due, isCompleted: false)
    }

    func completeReminder(identifier: String) async throws(MacDataAccessError) -> MacReminder {
        if let accessError { throw accessError }
        completedIdentifiers.append(identifier)
        return MacReminder(identifier: identifier, title: "Done", listName: "Reminders", due: nil, isCompleted: true)
    }
}

actor FakeContactsAccess: MacContactsAccess {
    private(set) var searchedNames: [String] = []

    func contacts(matchingName name: String, maximumContactCount: Int) async throws(MacDataAccessError) -> [MacContact] {
        searchedNames.append(name)
        return [MacContact(name: "Ada Example", organization: "Analytical Engines", emailAddresses: ["ada@example.com"], phoneNumbers: ["+1 555 0100"])]
    }
}

actor FakeFileSearch: MacFileSearch {
    var resultsToReturn: [MacFileSearchResult] = []
    private(set) var queries: [SpotlightQuery] = []

    func setResults(_ results: [MacFileSearchResult]) { resultsToReturn = results }

    func files(matching spotlightQuery: SpotlightQuery) async throws(MacDataAccessError) -> [MacFileSearchResult] {
        queries.append(spotlightQuery)
        return resultsToReturn
    }
}

// A scratch folder standing in for the user's home folder, by its real path (the
// temporary folder is under /var, a link, and the copier refuses links below the home).
struct ScratchHomeFolder {
    let homeFolderURL: URL

    init() throws {
        let scratchURL = FileManager.default.temporaryDirectory.appending(path: "mactools-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scratchURL, withIntermediateDirectories: true)
        guard let realPath = realpath(scratchURL.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(realPath) }
        homeFolderURL = URL(filePath: String(cString: realPath), directoryHint: .isDirectory)
    }

    func url(_ relativePath: String) -> URL {
        homeFolderURL.appending(path: relativePath)
    }

    @discardableResult
    func writeFile(_ relativePath: String, contents: String = "file contents") throws -> URL {
        let fileURL = url(relativePath)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: fileURL)
        return fileURL
    }

    func makeFolder(_ relativePath: String) throws -> URL {
        let folderURL = url(relativePath)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        return folderURL
    }

    func remove() {
        try? FileManager.default.removeItem(at: homeFolderURL)
    }
}

func decodedJSON(_ line: String?) throws -> JobJSONValue {
    try JSONDecoder().decode(JobJSONValue.self, from: Data((line ?? "").utf8))
}

// `subscript(key:)` and `stringValue` come from JobApprovalTests.
extension JobJSONValue {
    var arrayValue: [JobJSONValue]? {
        guard case .array(let arrayValue) = self else { return nil }
        return arrayValue
    }
}

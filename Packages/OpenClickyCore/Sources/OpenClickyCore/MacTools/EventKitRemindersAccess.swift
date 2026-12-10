import EventKit
import Foundation

// Reminders through EventKit, for the Mac apps tools. Every call reads the authorization
// status first and works only with full access: it never calls `requestFullAccessToReminders`,
// so a job's tool call can't show a prompt (plan D5; Settings asks when the switch is
// turned on). The helper sees OpenClicky's grant because macOS attributes the request to
// the app that started the CLI (spike R1).
public actor EventKitRemindersAccess: MacRemindersAccess {
    private let eventStore = EKEventStore()
    private let timeZone: TimeZone

    public init(timeZone: TimeZone) {
        self.timeZone = timeZone
    }

    public func reminders(matching listRequest: RemindersListRequest) async throws(MacDataAccessError) -> [MacReminder] {
        try requireFullAccess()
        let reminderLists = try lists(named: listRequest.listName)
        let predicate = listRequest.includesCompleted
            ? eventStore.predicateForReminders(in: reminderLists)
            : eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: listRequest.dueBefore, calendars: reminderLists)
        let dueBefore = listRequest.dueBefore
        let timeZone = timeZone
        let fetchedReminders: [MacReminder]? = await withCheckedContinuation { continuation in
            // EventKit calls back on its own queue; the reminders are turned into values
            // there, since `EKReminder` can't cross to another thread. Nil means the fetch
            // failed (EventKit gives no reason).
            eventStore.fetchReminders(matching: predicate) { reminders in
                // The predicate with completed reminders has no due-date range of its own.
                let remindersDueInRange = reminders?.filter { reminder in
                    guard let dueBefore else { return true }
                    guard let dueDate = reminder.dueDateComponents.flatMap({ Self.date(from: $0, timeZone: timeZone) }) else { return false }
                    return dueDate < dueBefore
                }
                continuation.resume(returning: remindersDueInRange?.map { Self.macReminder(from: $0, timeZone: timeZone) })
            }
        }
        guard let fetchedReminders else { throw .failed(detail: "Reminders couldn't be read") }
        // Soonest due first, undated last, then by title, so a capped list keeps the most pressing.
        let sortedReminders = fetchedReminders.sorted { firstReminder, secondReminder in
            let firstDueDate = firstReminder.due.flatMap { Self.date(of: $0, timeZone: timeZone) } ?? .distantFuture
            let secondDueDate = secondReminder.due.flatMap { Self.date(of: $0, timeZone: timeZone) } ?? .distantFuture
            if firstDueDate != secondDueDate { return firstDueDate < secondDueDate }
            return firstReminder.title.localizedStandardCompare(secondReminder.title) == .orderedAscending
        }
        return Array(sortedReminders.prefix(listRequest.maximumReminderCount))
    }

    public func createReminder(_ creationRequest: ReminderCreationRequest) async throws(MacDataAccessError) -> MacReminder {
        try requireFullAccess()
        let reminder = EKReminder(eventStore: eventStore)
        reminder.title = creationRequest.title
        reminder.notes = creationRequest.notes
        if let listName = creationRequest.listName {
            reminder.calendar = try lists(named: listName).first
        } else {
            guard let defaultList = eventStore.defaultCalendarForNewReminders() else {
                throw .failed(detail: "the user has no default reminders list; name a list")
            }
            reminder.calendar = defaultList
        }
        switch creationRequest.due {
        case nil:
            break
        case .day(let calendarDay):
            // A day without a time: due that day, as Reminders shows an undated-time reminder.
            reminder.dueDateComponents = calendarDay.dateComponents
        case .moment(let momentDate):
            var dueDateComponents = MacToolInput.gregorianCalendar(in: timeZone).dateComponents([.year, .month, .day, .hour, .minute, .second], from: momentDate)
            dueDateComponents.timeZone = timeZone
            reminder.dueDateComponents = dueDateComponents
        }
        do {
            try eventStore.save(reminder, commit: true)
        } catch {
            throw .failed(detail: error.localizedDescription)
        }
        return Self.macReminder(from: reminder, timeZone: timeZone)
    }

    public func completeReminder(identifier: String) async throws(MacDataAccessError) -> MacReminder {
        try requireFullAccess()
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw .reminderNotFound(identifier: identifier)
        }
        reminder.isCompleted = true
        do {
            try eventStore.save(reminder, commit: true)
        } catch {
            throw .failed(detail: error.localizedDescription)
        }
        return Self.macReminder(from: reminder, timeZone: timeZone)
    }

    // Full access only: write-only access can't list, and anything else was never granted.
    private func requireFullAccess() throws(MacDataAccessError) {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
            throw .accessNotGranted(.reminders)
        }
    }

    // Every list when nil; otherwise the lists with that title, ignoring case.
    private func lists(named listName: String?) throws(MacDataAccessError) -> [EKCalendar] {
        let allLists = eventStore.calendars(for: .reminder)
        guard let listName else { return allLists }
        let matchingLists = allLists.filter { $0.title.compare(listName, options: [.caseInsensitive]) == .orderedSame }
        guard !matchingLists.isEmpty else {
            throw .reminderListNotFound(name: listName, availableNames: allLists.map(\.title).sorted())
        }
        return matchingLists
    }

    private static func macReminder(from reminder: EKReminder, timeZone: TimeZone) -> MacReminder {
        MacReminder(
            identifier: reminder.calendarItemIdentifier,
            title: reminder.title ?? "",
            listName: reminder.calendar?.title ?? "",
            due: reminder.dueDateComponents.flatMap { macToolDate(from: $0, timeZone: timeZone) },
            isCompleted: reminder.isCompleted)
    }

    // A due date with an hour is a moment; one without is a day.
    private static func macToolDate(from dueDateComponents: DateComponents, timeZone: TimeZone) -> MacToolDate? {
        if dueDateComponents.hour == nil, let year = dueDateComponents.year, let month = dueDateComponents.month, let day = dueDateComponents.day {
            return .day(MacToolDay(year: year, month: month, day: day))
        }
        return date(from: dueDateComponents, timeZone: timeZone).map(MacToolDate.moment)
    }

    private static func date(from dueDateComponents: DateComponents, timeZone: TimeZone) -> Date? {
        MacToolInput.gregorianCalendar(in: dueDateComponents.timeZone ?? timeZone).date(from: dueDateComponents)
    }

    private static func date(of macToolDate: MacToolDate, timeZone: TimeZone) -> Date? {
        switch macToolDate {
        case .day(let calendarDay):
            return MacToolInput.gregorianCalendar(in: timeZone).date(from: calendarDay.dateComponents)
        case .moment(let momentDate):
            return momentDate
        }
    }
}

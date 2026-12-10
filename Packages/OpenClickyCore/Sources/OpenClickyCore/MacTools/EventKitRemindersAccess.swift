import EventKit
import Foundation

// Reminders through EventKit, for the Mac apps tools. Every call reads the authorization
// status first and works only with full access: it never calls `requestFullAccessToReminders`,
// so a job's tool call can't show a prompt (plan D5; Settings asks when the switch is
// turned on). The helper sees OpenClicky's grant because macOS attributes the request to
// the app that started the CLI (spike R1).
//
// EventKit blocks, so every call runs on `eventKitQueue` within
// `MacToolBlockingCall.maximumFrameworkCallWait`. The store is touched only there, made on
// the first call with full access (as `EventKitCalendarEventSource` does: a store made
// before access was granted can keep seeing nothing) and dropped when access goes.
public final class EventKitRemindersAccess: MacRemindersAccess, @unchecked Sendable {
    private let eventKitQueue = DispatchQueue(label: "OpenClicky Mac apps reminders")
    // Only read or written on `eventKitQueue`.
    private var eventStore: EKEventStore?
    private let timeZone: TimeZone

    public init(timeZone: TimeZone) {
        self.timeZone = timeZone
    }

    public func reminders(matching listRequest: RemindersListRequest) async throws(MacDataAccessError) -> [MacReminder] {
        let timeZone = timeZone
        return try await onEventKitQueue(isChange: false) { eventStore throws(MacDataAccessError) in
            let reminderLists = try Self.lists(named: listRequest.listName, in: eventStore)
            let predicate = listRequest.includesCompleted
                ? eventStore.predicateForReminders(in: reminderLists)
                : eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: listRequest.dueBefore, calendars: reminderLists)
            // The fetch calls back on EventKit's own queue, so waiting here holds only this
            // private queue. Nil means the fetch failed (EventKit gives no reason).
            let fetchFinished = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var fetchedReminders: [EKReminder]?
            eventStore.fetchReminders(matching: predicate) { reminders in
                fetchedReminders = reminders
                fetchFinished.signal()
            }
            fetchFinished.wait()
            guard let fetchedReminders else { throw .failed(detail: "Reminders couldn't be read") }
            // The predicate with completed reminders has no due-date range of its own.
            let remindersInRange = fetchedReminders.filter { reminder in
                guard let dueBefore = listRequest.dueBefore else { return true }
                guard let dueDate = reminder.dueDateComponents.flatMap({ Self.date(from: $0, timeZone: timeZone) }) else { return false }
                return dueDate < dueBefore
            }
            // Open ones first, then soonest due (undated last), then by title, so a capped
            // list keeps the most pressing.
            let sortedReminders = remindersInRange.map { Self.macReminder(from: $0, timeZone: timeZone) }.sorted { firstReminder, secondReminder in
                if firstReminder.isCompleted != secondReminder.isCompleted { return !firstReminder.isCompleted }
                let firstDueDate = firstReminder.due.flatMap { Self.date(of: $0, timeZone: timeZone) } ?? .distantFuture
                let secondDueDate = secondReminder.due.flatMap { Self.date(of: $0, timeZone: timeZone) } ?? .distantFuture
                if firstDueDate != secondDueDate { return firstDueDate < secondDueDate }
                return firstReminder.title.localizedStandardCompare(secondReminder.title) == .orderedAscending
            }
            return Array(sortedReminders.prefix(listRequest.maximumReminderCount))
        }
    }

    public func createReminder(_ creationRequest: ReminderCreationRequest) async throws(MacDataAccessError) -> MacReminder {
        let timeZone = timeZone
        return try await onEventKitQueue(isChange: true) { eventStore throws(MacDataAccessError) in
            let reminder = EKReminder(eventStore: eventStore)
            reminder.title = creationRequest.title
            reminder.notes = creationRequest.notes
            if let listName = creationRequest.listName {
                reminder.calendar = try Self.lists(named: listName, in: eventStore).first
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
                // A day without a time: due that day.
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
    }

    public func completeReminder(identifier: String) async throws(MacDataAccessError) -> MacReminder {
        let timeZone = timeZone
        return try await onEventKitQueue(isChange: true) { eventStore throws(MacDataAccessError) in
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
    }

    // Full access only: write-only access can't list, and anything else was never granted.
    private func onEventKitQueue<Value: Sendable>(isChange: Bool, _ work: @escaping @Sendable (EKEventStore) throws(MacDataAccessError) -> Value) async throws(MacDataAccessError) -> Value {
        let callResult = await MacToolBlockingCall.value(on: eventKitQueue, waitingAtMost: MacToolBlockingCall.maximumFrameworkCallWait) { () -> Result<Value, MacDataAccessError> in
            guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
                self.eventStore = nil
                return .failure(.accessNotGranted(.reminders))
            }
            let eventStore = self.eventStore ?? EKEventStore()
            self.eventStore = eventStore
            return Result { () throws(MacDataAccessError) in try work(eventStore) }
        }
        guard let callResult else { throw .didNotAnswerInTime(.reminders, isChange: isChange) }
        return try callResult.get()
    }

    // Every list when nil; otherwise the lists with that title, ignoring case.
    private static func lists(named listName: String?, in eventStore: EKEventStore) throws(MacDataAccessError) -> [EKCalendar] {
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

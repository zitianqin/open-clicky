import EventKit
import Foundation
import os

// Where calendar events come from: EventKit in the app and in the Mac apps helper,
// a fake in tests. Synchronous and blocking, so `CalendarAgendaReader` calls it on its own
// queue, never on Swift's cooperative pool or the main actor.
public protocol CalendarEventSource: Sendable {
    // Every event overlapping [start, end) in every calendar. Never asks for access: it
    // throws `accessNotGranted` unless access is already full (D5: prompts only ever come
    // from the user's click in Settings).
    func events(from start: Date, to end: Date) throws(CalendarEventFetchFailure) -> [CalendarEvent]
}

public enum CalendarEventFetchFailure: Error, Hashable, Sendable {
    case accessNotGranted(CalendarAccessStatus)
}

// What one agenda read gave.
public enum CalendarAgendaReadOutcome: Hashable, Sendable {
    case read(CalendarAgenda)
    case accessNotGranted(CalendarAccessStatus)
    // The fetch didn't finish within the caller's wait; it runs on and is dropped.
    case timedOut
    // An earlier fetch is still running (stuck past its caller's wait), so no second one
    // was started: one blocked EventKit call is enough to hold, and the next read starts
    // once it ends.
    case earlierReadStillRunning
}

// Reads the user's next calendar events within a time budget, so a chat turn never waits
// on EventKit. Chat uses `chatAgenda(at:timeZone:)`; the Mac apps tools use the general
// `agenda(from:…)` (internal: `MacToolbox` is in this package) with their own window and count.
public actor CalendarAgendaReader {
    // D10: the next few items are what "what's my next meeting" needs, at about 20 tokens
    // each, so 8 cost about 150 tokens a turn.
    public static let maximumChatAgendaEventCount = 8
    // D10: a day ahead covers "today", "this afternoon" and "tomorrow morning".
    public static let chatAgendaLookahead: Duration = .seconds(24 * 60 * 60)
    // Spike R8 measured 6–31 ms for the first 24-hour fetch and 1–3 ms after. The read
    // starts with the screenshots (19–72 ms, R9), so this wait, three times the slowest
    // fetch, adds nothing to a normal turn and at most this much to a slow one.
    public static let maximumChatAgendaWait: Duration = .milliseconds(100)

    private static let logger = Logger(subsystem: "com.openclicky", category: "CalendarAgendaReader")

    private let eventSource: any CalendarEventSource
    // Serial: at most one fetch runs (`fetchInProgress`), and a blocked one holds only
    // this queue's thread.
    private let fetchQueue = DispatchQueue(label: "OpenClicky calendar agenda fetch", qos: .userInitiated)
    private var fetchInProgress: Task<Result<[CalendarEvent], CalendarEventFetchFailure>, Never>?

    public init(eventSource: any CalendarEventSource) {
        self.eventSource = eventSource
    }

    // The chat's agenda (D10): the next `maximumChatAgendaEventCount` events in the next
    // `chatAgendaLookahead`, waiting at most `maximumChatAgendaWait`.
    public func chatAgenda(at now: Date, timeZone: TimeZone) async -> CalendarAgendaReadOutcome {
        await agenda(
            from: now,
            lookingAhead: Self.chatAgendaLookahead,
            timeZone: timeZone,
            maximumEventCount: Self.maximumChatAgendaEventCount,
            waitingAtMost: Self.maximumChatAgendaWait
        )
    }

    func agenda(from windowStart: Date, lookingAhead lookahead: Duration, timeZone: TimeZone, maximumEventCount: Int, waitingAtMost maximumWait: Duration) async -> CalendarAgendaReadOutcome {
        guard fetchInProgress == nil else {
            Self.logger.notice("Calendar agenda left out: an earlier fetch is still running")
            return .earlierReadStillRunning
        }
        let windowEnd = windowStart.addingTimeInterval(TimeInterval(lookahead.components.seconds))
        let fetch = startFetch(from: windowStart, to: windowEnd)
        guard let fetchResult = await TaskDeadline.value(of: fetch, waitingAtMost: maximumWait) else {
            Self.logger.notice("Calendar agenda left out: the fetch took longer than \(String(describing: maximumWait), privacy: .public)")
            return .timedOut
        }
        switch fetchResult {
        case .success(let fetchedEvents):
            return .read(CalendarAgenda(events: fetchedEvents, windowStart: windowStart, windowEnd: windowEnd, timeZone: timeZone, maximumEventCount: maximumEventCount))
        case .failure(.accessNotGranted(let accessStatus)):
            Self.logger.notice("Calendar agenda left out: access is \(String(describing: accessStatus), privacy: .public)")
            return .accessNotGranted(accessStatus)
        }
    }

    private func startFetch(from windowStart: Date, to windowEnd: Date) -> Task<Result<[CalendarEvent], CalendarEventFetchFailure>, Never> {
        let eventSource = self.eventSource
        let fetchQueue = self.fetchQueue
        // Isolated to this actor, so it waits on the queue without holding a thread.
        let fetch = Task { () -> Result<[CalendarEvent], CalendarEventFetchFailure> in
            let fetchResult = await withCheckedContinuation { (continuation: CheckedContinuation<Result<[CalendarEvent], CalendarEventFetchFailure>, Never>) in
                fetchQueue.async {
                    continuation.resume(returning: Result { () throws(CalendarEventFetchFailure) in try eventSource.events(from: windowStart, to: windowEnd) })
                }
            }
            self.fetchFinished()
            return fetchResult
        }
        fetchInProgress = fetch
        return fetch
    }

    private func fetchFinished() {
        fetchInProgress = nil
    }
}

// Calendar access through EventKit: the status, read fresh every time (a revoke in System
// Settings shows at the next read), and the one request, made only from the user's click.
public enum EventKitCalendarAccess {
    private static let logger = Logger(subsystem: "com.openclicky", category: "EventKitCalendarAccess")

    public static func currentStatus() -> CalendarAccessStatus {
        calendarAccessStatus(from: EKEventStore.authorizationStatus(for: .event))
    }

    // Shows the system's prompt the first time; afterwards answers at once with the
    // user's earlier choice. Call only from a click in Settings (D5). Returns the status
    // afterwards; a request that fails is logged and the status read again, never assumed.
    @MainActor
    public static func requestFullAccessFromUserClick() async -> CalendarAccessStatus {
        do {
            let isGranted = try await EKEventStore().requestFullAccessToEvents()
            logger.notice("Calendar full access request answered: \(isGranted ? "granted" : "not granted", privacy: .public)")
        } catch {
            logger.error("Calendar full access request failed: \(String(describing: error), privacy: .public)")
        }
        return currentStatus()
    }

    static func calendarAccessStatus(from authorizationStatus: EKAuthorizationStatus) -> CalendarAccessStatus {
        switch authorizationStatus {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .writeOnly: return .writeOnly
        case .fullAccess: return .fullAccess
        @unknown default:
            // A status this version doesn't know reads as denied: fail closed.
            logger.error("Unknown calendar authorization status \(authorizationStatus.rawValue, privacy: .public), treated as denied")
            return .denied
        }
    }
}

// The real event source. The store is made on the first fetch with full access, so it is
// never one made before access was granted (such a store can keep seeing no calendars).
// The lock covers making it and fetching, since an `EKEventStore` isn't documented as
// safe to use from several threads at once. Each user (the chat's reader, the meeting
// heads-up scheduler, the Mac apps helper) makes its own instance, so one stuck fetch holds
// only its own lock.
public final class EventKitCalendarEventSource: CalendarEventSource, @unchecked Sendable {
    private let eventStoreLock = NSLock()
    private var eventStore: EKEventStore?

    public init() {}

    public func events(from start: Date, to end: Date) throws(CalendarEventFetchFailure) -> [CalendarEvent] {
        try eventKitEvents(from: start, to: end).map { eventKitEvent in
            CalendarEvent(
                title: eventKitEvent.title,
                startDate: eventKitEvent.startDate,
                endDate: eventKitEvent.endDate,
                isAllDay: eventKitEvent.isAllDay,
                location: eventKitEvent.location,
                isCancelled: eventKitEvent.status == .canceled,
                isDeclinedByUser: Self.isDeclinedByCurrentUser(eventKitEvent)
            )
        }
    }

    // Every event overlapping `fetchWindow` as the meeting heads-up planner reads it
    // (`MeetingHeadsUpPlanner.fetchWindow(at:)`). Blocking, and never asks for access, like
    // `events(from:to:)`: call it off the main actor. The planner, not this, decides which
    // qualify, so every event is passed on with the fields its rules read.
    public func upcomingMeetingCandidates(in fetchWindow: DateInterval) throws(CalendarEventFetchFailure) -> [UpcomingMeetingCandidate] {
        try eventKitEvents(from: fetchWindow.start, to: fetchWindow.end).map { eventKitEvent in
            UpcomingMeetingCandidate(
                // The external identifier is the same for one invitation seen through two
                // accounts; an event that has none (or an empty one) falls back to this
                // Mac's own identifier.
                eventIdentifier: eventKitEvent.calendarItemExternalIdentifier.flatMap { $0.isEmpty ? nil : $0 }
                    ?? eventKitEvent.calendarItemIdentifier,
                title: eventKitEvent.title,
                startDate: eventKitEvent.startDate,
                endDate: eventKitEvent.endDate,
                isAllDay: eventKitEvent.isAllDay,
                location: eventKitEvent.location,
                // The organiser counts too: a server may list a colleague's 1:1 invite with
                // only the user in `attendees` and the colleague as `organizer`.
                hasOtherAttendees: (eventKitEvent.attendees?.contains { !$0.isCurrentUser } ?? false)
                    || (eventKitEvent.organizer.map { !$0.isCurrentUser } ?? false),
                isUserTakingPart: (eventKitEvent.attendees?.contains { $0.isCurrentUser } ?? false)
                    || (eventKitEvent.organizer?.isCurrentUser ?? false),
                isFree: eventKitEvent.availability == .free,
                isCancelled: eventKitEvent.status == .canceled,
                isDeclinedByUser: Self.isDeclinedByCurrentUser(eventKitEvent)
            )
        }
    }

    // The attendee EventKit marks as this Mac's user; an event they're not invited to (their
    // own, with no attendees) has none and isn't declined.
    private static func isDeclinedByCurrentUser(_ eventKitEvent: EKEvent) -> Bool {
        eventKitEvent.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false
    }

    private func eventKitEvents(from start: Date, to end: Date) throws(CalendarEventFetchFailure) -> [EKEvent] {
        // Checked before every fetch, so a revoke stops the next read.
        let accessStatus = EventKitCalendarAccess.currentStatus()
        eventStoreLock.lock()
        defer { eventStoreLock.unlock() }
        guard accessStatus == .fullAccess else {
            // A store kept across a revoke may keep stale state; the next fetch with
            // access builds a fresh one.
            eventStore = nil
            throw .accessNotGranted(accessStatus)
        }
        let eventStore = self.eventStore ?? EKEventStore()
        self.eventStore = eventStore
        // Nil calendars means every calendar EventKit lists.
        let eventsPredicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
        return eventStore.events(matching: eventsPredicate)
    }
}

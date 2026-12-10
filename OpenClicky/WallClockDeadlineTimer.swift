//
//  WallClockDeadlineTimer.swift
//  OpenClicky
//
//  One timer that fires at a wall-clock date, for the schedulers that plan
//  against the calendar (`RoutineScheduler`, `MeetingHeadsUpScheduler`).
//

import Foundation

/// A `DispatchSourceTimer` on the main queue with a wall-clock deadline:
/// `.now()` deadlines run on a clock that stops while the Mac sleeps, so a
/// timer armed for 8:00 would fire late by every sleep. Arm it to each plan's
/// next deadline; it starts disarmed. The owner keeps it for its lifetime;
/// it is cancelled when released.
@MainActor
final class WallClockDeadlineTimer {
    private let deadlineTimer = DispatchSource.makeTimerSource(queue: .main)

    /// `deadlineReached` runs on the main actor each time the armed date is reached.
    init(deadlineReached: @escaping @MainActor () -> Void) {
        deadlineTimer.setEventHandler {
            MainActor.assumeIsolated {
                deadlineReached()
            }
        }
        deadlineTimer.schedule(wallDeadline: .distantFuture)
        deadlineTimer.activate()
    }

    deinit {
        deadlineTimer.cancel()
    }

    /// Fires once at `deadline` (at once if it has passed), replacing any earlier arming.
    func arm(at deadline: Date) {
        deadlineTimer.schedule(wallDeadline: Self.wallTime(of: deadline))
    }

    func disarm() {
        deadlineTimer.schedule(wallDeadline: .distantFuture)
    }

    /// A `Date` as a wall-clock deadline: seconds since 1970 as a `timespec`,
    /// which `DispatchWallTime` reads as wall time.
    private static func wallTime(of deadline: Date) -> DispatchWallTime {
        let secondsSince1970 = deadline.timeIntervalSince1970
        let wholeSeconds = secondsSince1970.rounded(.down)
        let nanoseconds = (secondsSince1970 - wholeSeconds) * 1_000_000_000
        return DispatchWallTime(timespec: timespec(tv_sec: Int(wholeSeconds), tv_nsec: Int(nanoseconds)))
    }
}

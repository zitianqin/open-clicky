//
//  SchedulerSupport.swift
//  OpenClicky
//
//  What the schedulers that plan against the calendar (`RoutineScheduler`,
//  `MeetingHeadsUpScheduler`) share: one timer that fires at a wall-clock
//  date, the system notifications they listen to, and running their
//  effects one list after another.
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

/// Notification observers kept for the owner's lifetime and removed when it
/// is released. Each is delivered on the main queue whatever thread posts it
/// (the clock, time-zone and EventKit notifications don't document theirs),
/// so the handler runs on the main actor.
@MainActor
final class NotificationObservations {
    private var observers: [(center: NotificationCenter, observer: NSObjectProtocol)] = []

    deinit {
        for (notificationCenter, observer) in observers {
            notificationCenter.removeObserver(observer)
        }
    }

    /// Any object's `notificationName` on `notificationCenter`.
    func observe(_ notificationName: Notification.Name, on notificationCenter: NotificationCenter, handler: @escaping @MainActor () -> Void) {
        let observer = notificationCenter.addObserver(forName: notificationName, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                handler()
            }
        }
        observers.append((notificationCenter, observer))
    }
}

/// Carries out a scheduler's effects one list after another, each effect in
/// order, so a sleep is noted before the plan after it and an older plan's
/// timer is never armed after a newer one's. A list handed over while one
/// runs (a plan's own follow-up effects included) waits for it.
@MainActor
final class SerialEffectChain<Effect: Sendable> {
    private var latestEffectsTask: Task<Void, Never>?

    /// `carryOutEffect` runs once per effect; capture the owner weakly.
    func carryOut(_ effects: [Effect], with carryOutEffect: @escaping @MainActor (Effect) async -> Void) {
        guard !effects.isEmpty else { return }
        let previousEffectsTask = latestEffectsTask
        latestEffectsTask = Task {
            await previousEffectsTask?.value
            for effect in effects {
                await carryOutEffect(effect)
            }
        }
    }
}

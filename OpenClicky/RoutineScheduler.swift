//
//  RoutineScheduler.swift
//  OpenClicky
//
//  Fires routines while OpenClicky is open and the Mac is awake. It owns
//  only what the package can't: the one wall-clock timer, the network path
//  monitor and the system notifications. What each of them means
//  (`RoutineSchedulerState`) and which runs start (`RoutineRunPlanner`,
//  through `JobCenter.runDueRoutines`) are OpenClickyCore's.
//

import AppKit
import Combine
import Foundation
import Network
import OpenClickyCore
import os

/// Created once by `CompanionManager`, started before `JobsModel`, so it
/// hears the routines being loaded. Nothing polls:
/// - one `DispatchSourceTimer` on a wall-clock deadline, re-armed to the
///   plan's `nextDeadline` after every plan (or set never to fire). Wall
///   time, because a `.now()` deadline runs on a clock that stops while the
///   Mac sleeps, so a daily 8:00 would drift by every sleep;
/// - one `NWPathMonitor`: a due run waits for a satisfied path;
/// - `NSWorkspace` `willSleep` and `didWake` (no run starts in between; the
///   wake is reported to `JobCenter.noteSystemSlept` before planning),
///   `NSSystemClockDidChange` and `NSSystemTimeZoneDidChange`;
/// - `JobsModel.routineSchedulerEvents`: routines changed, jobs available,
///   a run finished, routines turned off (then nothing plans or arms again
///   until the next launch).
///
/// Routines run as Claude Code jobs whatever agent the chat uses, with
/// Claude Code's saved model, like new jobs from chat. Whether jobs can run
/// at all is the center's to decide (`runDueRoutines` plans nothing while
/// they can't, and jobs becoming available plans again).
@MainActor
final class RoutineScheduler {
    private let jobsModel: JobsModel
    /// Claude Code's saved model, read at each plan: the one new jobs use.
    private let modelIdentifierForNewJobs: () -> String

    private var schedulerState = RoutineSchedulerState()
    private let deadlineTimer: DispatchSourceTimer
    private let networkPathMonitor = NWPathMonitor()
    /// Path updates arrive here, then hop to the main actor.
    private let networkPathMonitorQueue = DispatchQueue(label: "com.openclicky.OpenClicky.RoutineScheduler.networkPath")
    private var notificationObservers: [(center: NotificationCenter, observer: NSObjectProtocol)] = []
    private var schedulerEventsCancellable: AnyCancellable?
    private var networkAvailabilityConsumptionTask: Task<Void, Never>?
    /// The effects of every event, carried out one list after another: a
    /// sleep must be noted before the plan that follows reads the failure
    /// streak, and an older plan's timer must not be armed after a newer one's.
    private var latestEffectsTask: Task<Void, Never>?
    private var hasStarted = false

    private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "RoutineScheduler")

    init(jobsModel: JobsModel, modelIdentifierForNewJobs: @escaping () -> String) {
        self.jobsModel = jobsModel
        self.modelIdentifierForNewJobs = modelIdentifierForNewJobs
        deadlineTimer = DispatchSource.makeTimerSource(queue: .main)
    }

    /// Starts listening; the first plan comes with the routines being
    /// loaded and the network's first update.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        deadlineTimer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handle(.deadlineReached)
            }
        }
        // Armed only by a plan; until then it never fires.
        deadlineTimer.schedule(wallDeadline: .distantFuture)
        deadlineTimer.activate()

        schedulerEventsCancellable = jobsModel.routineSchedulerEvents
            .sink { [weak self] schedulerEvent in
                self?.handle(schedulerEvent)
            }

        let (networkAvailabilityChanges, networkAvailabilityChangesContinuation) = AsyncStream.makeStream(of: Bool.self)
        networkPathMonitor.pathUpdateHandler = Self.makePathUpdateHandler(yieldingInto: networkAvailabilityChangesContinuation)
        networkAvailabilityConsumptionTask = Task { [weak self] in
            for await isNetworkAvailable in networkAvailabilityChanges {
                self?.handle(.networkAvailabilityChanged(isAvailable: isNetworkAvailable))
            }
        }
        networkPathMonitor.start(queue: networkPathMonitorQueue)

        let workspaceNotificationCenter = NSWorkspace.shared.notificationCenter
        observe(NSWorkspace.willSleepNotification, on: workspaceNotificationCenter) { .systemWillSleep(at: Date()) }
        observe(NSWorkspace.didWakeNotification, on: workspaceNotificationCenter) { .systemDidWake(at: Date()) }
        observe(.NSSystemClockDidChange, on: .default) { .clockOrTimeZoneChanged }
        observe(.NSSystemTimeZoneDidChange, on: .default) { .clockOrTimeZoneChanged }
    }

    /// The monitor calls this on its own queue, so it's made outside the main
    /// actor; the stream hands each update to the main actor in order.
    private nonisolated static func makePathUpdateHandler(
        yieldingInto networkAvailabilityChangesContinuation: AsyncStream<Bool>.Continuation
    ) -> @Sendable (NWPath) -> Void {
        { networkPath in
            networkAvailabilityChangesContinuation.yield(networkPath.status == .satisfied)
        }
    }

    /// Delivered on the main queue whatever thread posts it (the clock and
    /// time-zone notifications don't document theirs), so the handler can
    /// say it's on the main actor. The event is made when the notification
    /// arrives, so a sleep or wake carries that moment.
    private func observe(_ notificationName: Notification.Name, on notificationCenter: NotificationCenter, makeEvent: @escaping @MainActor () -> RoutineSchedulerState.Event) {
        let observer = notificationCenter.addObserver(forName: notificationName, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                Self.logger.notice("\(notificationName.rawValue, privacy: .public)")
                self?.handle(makeEvent())
            }
        }
        notificationObservers.append((notificationCenter, observer))
    }

    deinit {
        for (notificationCenter, observer) in notificationObservers {
            notificationCenter.removeObserver(observer)
        }
        networkPathMonitor.cancel()
        networkAvailabilityConsumptionTask?.cancel()
        deadlineTimer.cancel()
    }

    // MARK: - Events and effects

    private func handle(_ schedulerEvent: RoutineSchedulerState.Event) {
        carryOut(schedulerState.handle(schedulerEvent))
    }

    private func carryOut(_ effects: [RoutineSchedulerState.Effect]) {
        guard !effects.isEmpty else { return }
        let previousEffectsTask = latestEffectsTask
        latestEffectsTask = Task { [weak self] in
            await previousEffectsTask?.value
            for effect in effects {
                await self?.carryOut(effect)
            }
        }
    }

    private func carryOut(_ effect: RoutineSchedulerState.Effect) async {
        switch effect {
        case .noteSystemSlept(let sleepStart, let sleepEnd):
            await jobsModel.noteSystemSlept(from: sleepStart, to: sleepEnd)
        case .plan:
            // The skills first (a folder scan, skipped when no routine is on
            // and so nothing could start), then the conditions, read now
            // rather than when the event came: a sleep queued before this
            // point keeps the plan from starting a run. Known gap (accepted):
            // a sleep arriving during the few actor hops between this read
            // and the start can't stop it; if that run is working when the
            // Mac wakes, `noteSystemSlept` marks it as spanning the sleep.
            // `autoupdatingCurrent` follows a time-zone change without a
            // relaunch.
            let skillsForNewRuns = jobsModel.isAnyRoutineEnabled ? await jobsModel.enabledSkillsForNewRuns() : []
            let conditions = schedulerState.conditions
            let plan = await jobsModel.runDueRoutines(
                at: Date(),
                calendar: Calendar.autoupdatingCurrent,
                conditions: conditions,
                modelIdentifier: modelIdentifierForNewJobs(),
                skillsForNewRuns: skillsForNewRuns
            )
            logPlan(plan, conditions: conditions)
            // Queued behind this list (`carryOut` chains every list), so the
            // plan's own arm or disarm and any further pass come after it.
            carryOut(schedulerState.planFinished(plan))
        case .armTimer(let deadline):
            deadlineTimer.schedule(wallDeadline: Self.wallTime(of: deadline))
        case .disarmTimer:
            deadlineTimer.schedule(wallDeadline: .distantFuture)
        }
    }

    private func logPlan(_ plan: RoutineRunPlan, conditions: RoutineRunConditions) {
        let actedOnDecisions = plan.decisions.filter { $0.action != .none }
        for decision in actedOnDecisions {
            Self.logger.notice("Routine \(decision.routineID.shortID.rawValue, privacy: .public): \(String(describing: decision.action), privacy: .public)")
        }
        let nextDeadlineDescription = plan.nextDeadline.map { String(describing: $0) } ?? "none"
        Self.logger.notice("Planned \(plan.decisions.count, privacy: .public) routines (awake \(conditions.isSystemAwake, privacy: .public), online \(conditions.isNetworkAvailable, privacy: .public)); next deadline \(nextDeadlineDescription, privacy: .public)")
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

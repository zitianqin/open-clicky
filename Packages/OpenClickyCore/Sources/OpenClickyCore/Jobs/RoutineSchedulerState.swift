import Foundation

// What the app's routine scheduler does about each thing it hears, without its timer,
// path monitor or notifications, so the rules are a table test. The app (`RoutineScheduler`)
// turns workspace notifications, path updates, the center's events and its one timer into
// `Event`s, hands each to `handle`, and carries out the `Effect`s it gets back, in order,
// one list after another (a `noteSystemSlept` must be saved before the plan after it reads
// the failure streak).
//
// - One plan at a time: a plan asked for while one runs is coalesced into one more pass
//   after it, made with the conditions as they are then.
// - Waking notes the sleep (`JobCenter.noteSystemSlept`) before planning, so a run whose
//   brief the sleep broke counts as interrupted, not failed.
// - Routines turned off (routines.json unreadable or unsaved) disarm the timer and nothing
//   plans again until the next launch: a failed save left `consumedThrough` unspent, so
//   planning on would arm the same past deadline and fire in a loop. Sleeps are still
//   noted, since they are about the runs' job records, not routines.json.
// - The network starts unknown and counts as unavailable until the path monitor's first
//   update (it sends one at once), so nothing starts on a guess.
public struct RoutineSchedulerState: Hashable, Sendable {
    public enum Event: Hashable, Sendable {
        // `NSWorkspace.willSleepNotification`: no run starts until the wake.
        case systemWillSleep(at: Date)
        // `NSWorkspace.didWakeNotification`.
        case systemDidWake(at: Date)
        // The path monitor's update: satisfied or not.
        case networkAvailabilityChanged(isAvailable: Bool)
        // The wall clock was set or the time zone changed: every occurrence may have moved
        // relative to the armed deadline.
        case clockOrTimeZoneChanged
        // The routines were loaded, created, edited, turned on, paused or deleted, jobs
        // became available or not, or a routine's run finished (which can pause the
        // routine, or end the overlap that skipped its occurrences).
        case routinesOrRunsChanged
        // routines.json couldn't be read or saved (`RoutineStoreChange.routinesTurnedOff`).
        case routinesTurnedOff
        // The one timer reached the plan's `nextDeadline`.
        case deadlineReached
    }

    public enum Effect: Hashable, Sendable {
        // Call `JobCenter.noteSystemSlept(from:to:)`.
        case noteSystemSlept(from: Date, to: Date)
        // Call `JobCenter.runDueRoutines` with `conditions` as they are when it is
        // called (not when the effect was made: a sleep may have come in between, and
        // no run may start after it), then `planFinished`.
        case plan
        // Set the one wall-clock timer to fire at this date.
        case armTimer(at: Date)
        // Set the timer to never fire.
        case disarmTimer
    }

    public private(set) var conditions = RoutineRunConditions(isSystemAwake: true, isNetworkAvailable: false)
    public private(set) var areRoutinesOff = false
    // When the current sleep began; nil while awake. The first `willSleep` of a sleep
    // wins, should two arrive before a wake.
    private var systemSleepStartedAt: Date?
    private var isPlanInFlight = false
    private var isAnotherPlanWanted = false

    public init() {}

    public mutating func handle(_ event: Event) -> [Effect] {
        switch event {
        case .systemWillSleep(let sleepStart):
            conditions.isSystemAwake = false
            if systemSleepStartedAt == nil {
                systemSleepStartedAt = sleepStart
            }
            // Nothing to plan: whatever is due now waits for the wake, and a deadline
            // firing in a dark wake plans with the system asleep, which starts nothing.
            return []
        case .systemDidWake(let wakeDate):
            conditions.isSystemAwake = true
            var effects: [Effect] = []
            if let sleepStart = systemSleepStartedAt {
                systemSleepStartedAt = nil
                effects.append(.noteSystemSlept(from: sleepStart, to: wakeDate))
            }
            return effects + requestPlan()
        case .networkAvailabilityChanged(let isNetworkAvailable):
            guard isNetworkAvailable != conditions.isNetworkAvailable else { return [] }
            conditions.isNetworkAvailable = isNetworkAvailable
            // Going offline starts nothing and stops nothing; a run due meanwhile waits
            // when its deadline or another change plans.
            return isNetworkAvailable ? requestPlan() : []
        case .routinesTurnedOff:
            areRoutinesOff = true
            isAnotherPlanWanted = false
            return [.disarmTimer]
        case .clockOrTimeZoneChanged, .routinesOrRunsChanged, .deadlineReached:
            return requestPlan()
        }
    }

    // A plan `handle` asked for came back: arm its deadline (or nothing), then plan once
    // more if something changed meanwhile. A plan finishing after routines went off arms
    // nothing.
    public mutating func planFinished(_ plan: RoutineRunPlan) -> [Effect] {
        isPlanInFlight = false
        guard !areRoutinesOff else { return [.disarmTimer] }
        var effects: [Effect] = [plan.nextDeadline.map(Effect.armTimer(at:)) ?? .disarmTimer]
        if isAnotherPlanWanted {
            isAnotherPlanWanted = false
            effects += requestPlan()
        }
        return effects
    }

    private mutating func requestPlan() -> [Effect] {
        guard !areRoutinesOff else { return [] }
        guard !isPlanInFlight else {
            isAnotherPlanWanted = true
            return []
        }
        isPlanInFlight = true
        return [.plan]
    }
}

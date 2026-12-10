import Foundation
import Testing
@testable import OpenClickyCore

// Given the scheduler's events in order, what it plans with, notes and arms.
struct RoutineSchedulerStateTests {
    private let sleepStart = Date(timeIntervalSince1970: 1_800_000_000)
    private var wakeDate: Date { sleepStart.addingTimeInterval(3_600) }
    private var deadline: Date { sleepStart.addingTimeInterval(7_200) }

    private let onlineAndAwake = RoutineRunConditions(isSystemAwake: true, isNetworkAvailable: true)

    private func onlineState() -> RoutineSchedulerState {
        var schedulerState = RoutineSchedulerState()
        _ = schedulerState.handle(.networkAvailabilityChanged(isAvailable: true))
        _ = schedulerState.planFinished(RoutineRunPlan(decisions: [], nextDeadline: nil))
        return schedulerState
    }

    @Test func theNetworkCountsAsUnavailableUntilThePathMonitorSaysSo() {
        var schedulerState = RoutineSchedulerState()
        #expect(schedulerState.handle(.routinesOrRunsChanged) == [.plan(RoutineRunConditions(isSystemAwake: true, isNetworkAvailable: false))])
        _ = schedulerState.planFinished(RoutineRunPlan(decisions: [], nextDeadline: nil))
        #expect(schedulerState.handle(.networkAvailabilityChanged(isAvailable: true)) == [.plan(onlineAndAwake)])
    }

    @Test func onlyComingOnlinePlans() {
        var schedulerState = onlineState()
        #expect(schedulerState.handle(.networkAvailabilityChanged(isAvailable: true)).isEmpty)
        #expect(schedulerState.handle(.networkAvailabilityChanged(isAvailable: false)).isEmpty)
        #expect(schedulerState.conditions.isNetworkAvailable == false)
        #expect(schedulerState.handle(.networkAvailabilityChanged(isAvailable: true)) == [.plan(onlineAndAwake)])
    }

    // No run starts between willSleep and didWake; the wake notes the whole sleep before
    // planning, so the plan reads a failure streak that knows about it.
    @Test func wakingNotesTheSleepThenPlans() {
        var schedulerState = onlineState()
        #expect(schedulerState.handle(.systemWillSleep(at: sleepStart)).isEmpty)
        // A second willSleep before the wake keeps the first start.
        #expect(schedulerState.handle(.systemWillSleep(at: sleepStart.addingTimeInterval(60))).isEmpty)
        // A deadline firing in a dark wake plans with the system asleep, which starts nothing.
        #expect(schedulerState.handle(.deadlineReached) == [.plan(RoutineRunConditions(isSystemAwake: false, isNetworkAvailable: true))])
        _ = schedulerState.planFinished(RoutineRunPlan(decisions: [], nextDeadline: deadline))

        #expect(schedulerState.handle(.systemDidWake(at: wakeDate)) == [
            .noteSystemSlept(from: sleepStart, to: wakeDate),
            .plan(onlineAndAwake),
        ])
        _ = schedulerState.planFinished(RoutineRunPlan(decisions: [], nextDeadline: nil))
        // A wake without a sleep before it (missed notification) only plans.
        #expect(schedulerState.handle(.systemDidWake(at: wakeDate)) == [.plan(onlineAndAwake)])
    }

    @Test func plansAskedForWhileOneRunsBecomeOneMorePass() {
        var schedulerState = onlineState()
        #expect(schedulerState.handle(.routinesOrRunsChanged) == [.plan(onlineAndAwake)])
        #expect(schedulerState.handle(.clockOrTimeZoneChanged).isEmpty)
        #expect(schedulerState.handle(.deadlineReached).isEmpty)
        #expect(schedulerState.handle(.networkAvailabilityChanged(isAvailable: false)).isEmpty)

        // The extra pass uses the conditions as they are now.
        #expect(schedulerState.planFinished(RoutineRunPlan(decisions: [], nextDeadline: deadline)) == [
            .armTimer(at: deadline),
            .plan(RoutineRunConditions(isSystemAwake: true, isNetworkAvailable: false)),
        ])
        #expect(schedulerState.planFinished(RoutineRunPlan(decisions: [], nextDeadline: nil)) == [.disarmTimer])
    }

    // A failed save left `consumedThrough` unspent: planning on would re-arm a past
    // deadline in a loop, so nothing plans or arms again. Sleeps are still noted (they
    // are about the runs' job records).
    @Test func routinesTurnedOffNeverPlanOrArmAgain() {
        var schedulerState = onlineState()
        #expect(schedulerState.handle(.routinesOrRunsChanged) == [.plan(onlineAndAwake)])
        #expect(schedulerState.handle(.routinesTurnedOff) == [.disarmTimer])
        // The plan that was running when they went off arms nothing.
        #expect(schedulerState.planFinished(RoutineRunPlan(decisions: [], nextDeadline: deadline)) == [.disarmTimer])

        #expect(schedulerState.handle(.routinesOrRunsChanged).isEmpty)
        #expect(schedulerState.handle(.deadlineReached).isEmpty)
        #expect(schedulerState.handle(.clockOrTimeZoneChanged).isEmpty)
        #expect(schedulerState.handle(.networkAvailabilityChanged(isAvailable: false)).isEmpty)
        #expect(schedulerState.handle(.networkAvailabilityChanged(isAvailable: true)).isEmpty)
        #expect(schedulerState.handle(.systemWillSleep(at: sleepStart)).isEmpty)
        #expect(schedulerState.handle(.systemDidWake(at: wakeDate)) == [.noteSystemSlept(from: sleepStart, to: wakeDate)])
    }
}

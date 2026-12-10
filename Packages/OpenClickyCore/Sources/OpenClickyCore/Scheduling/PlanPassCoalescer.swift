import Foundation

// One plan at a time, for a scheduler whose plans are asynchronous (`RoutineSchedulerState`,
// and the meeting heads-up scheduler after it): a plan asked for while one runs isn't
// started beside it but remembered, and however many such asks come in, they become one
// more pass after the running plan finishes, made with the conditions as they are then.
// Two plans running at once could arm their deadlines out of order or start the same
// work twice.
struct PlanPassCoalescer: Hashable, Sendable {
    private var isPlanInFlight = false
    private var isAnotherPassWanted = false

    // Something changed: true when the caller should start a plan now. False while one is
    // running, which then gets one more pass when it finishes.
    mutating func requestPlan() -> Bool {
        guard !isPlanInFlight else {
            isAnotherPassWanted = true
            return false
        }
        isPlanInFlight = true
        return true
    }

    // The running plan came back: true when the caller should start the one more pass
    // asked for meanwhile (it counts as running from here).
    mutating func planFinished() -> Bool {
        isPlanInFlight = false
        guard isAnotherPassWanted else { return false }
        isAnotherPassWanted = false
        return requestPlan()
    }

    // Forget a pass asked for while a plan runs: the scheduler isn't planning now (stopped,
    // or inactive or asleep until something starts it planning again).
    mutating func dropWantedPass() {
        isAnotherPassWanted = false
    }
}

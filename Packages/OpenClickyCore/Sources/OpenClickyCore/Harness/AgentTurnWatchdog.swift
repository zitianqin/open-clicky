import Foundation

// The limits every harness runs its agent session under.
enum AgentHarnessLimits {
    // Every turn's screenshots stay in the session's context, so cost and latency grow
    // with each turn. Ten turns keeps a typical back-and-forth in one session while
    // bounding that growth.
    static let maximumTurnsPerSession = 10
    // How many recent exchanges a replacement session is told about.
    static let maximumRememberedExchanges = 10
    // Measured first-token latency is under 3s for Claude Code and about 5s for Codex
    // (0.167.0) on a cold turn with a screenshot, and both emit events throughout a
    // turn. 45s of silence means the request is stuck, not slow.
    static let turnInactivityStallTimeout: Duration = .seconds(45)
    // Measured: an interrupt produces the turn's terminal event within milliseconds
    // for both CLIs. Five seconds without one means the process isn't listening any more.
    static let interruptGracePeriod: Duration = .seconds(5)
}

// The two timers that keep a running turn from hanging forever. Owned by a harness
// actor, which passes closures that call back into itself:
// - the stall watchdog sleeps until the turn has been silent for
//   `turnInactivityStallTimeout`, pushing the deadline back whenever output arrived;
// - the interrupt grace timer fires once if an interrupted turn's terminal event
//   hasn't arrived within `interruptGracePeriod`, so the harness can replace a process
//   that ignores interrupts.
struct AgentTurnWatchdog {
    private var lastAgentOutputInstant = ContinuousClock.now
    private var stallWatchdogTask: Task<Void, Never>?
    private var interruptGraceTask: Task<Void, Never>?

    // When the running turn counts as stalled, or nil once that moment has passed.
    var upcomingStallDeadline: ContinuousClock.Instant? {
        let stallDeadline = lastAgentOutputInstant + AgentHarnessLimits.turnInactivityStallTimeout
        return stallDeadline > .now ? stallDeadline : nil
    }

    mutating func recordAgentOutput() {
        lastAgentOutputInstant = .now
    }

    // Starts watching a turn that was just sent. `nextStallDeadline` returns the
    // instant to wake up at, or nil when there is nothing left to watch (the turn
    // ended, or the harness has just declared it stalled).
    mutating func startStallWatchdog(nextStallDeadline: @escaping @Sendable () async -> ContinuousClock.Instant?) {
        recordAgentOutput()
        stallWatchdogTask?.cancel()
        stallWatchdogTask = Task {
            while let stallDeadline = await nextStallDeadline() {
                do {
                    try await Task.sleep(until: stallDeadline, clock: .continuous)
                } catch {
                    // Cancelled: the turn ended.
                    return
                }
            }
        }
    }

    // Calls `onInterruptIgnored` once `interruptGracePeriod` has passed, unless
    // `stop()` runs first (the interrupted turn's terminal event arrived).
    mutating func startInterruptGraceTimer(onInterruptIgnored: @escaping @Sendable () async -> Void) {
        interruptGraceTask?.cancel()
        interruptGraceTask = Task {
            do {
                try await Task.sleep(for: AgentHarnessLimits.interruptGracePeriod)
            } catch {
                // Cancelled: the interrupted turn's terminal event arrived.
                return
            }
            await onInterruptIgnored()
        }
    }

    mutating func stop() {
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        interruptGraceTask?.cancel()
        interruptGraceTask = nil
    }
}

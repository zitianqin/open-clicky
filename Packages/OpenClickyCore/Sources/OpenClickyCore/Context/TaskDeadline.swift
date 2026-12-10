import Foundation
import os

// Waiting for a piece of blocking work that can't be cancelled (a document parse, an
// EventKit fetch) without letting it hold up a chat turn: the turn takes the result if it
// arrives in time and goes on without it otherwise, while the work carries on.
//
// Used by `DocumentTextExtractionCache` and `CalendarAgendaReader`, so both give up the
// same way.
enum TaskDeadline {
    // Whichever comes first: the task's value, the deadline (nil) or the caller's
    // cancellation (nil). Neither of the last two touches the task, which runs on.
    static func value<Value: Sendable>(of task: Task<Value, Never>, waitingAtMost maximumWait: Duration) async -> Value? {
        let firstOutcome = OSAllocatedUnfairLock<CheckedContinuation<Value?, Never>?>(initialState: nil)
        @Sendable func finish(with outcome: Value?) {
            firstOutcome.withLock { continuation in
                continuation?.resume(returning: outcome)
                continuation = nil
            }
        }
        var watchers: [Task<Void, Never>] = []
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
                firstOutcome.withLock { $0 = continuation }
                // A cancellation that came before the continuation was stored found nothing to resume.
                if Task.isCancelled { finish(with: nil) }
                watchers = [
                    Task { finish(with: await task.value) },
                    Task {
                        // Cancelled once the result is in; either way it gives up.
                        try? await Task.sleep(for: maximumWait)
                        finish(with: nil)
                    },
                ]
            }
        } onCancel: {
            finish(with: nil)
        }
        watchers.forEach { $0.cancel() }
        return outcome
    }
}

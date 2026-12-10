import Foundation

// What the companion is doing, as the shelf's pill shows it. The app maps its own
// voice state onto this.
public enum ShelfVoiceActivity: Hashable, Sendable {
    case idle
    case listening
    case thinking
    case speaking
}

// How much of the shelf is on screen.
// - hidden: nothing (a screen without a notch, with nothing to show)
// - collapsed: on a notch screen, the pill hugging the notch; at the screen edge, the
//   job cards alone (there's no notch for a pill to hug)
// - peek: the latest answer and its suggestions, dropped down after a voice answer
// - expanded: the conversation and the job cards
public enum ShelfMode: Hashable, Sendable {
    case hidden
    case collapsed
    case peek
    case expanded
}

// The one status the collapsed pill shows, most pressing first. None means the pill
// is exactly the notch.
public enum ShelfStatusGlyph: Hashable, Sendable {
    case listening
    case thinking
    case speaking
    case jobNeedsYou
    case jobsWorking(count: Int)
}

// What happened, as the shelf hears it. The shelf only ever changes on one of these:
// it has no timers.
public enum ShelfEvent: Hashable, Sendable {
    // The user clicked the collapsed pill.
    case pillClicked
    // The user clicked the peek (not one of its buttons).
    case peekClicked
    // The user asked to see a job's card (the menu panel's Jobs list).
    case jobCardShowRequested
    // Esc, or a click outside the shelf.
    case dismissRequested
    // A push-to-talk or dictation press turned out to be the user talking.
    case shortcutPressConfirmed
    // A message was sent and its answer has started.
    case answerStarted(origin: ConversationEntryOrigin)
    // The latest answer is shown silently in the overlay's caption during a call
    // (`AnswerSpeechRouter`), so a peek would show the same words twice.
    case answerShownSilently
    // New chat, or a switch to another agent, emptied the conversation.
    case conversationCleared
    // The stacked job cards changed (`JobCardPresentation.stackedCards`).
    case jobCardsChanged([JobCardPresentation])
}

// The shelf's state machine. It remembers what the user (or a job needing them)
// opened, and, from the events, whether there is a conversation and any job card,
// so it never shows an empty box: whenever the open mode would have nothing to show
// (New chat, the last card dismissed, an agent switch), it closes, and the next
// answer peeks again rather than reopening an old expansion.
//
// - A click on the pill or the peek expands it. That is the only way it is opened
//   with the keyboard focus (the app makes it key there and nowhere else).
// - A job entering needs-you, or a job's card asked for from the Jobs list, expands
//   it, without the focus.
// - A voice or suggestion answer starting peeks, when nothing is open, unless the
//   answer is shown silently during a call.
// - Esc or a click outside closes it; so does the next press for a peek, and
//   clearing the conversation for either.
public struct ShelfPresentation: Hashable, Sendable {
    private enum Openness: Hashable, Sendable {
        case closed
        case peeking
        case expanded
    }

    private var openness = Openness.closed
    // The jobs that needed the user at the last `jobCardsChanged`, so only a job newly
    // needing them expands the shelf (not every change while one waits).
    private var jobIDsNeedingYou: Set<JobID> = []
    // Whether the transcript has any entry: an answer starting adds one, clearing the
    // conversation empties it, and nothing else changes it.
    private var hasConversation = false
    // Whether any job card is stacked, from the last `jobCardsChanged`.
    private var hasJobCards = false

    public init() {}

    public mutating func handle(_ shelfEvent: ShelfEvent) {
        switch shelfEvent {
        case .pillClicked, .peekClicked, .jobCardShowRequested:
            openness = .expanded
        case .dismissRequested:
            openness = .closed
        case .shortcutPressConfirmed, .answerShownSilently:
            if openness == .peeking {
                openness = .closed
            }
        case .conversationCleared:
            hasConversation = false
            // The user left that conversation (New chat) or the agent that had it:
            // what was open belonged to it.
            openness = .closed
        case .answerStarted(let origin):
            hasConversation = true
            switch origin {
            case .voice, .suggestion:
                if openness == .closed {
                    openness = .peeking
                }
            case .typed:
                // Typed in the expanded shelf, where the answer already shows.
                break
            }
        case .jobCardsChanged(let stackedJobCards):
            hasJobCards = !stackedJobCards.isEmpty
            let newJobIDsNeedingYou = Set(stackedJobCards.filter(\.isNeedingYou).map(\.jobID))
            if !newJobIDsNeedingYou.subtracting(jobIDsNeedingYou).isEmpty {
                openness = .expanded
            }
            jobIDsNeedingYou = newJobIDsNeedingYou
        }
        closeIfNothingToShow()
    }

    // An open mode with nothing in it closes, rather than waiting, invisible, to come
    // back when something unrelated arrives.
    private mutating func closeIfNothingToShow() {
        switch openness {
        case .expanded where !hasConversation && !hasJobCards,
             .peeking where !hasConversation:
            openness = .closed
        case .closed, .peeking, .expanded:
            break
        }
    }

    public func mode(anchor: ShelfAnchor) -> ShelfMode {
        switch openness {
        case .expanded:
            return .expanded
        case .peeking:
            return .peek
        case .closed:
            switch anchor {
            case .notch:
                return .collapsed
            case .screenEdge:
                return hasJobCards ? .collapsed : .hidden
            }
        }
    }

    // The pill's status: what the companion is doing while it is doing anything, else
    // a job needing the user, else how many jobs are working, else none.
    public static func statusGlyph(voiceActivity: ShelfVoiceActivity, stackedJobCards: [JobCardPresentation]) -> ShelfStatusGlyph? {
        switch voiceActivity {
        case .listening: return .listening
        case .thinking: return .thinking
        case .speaking: return .speaking
        case .idle: break
        }
        if stackedJobCards.contains(where: \.isNeedingYou) {
            return .jobNeedsYou
        }
        let workingJobCount = stackedJobCards.filter { $0.status == .working }.count
        return workingJobCount > 0 ? .jobsWorking(count: workingJobCount) : nil
    }
}

private extension JobCardPresentation {
    var isNeedingYou: Bool {
        if case .needsYou = status { return true }
        return false
    }
}

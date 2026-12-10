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
//   meeting and job cards alone (there's no notch for a pill to hug)
// - peek: the latest answer and its suggestions, dropped down after a voice answer
// - expanded: the conversation with its message composer, and the meeting and job cards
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
    case jobAwaitingApproval
    // A meeting heads-up card is showing: a meeting starts within the lead time.
    case meetingStartingSoon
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
    // The user asked to type a message: the menu panel's Message button or the Open
    // Message shortcut.
    case messageComposerRequested
    // The composer's field took the keyboard focus: the user clicked into it, or the
    // app focused it for one of the requests above.
    case composerFocused
    // Esc, or a click outside the shelf. `isUnspokenAnswerStreaming`: the latest
    // answer is a silent (typed) one still streaming, which would otherwise go on
    // with nothing on screen.
    case dismissRequested(isUnspokenAnswerStreaming: Bool)
    // A push-to-talk or dictation press turned out to be the user talking.
    case shortcutPressConfirmed
    // A message was sent (by voice, typing or a suggestion: all peek alike) and its
    // answer has started.
    case answerStarted
    // The latest answer is shown silently in the overlay's caption during a call
    // (`AnswerSpeechRouter`), so a peek would show the same words twice.
    case answerShownSilently
    // New chat, or a switch to another agent, emptied the conversation.
    case conversationCleared
    // The stacked job cards changed (`JobCardPresentation.stackedCards`).
    case jobCardsChanged([JobCardPresentation])
    // The meeting heads-up cards changed: the ids of the groups shown
    // (`MeetingHeadsUpGroup.id`). `isKeepingQuiet`: OpenClicky is keeping quiet during a
    // call (`AnswerSpeechRouter.isKeepingQuiet`), so a new card doesn't drop the shelf
    // down over the call; the pill's glyph shows it instead.
    case meetingHeadsUpCardsChanged(cardIDs: Set<MeetingHeadsUpGroup.ID>, isKeepingQuiet: Bool)
}

// The shelf's state machine. It remembers what was opened and whether the user opened
// it, and, from the events, whether there is a conversation and any job card.
//
// - A click on the pill or the peek, the Message button and the Open Message shortcut
//   expand it. Those are the only ways it is opened with the keyboard focus (the app
//   makes it key for them and nowhere else).
// - A job's card asked for from the Jobs list expands it, without the focus.
// - A job entering `awaitingApproval`, or a new meeting heads-up card while OpenClicky
//   isn't keeping quiet, expands it on its own. Such a shelf closes once it has nothing to
//   show (no conversation, no card), as long as the user hasn't focused its composer: the
//   user didn't ask for it, so it goes when the cards it opened for do.
// - An expanded shelf the user opened (or whose composer they focused) always holds
//   the composer, so it stays open through New chat, an agent switch or the last card
//   going: the user may be about to type.
// - Any answer starting (voice, typed or suggestion) peeks when nothing is open, unless
//   it is shown silently during a call. A typed answer usually starts in the expanded
//   shelf it was typed in, but the user may close the shelf while it streams; it then
//   peeks so it doesn't vanish.
// - A peek shows only the latest answer, so it closes when the conversation is
//   cleared, and the next answer peeks again.
// - Esc or a click outside closes it; so does the next press, for a peek.
public struct ShelfPresentation: Hashable, Sendable {
    private enum Openness: Hashable, Sendable {
        case closed
        case peeking
        // `isOpenedByUser` is false for a shelf a job needing the user opened, until
        // the user opens it themselves or focuses its composer.
        case expanded(isOpenedByUser: Bool)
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
    // The meeting cards shown at the last `meetingHeadsUpCardsChanged`, so only a new one
    // expands the shelf. Kept during a call too: a card that arrived then doesn't drop the
    // shelf down when the call ends.
    private var meetingHeadsUpCardIDs: Set<MeetingHeadsUpGroup.ID> = []

    private var hasCards: Bool { hasJobCards || !meetingHeadsUpCardIDs.isEmpty }

    public init() {}

    public mutating func handle(_ shelfEvent: ShelfEvent) {
        switch shelfEvent {
        case .pillClicked, .peekClicked, .jobCardShowRequested, .messageComposerRequested:
            openness = .expanded(isOpenedByUser: true)
        case .composerFocused:
            if case .expanded = openness {
                openness = .expanded(isOpenedByUser: true)
            }
        case .dismissRequested(let isUnspokenAnswerStreaming):
            // Closing the expanded shelf mid-way through a typed answer leaves it as a
            // peek, since that answer is never spoken; dismissing the peek closes it.
            if isUnspokenAnswerStreaming, case .expanded = openness {
                openness = .peeking
            } else {
                openness = .closed
            }
        case .shortcutPressConfirmed, .answerShownSilently:
            if openness == .peeking {
                openness = .closed
            }
        case .conversationCleared:
            hasConversation = false
            // A peek showed an answer from the conversation the user left. The
            // expanded shelf stays: its composer is where the next message goes.
            if openness == .peeking {
                openness = .closed
            }
        case .answerStarted:
            hasConversation = true
            // Whatever the origin: a typed answer starts in the expanded shelf and
            // finds it open (closing it mid-answer peeks, see `dismissRequested`);
            // any answer starting with the shelf closed peeks.
            if openness == .closed {
                openness = .peeking
            }
        case .jobCardsChanged(let stackedJobCards):
            hasJobCards = !stackedJobCards.isEmpty
            let newJobIDsNeedingYou = Set(stackedJobCards.filter(\.isNeedingYou).map(\.jobID))
            if !newJobIDsNeedingYou.subtracting(jobIDsNeedingYou).isEmpty && openness != .expanded(isOpenedByUser: true) {
                openness = .expanded(isOpenedByUser: false)
            }
            jobIDsNeedingYou = newJobIDsNeedingYou
        case .meetingHeadsUpCardsChanged(let newMeetingHeadsUpCardIDs, let isKeepingQuiet):
            let hasNewCard = !newMeetingHeadsUpCardIDs.subtracting(meetingHeadsUpCardIDs).isEmpty
            if hasNewCard && !isKeepingQuiet && openness != .expanded(isOpenedByUser: true) {
                openness = .expanded(isOpenedByUser: false)
            }
            meetingHeadsUpCardIDs = newMeetingHeadsUpCardIDs
        }
        closeIfNothingToShow()
    }

    // A peek with no answer to show closes, rather than waiting, invisible, to come
    // back when something unrelated arrives; so does an expanded shelf a job or a meeting
    // opened on its own once it has neither a conversation nor a card. The expanded shelf the user
    // opened always has its composer to show.
    private mutating func closeIfNothingToShow() {
        switch openness {
        case .peeking where !hasConversation:
            openness = .closed
        case .expanded(isOpenedByUser: false) where !hasConversation && !hasCards:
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
                return hasCards ? .collapsed : .hidden
            }
        }
    }

    // The pill's status: what the companion is doing while it is doing anything, else
    // a job needing the user, else a meeting heads-up card showing, else how many jobs are
    // working, else none.
    public static func statusGlyph(voiceActivity: ShelfVoiceActivity, stackedJobCards: [JobCardPresentation], isMeetingStartingSoon: Bool) -> ShelfStatusGlyph? {
        switch voiceActivity {
        case .listening: return .listening
        case .thinking: return .thinking
        case .speaking: return .speaking
        case .idle: break
        }
        if stackedJobCards.contains(where: \.isNeedingYou) {
            return .jobAwaitingApproval
        }
        if isMeetingStartingSoon {
            return .meetingStartingSoon
        }
        let workingJobCount = stackedJobCards.filter { $0.status == .working }.count
        return workingJobCount > 0 ? .jobsWorking(count: workingJobCount) : nil
    }
}

private extension JobCardPresentation {
    var isNeedingYou: Bool {
        if case .awaitingApproval = status { return true }
        return false
    }
}

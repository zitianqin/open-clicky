import Foundation

// How the user asked: by voice, by typing, or by clicking a suggestion.
public enum ConversationEntryOrigin: Sendable, Hashable {
    case voice
    case typed
    case suggestion
}

// Where an entry's answer is.
// - streaming: the agent is still answering
// - answered: the answer finished
// - failed: the turn ended with an error; `message` is what the user is told
// - stopped: the user (or a newer turn) ended it before it finished
public enum ConversationEntryState: Sendable, Hashable {
    case streaming
    case answered
    case failed(message: String)
    case stopped
}

// One thing the user said and the agent's answer to it, as shown.
public struct ConversationEntry: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let origin: ConversationEntryOrigin
    public let userText: String
    // The answer as shown: `AgentReplyStreamParser`'s displayable text, so it never holds
    // a directive tag. Line breaks are kept.
    public fileprivate(set) var answerText: String
    // The answer's suggestions (`AgentReplyEnding.suggestedNextSteps`). Only a finished
    // answer has them, and only until the next message is sent.
    public fileprivate(set) var suggestedNextSteps: [String]
    public fileprivate(set) var state: ConversationEntryState
}

// The chat as the app shows it: what the user said and what the agent answered, oldest
// first. A value type the app owns and changes through the events below; it is never
// written to disk (OpenClicky stores no history). It mirrors the agent's memory: at most
// as many entries as the agent remembers, and cleared when the agent starts a new
// conversation.
//
// Events for an entry that is no longer streaming are ignored, so a late delta or a
// late ending from a cancelled turn can't change what the user stopped.
public struct ConversationTranscript: Sendable, Hashable {
    // A replacement session only remembers this many exchanges, so showing more would
    // show the user a conversation the agent has partly forgotten.
    public static let maximumShownEntryCount = AgentHarnessLimits.maximumRememberedExchanges

    public private(set) var entries: [ConversationEntry] = []

    public init() {}

    // The user sent a message; its answer starts streaming. The app runs one turn at a
    // time and a new one ends the turn in flight, so any entry still streaming is
    // stopped. Earlier suggestions are cleared: they answered an older question. The
    // oldest entries go once there are more than `maximumShownEntryCount`.
    @discardableResult
    public mutating func userSent(_ userText: String, origin: ConversationEntryOrigin) -> ConversationEntry.ID {
        for entryIndex in entries.indices {
            if entries[entryIndex].state == .streaming {
                entries[entryIndex].state = .stopped
            }
            entries[entryIndex].suggestedNextSteps = []
        }
        let newEntry = ConversationEntry(
            id: UUID(),
            origin: origin,
            userText: userText,
            answerText: "",
            suggestedNextSteps: [],
            state: .streaming
        )
        entries.append(newEntry)
        let excessEntryCount = entries.count - Self.maximumShownEntryCount
        if excessEntryCount > 0 {
            entries.removeFirst(excessEntryCount)
        }
        return newEntry.id
    }

    // `displayableTextDelta` from `AgentReplyStreamUpdate`.
    public mutating func answerTextAppended(_ displayableTextDelta: String, to entryID: ConversationEntry.ID) {
        updateStreamingEntry(entryID) { streamingEntry in
            streamingEntry.answerText += displayableTextDelta
        }
    }

    // The answer finished: the held-back remainder is added, trailing whitespace before
    // the removed tags is trimmed, and the suggestions are kept.
    public mutating func finished(_ entryID: ConversationEntry.ID, with agentReplyEnding: AgentReplyEnding) {
        updateStreamingEntry(entryID) { streamingEntry in
            streamingEntry.answerText = Self.trimmingTrailingWhitespace(streamingEntry.answerText + agentReplyEnding.displayableRemainder)
            streamingEntry.suggestedNextSteps = agentReplyEnding.suggestedNextSteps
            streamingEntry.state = .answered
        }
    }

    public mutating func failed(_ entryID: ConversationEntry.ID, message: String) {
        updateStreamingEntry(entryID) { streamingEntry in
            streamingEntry.state = .failed(message: message)
        }
    }

    // The turn was cancelled. What streamed so far stays; it never gets suggestions.
    public mutating func stopped(_ entryID: ConversationEntry.ID) {
        updateStreamingEntry(entryID) { streamingEntry in
            streamingEntry.state = .stopped
        }
    }

    // New chat, or a switch to another agent (which starts its own conversation).
    public mutating func startedNewConversation() {
        entries = []
    }

    private mutating func updateStreamingEntry(_ entryID: ConversationEntry.ID, _ update: (inout ConversationEntry) -> Void) {
        guard let entryIndex = entries.firstIndex(where: { $0.id == entryID }),
              entries[entryIndex].state == .streaming
        else { return }
        update(&entries[entryIndex])
    }

    private static func trimmingTrailingWhitespace(_ text: String) -> String {
        guard let lastVisibleCharacterIndex = text.lastIndex(where: { !$0.isWhitespace }) else {
            return ""
        }
        return String(text[...lastVisibleCharacterIndex])
    }
}

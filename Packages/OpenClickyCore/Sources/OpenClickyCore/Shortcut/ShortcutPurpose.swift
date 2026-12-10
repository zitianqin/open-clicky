// What a global shortcut is for. Each purpose has at most one shortcut, and the app
// listens for all of them at once: one CGEvent tap serves every modifier-only shortcut,
// and each shortcut with a key gets its own Carbon hot key.
//
// - `pushToTalk`: hold to ask the agent. Always bound; ⌃⌥ unless the user records another.
// - `dictation`: hold to type what you say into the focused field. Unbound (nil) until
//   the user records one.
public enum ShortcutPurpose: String, CaseIterable, Codable, Sendable {
    case pushToTalk
    case dictation

    // The shortcut used when the user hasn't recorded one, or nil if the purpose is off
    // until they do.
    public var defaultShortcut: PushToTalkShortcut? {
        switch self {
        case .pushToTalk: return .defaultShortcut
        case .dictation: return nil
        }
    }

    // How a refusal names the purpose: "Already used for push to talk."
    public var displayName: String {
        switch self {
        case .pushToTalk: return "push to talk"
        case .dictation: return "dictation"
        }
    }
}

import Foundation

// What the app does with a routine the chat just created, which waits for the user's
// Turn on: open Settings › Routines on it, or only mark its row for the next time
// Settings opens. Opening activates OpenClicky and takes the keyboard, so it is skipped
// while the user is busy with something focus would break: a newer interaction began
// (the turn was cancelled), a push-to-talk or dictation press is under way (begun but
// maybe not yet confirmed; a dictation pastes into the field focused at its press), or
// they are typing in the shelf's composer. Nothing is deferred: the row is marked, and
// the spoken or shown line already tells them where to find it.
public enum RoutineReviewOpening: Hashable, Sendable {
    case openSettingsOnRoutine
    case highlightRoutineForNextOpening

    public static func forCreatedRoutine(
        isTurnCancelled: Bool,
        isShortcutPressUnderWay: Bool,
        isShelfComposerTakingTyping: Bool
    ) -> RoutineReviewOpening {
        if isTurnCancelled || isShortcutPressUnderWay || isShelfComposerTakingTyping {
            return .highlightRoutineForNextOpening
        }
        return .openSettingsOnRoutine
    }
}

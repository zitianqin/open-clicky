// Keeps OpenClicky's shortcut purposes (push to talk, dictation, Open Message) from
// getting in each other's way. Pure: the app's shortcut monitor feeds it and does what it says.
//
// - At launch, `resolvedShortcutsByPurpose(loadedShortcutsByPurpose:)` makes sure the
//   saved shortcuts can sit side by side.
// - While listening, `admit(_:for:)` lets only one purpose's press through at a time:
//   push to talk and dictation both use the microphone, so the first press wins, and
//   Open Message follows the same rule so it can't open the composer in the middle of
//   a recording.
public struct ShortcutPurposeArbiter: Sendable {
    // What the monitor should do with a gesture a purpose's detector produced.
    public enum GestureAdmission: Equatable, Sendable {
        // Report it.
        case report
        // Don't report it. For a press that began while another purpose's press is
        // held, the monitor also cancels the press in that purpose's detector, so its
        // release is ignored too.
        case ignore
    }

    // The purpose whose press is being reported right now, if any.
    public private(set) var purposeHoldingThePress: ShortcutPurpose?

    public init() {}

    // A press that begins while another purpose holds the press is ignored. A press's
    // end is reported only for the purpose holding the press, which it then frees; an
    // end whose beginning was never reported is ignored, so every reported press
    // begins and ends exactly once.
    public mutating func admit(_ shortcutGesture: ShortcutGesture, for shortcutPurpose: ShortcutPurpose) -> GestureAdmission {
        switch shortcutGesture {
        case .pressBegan, .doubleTapped:
            if let purposeHoldingThePress, purposeHoldingThePress != shortcutPurpose {
                return .ignore
            }
            purposeHoldingThePress = shortcutPurpose
            return .report
        case .tapped, .holdConfirmed, .cancelled:
            guard purposeHoldingThePress == shortcutPurpose else { return .ignore }
            purposeHoldingThePress = nil
            return .report
        }
    }

    // The saved shortcuts as they'll be used, from each purpose's loaded shortcut (nil
    // for an unbound purpose). Purposes are taken in `ShortcutPurpose.allCases` order,
    // so push to talk comes first and keeps its shortcut. A later purpose whose
    // shortcut clashes with one taken before it (see `conflictRejection`) falls back to
    // its default, or is left unbound if the default clashes too. Saved shortcuts can
    // clash only if they were edited by hand or saved by an older version, because
    // `changeShortcut` refuses conflicts.
    public static func resolvedShortcutsByPurpose(
        loadedShortcutsByPurpose: [ShortcutPurpose: PushToTalkShortcut]
    ) -> ResolvedShortcuts {
        var shortcutsByPurpose: [ShortcutPurpose: PushToTalkShortcut] = [:]
        var clashingPurposesByPurpose: [ShortcutPurpose: ShortcutPurpose] = [:]

        func firstClashingPurpose(for candidateShortcut: PushToTalkShortcut) -> ShortcutPurpose? {
            ShortcutPurpose.allCases.first { earlierPurpose in
                guard let earlierShortcut = shortcutsByPurpose[earlierPurpose] else { return false }
                return candidateShortcut.conflictRejection(withShortcut: earlierShortcut, usedFor: earlierPurpose) != nil
            }
        }

        for shortcutPurpose in ShortcutPurpose.allCases {
            guard let loadedShortcut = loadedShortcutsByPurpose[shortcutPurpose] else { continue }
            guard let clashingPurpose = firstClashingPurpose(for: loadedShortcut) else {
                shortcutsByPurpose[shortcutPurpose] = loadedShortcut
                continue
            }
            clashingPurposesByPurpose[shortcutPurpose] = clashingPurpose
            if let defaultShortcut = shortcutPurpose.defaultShortcut, firstClashingPurpose(for: defaultShortcut) == nil {
                shortcutsByPurpose[shortcutPurpose] = defaultShortcut
            }
        }
        return ResolvedShortcuts(shortcutsByPurpose: shortcutsByPurpose, clashingPurposesByPurpose: clashingPurposesByPurpose)
    }

    public struct ResolvedShortcuts: Equatable, Sendable {
        // The shortcut each bound purpose uses.
        public let shortcutsByPurpose: [ShortcutPurpose: PushToTalkShortcut]
        // For each purpose whose loaded shortcut was dropped, the purpose it clashed
        // with, for the log.
        public let clashingPurposesByPurpose: [ShortcutPurpose: ShortcutPurpose]
    }
}

import Carbon.HIToolbox
import Foundation
import Testing
@testable import OpenClickyCore

struct ShortcutPurposeArbiterTests {
    private func admissions(_ gestures: [(ShortcutGesture, ShortcutPurpose)]) -> [ShortcutPurposeArbiter.GestureAdmission] {
        var arbiter = ShortcutPurposeArbiter()
        return gestures.map { shortcutGesture, shortcutPurpose in
            arbiter.admit(shortcutGesture, for: shortcutPurpose)
        }
    }

    @Test func aPressIsReportedFromBeginningToEnd() {
        #expect(admissions([(.pressBegan, .dictation), (.holdConfirmed, .dictation)]) == [.report, .report])
        #expect(admissions([(.doubleTapped, .pushToTalk), (.tapped, .pushToTalk)]) == [.report, .report])
    }

    // Push to talk and dictation share the microphone, so while one is held the other's
    // press, and its end, are not reported.
    @Test func theFirstPressWins() {
        #expect(admissions([
            (.pressBegan, .pushToTalk),
            (.pressBegan, .dictation),
            (.holdConfirmed, .dictation),
            (.holdConfirmed, .pushToTalk),
        ]) == [.report, .ignore, .ignore, .report])
    }

    @Test func theOtherPurposeCanPressOnceThePressEnds() {
        #expect(admissions([
            (.pressBegan, .pushToTalk),
            (.cancelled, .pushToTalk),
            (.pressBegan, .dictation),
            (.tapped, .dictation),
        ]) == [.report, .report, .report, .report])
    }

    // An end with no reported beginning would leave its caller ending work it never
    // started.
    @Test func anEndWithoutAReportedBeginningIsIgnored() {
        #expect(admissions([(.cancelled, .dictation)]) == [.ignore])
        #expect(admissions([(.pressBegan, .pushToTalk), (.cancelled, .dictation)]) == [.report, .ignore])
    }

    // MARK: - Saved shortcuts at launch

    private static let controlOption = PushToTalkShortcut(modifierKeys: [.control, .option], keyCode: nil)
    private static let controlOptionShift = PushToTalkShortcut(modifierKeys: [.control, .option, .shift], keyCode: nil)
    private static let controlShift = PushToTalkShortcut(modifierKeys: [.control, .shift], keyCode: nil)
    private static let commandShiftSpace = PushToTalkShortcut(modifierKeys: [.command, .shift], keyCode: UInt16(kVK_Space))

    @Test func shortcutsThatDoNotClashAreKept() {
        let resolvedShortcuts = ShortcutPurposeArbiter.resolvedShortcutsByPurpose(loadedShortcutsByPurpose: [
            .pushToTalk: Self.controlOption,
            .dictation: Self.controlShift,
        ])
        #expect(resolvedShortcuts.shortcutsByPurpose == [.pushToTalk: Self.controlOption, .dictation: Self.controlShift])
        #expect(resolvedShortcuts.clashingPurposesByPurpose.isEmpty)
    }

    @Test func anUnboundPurposeStaysUnbound() {
        let resolvedShortcuts = ShortcutPurposeArbiter.resolvedShortcutsByPurpose(loadedShortcutsByPurpose: [
            .pushToTalk: Self.controlOption,
        ])
        #expect(resolvedShortcuts.shortcutsByPurpose == [.pushToTalk: Self.controlOption])
    }

    // Push to talk is read first and keeps its shortcut; dictation has no default, so a
    // clashing dictation shortcut leaves it unbound.
    @Test func aClashingDictationShortcutIsDropped() {
        let resolvedShortcuts = ShortcutPurposeArbiter.resolvedShortcutsByPurpose(loadedShortcutsByPurpose: [
            .pushToTalk: Self.controlOption,
            .dictation: Self.controlOptionShift,
        ])
        #expect(resolvedShortcuts.shortcutsByPurpose == [.pushToTalk: Self.controlOption])
        #expect(resolvedShortcuts.clashingPurposesByPurpose == [.dictation: .pushToTalk])
    }

    @Test func anIdenticalDictationShortcutIsDropped() {
        let resolvedShortcuts = ShortcutPurposeArbiter.resolvedShortcutsByPurpose(loadedShortcutsByPurpose: [
            .pushToTalk: Self.commandShiftSpace,
            .dictation: Self.commandShiftSpace,
        ])
        #expect(resolvedShortcuts.shortcutsByPurpose == [.pushToTalk: Self.commandShiftSpace])
        #expect(resolvedShortcuts.clashingPurposesByPurpose == [.dictation: .pushToTalk])
    }
}

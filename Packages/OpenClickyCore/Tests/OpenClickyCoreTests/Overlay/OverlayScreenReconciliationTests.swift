import CoreGraphics
import Testing
@testable import OpenClickyCore

struct OverlayScreenReconciliationTests {
    private let builtInScreen = OverlayScreen(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
    private let externalScreen = OverlayScreen(displayID: 2, frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440))

    @Test func unchangedScreensKeepTheirWindows() {
        let reconciliation = OverlayScreenReconciliation.reconciling(
            screensWithWindows: [builtInScreen, externalScreen],
            with: [builtInScreen, externalScreen]
        )
        #expect(reconciliation.screensToKeep == [builtInScreen, externalScreen])
        #expect(reconciliation.screensToAdd.isEmpty)
        #expect(reconciliation.screensToRemove.isEmpty)
        #expect(!reconciliation.changesAnything)
    }

    @Test func aConnectedDisplayGetsAWindowAndTheOthersAreKept() {
        let reconciliation = OverlayScreenReconciliation.reconciling(
            screensWithWindows: [builtInScreen],
            with: [builtInScreen, externalScreen]
        )
        #expect(reconciliation.screensToKeep == [builtInScreen])
        #expect(reconciliation.screensToAdd == [externalScreen])
        #expect(reconciliation.screensToRemove.isEmpty)
    }

    @Test func aRemovedDisplayLosesItsWindow() {
        let reconciliation = OverlayScreenReconciliation.reconciling(
            screensWithWindows: [builtInScreen, externalScreen],
            with: [builtInScreen]
        )
        #expect(reconciliation.screensToKeep == [builtInScreen])
        #expect(reconciliation.screensToAdd.isEmpty)
        #expect(reconciliation.screensToRemove == [externalScreen])
    }

    // A resolution change, a rearrangement or a notch screen's scaled mode: same display,
    // new frame, so its window is rebuilt for the new frame.
    @Test func aDisplayWhoseFrameChangedIsRebuilt() {
        let rearrangedExternalScreen = OverlayScreen(displayID: 2, frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080))
        let reconciliation = OverlayScreenReconciliation.reconciling(
            screensWithWindows: [builtInScreen, externalScreen],
            with: [builtInScreen, rearrangedExternalScreen]
        )
        #expect(reconciliation.screensToKeep == [builtInScreen])
        #expect(reconciliation.screensToAdd == [rearrangedExternalScreen])
        #expect(reconciliation.screensToRemove == [externalScreen])
    }

    // Displays are matched by ID: another display taking a removed one's frame is a new window.
    @Test func anotherDisplayAtTheSameFrameIsNotTheSameScreen() {
        let replacementScreen = OverlayScreen(displayID: 3, frame: externalScreen.frame)
        let reconciliation = OverlayScreenReconciliation.reconciling(
            screensWithWindows: [builtInScreen, externalScreen],
            with: [builtInScreen, replacementScreen]
        )
        #expect(reconciliation.screensToAdd == [replacementScreen])
        #expect(reconciliation.screensToRemove == [externalScreen])
    }

    @Test func aScreenWithoutADisplayIDIsAlwaysRebuilt() {
        let unidentifiedScreen = OverlayScreen(displayID: nil, frame: externalScreen.frame)
        let reconciliation = OverlayScreenReconciliation.reconciling(
            screensWithWindows: [builtInScreen, unidentifiedScreen],
            with: [builtInScreen, unidentifiedScreen]
        )
        #expect(reconciliation.screensToKeep == [builtInScreen])
        #expect(reconciliation.screensToAdd == [unidentifiedScreen])
        #expect(reconciliation.screensToRemove == [unidentifiedScreen])
    }

    @Test func aDisplayListedTwiceKeepsOneWindow() {
        let reconciliation = OverlayScreenReconciliation.reconciling(
            screensWithWindows: [builtInScreen],
            with: [builtInScreen, builtInScreen]
        )
        #expect(reconciliation.screensToKeep == [builtInScreen])
        #expect(reconciliation.screensToAdd == [builtInScreen])
    }

    @Test func screensAppearingWhileTheOverlayHadNoneAreAdded() {
        let reconciliation = OverlayScreenReconciliation.reconciling(screensWithWindows: [], with: [builtInScreen])
        #expect(reconciliation.screensToAdd == [builtInScreen])
        #expect(reconciliation.screensToRemove.isEmpty)
    }
}

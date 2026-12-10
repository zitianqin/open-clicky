import CoreGraphics

// One screen as the cursor overlay sees it: the display it is (`CGDirectDisplayID`, read
// from `NSScreen.deviceDescription["NSScreenNumber"]`; nil when it can't be read) and its
// frame in AppKit's global coordinates. A display is told apart by its ID, never by its
// frame: two displays can share a frame (mirroring) and one display's frame changes with
// its resolution or arrangement.
public struct OverlayScreen: Hashable, Sendable {
    public let displayID: UInt32?
    public let frame: CGRect

    public init(displayID: UInt32?, frame: CGRect) {
        self.displayID = displayID
        self.frame = frame
    }
}

// What to do with the overlay's one-window-per-screen set when the screens change
// (`NSApplication.didChangeScreenParametersNotification`). A window is kept only for a
// display that is still connected with exactly the frame it was built for, so its cursor
// state (a flight, a caption) carries on; a display whose frame changed gets a new window,
// because the window's view maps every point with the frame it was built with; a screen
// whose display ID can't be read is never matched, so it is always rebuilt rather than
// risk keeping a window on the wrong display.
public struct OverlayScreenReconciliation: Equatable, Sendable {
    /// Screens whose window stays as it is.
    public let screensToKeep: [OverlayScreen]
    /// Screens that had no window: new displays, and displays whose frame changed.
    public let screensToAdd: [OverlayScreen]
    /// Screens whose window goes: displays that are gone, and the old frame of displays
    /// whose frame changed.
    public let screensToRemove: [OverlayScreen]

    /// Whether any window the overlay had is taken away (removed or rebuilt), so whatever
    /// it was animating ends.
    public var removesAnyWindow: Bool { !screensToRemove.isEmpty }

    public var changesAnything: Bool { !screensToAdd.isEmpty || !screensToRemove.isEmpty }

    /// `screensWithWindows` are the screens the overlay has windows for, as they were
    /// built; `currentScreens` are the screens now, in `NSScreen.screens` order, which
    /// `screensToAdd` keeps.
    public static func reconciling(screensWithWindows: [OverlayScreen], with currentScreens: [OverlayScreen]) -> OverlayScreenReconciliation {
        // Each current screen can keep at most one existing window, so a display ID listed
        // twice (never expected) keeps one window and the rest are rebuilt.
        var unmatchedCurrentScreens = currentScreens
        var screensToKeep: [OverlayScreen] = []
        var screensToRemove: [OverlayScreen] = []
        for screenWithWindow in screensWithWindows {
            if screenWithWindow.displayID != nil,
               let matchingIndex = unmatchedCurrentScreens.firstIndex(of: screenWithWindow) {
                screensToKeep.append(screenWithWindow)
                unmatchedCurrentScreens.remove(at: matchingIndex)
            } else {
                screensToRemove.append(screenWithWindow)
            }
        }
        return OverlayScreenReconciliation(
            screensToKeep: screensToKeep,
            screensToAdd: unmatchedCurrentScreens,
            screensToRemove: screensToRemove
        )
    }
}

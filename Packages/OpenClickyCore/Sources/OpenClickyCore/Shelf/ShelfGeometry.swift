import CoreGraphics

// What the shelf needs to know about the screen it lives on, read from `NSScreen` by
// the app: `frame`, `visibleFrame`, `safeAreaInsets.top`, `auxiliaryTopLeftArea` and
// `auxiliaryTopRightArea`. The frames are in AppKit's global coordinates (origin
// bottom left); of the two areas beside the notch only the widths are read. Nothing
// about the notch is assumed: its size comes from these values only.
public struct ShelfScreenMetrics: Hashable, Sendable {
    public let frame: CGRect
    public let visibleFrame: CGRect
    public let safeAreaTopInset: CGFloat
    public let auxiliaryTopLeftArea: CGRect?
    public let auxiliaryTopRightArea: CGRect?

    public init(frame: CGRect, visibleFrame: CGRect, safeAreaTopInset: CGFloat, auxiliaryTopLeftArea: CGRect?, auxiliaryTopRightArea: CGRect?) {
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.safeAreaTopInset = safeAreaTopInset
        self.auxiliaryTopLeftArea = auxiliaryTopLeftArea
        self.auxiliaryTopRightArea = auxiliaryTopRightArea
    }

    // The camera housing: between the two areas beside it, as tall as the safe-area
    // inset, at the top of the screen. Nil on a screen without one (no inset, or no
    // areas on either side). Only the areas' widths are used, measured in from the
    // screen's own edges, so it doesn't matter whether the system gives the areas in
    // global coordinates or the screen's own (a screen away from the global origin
    // would otherwise put the notch on another screen).
    public var notchRect: CGRect? {
        guard safeAreaTopInset > 0,
              let auxiliaryTopLeftArea,
              let auxiliaryTopRightArea
        else { return nil }
        let notchWidth = frame.width - auxiliaryTopLeftArea.width - auxiliaryTopRightArea.width
        guard notchWidth > 0 else { return nil }
        return CGRect(
            x: frame.minX + auxiliaryTopLeftArea.width,
            y: frame.maxY - safeAreaTopInset,
            width: notchWidth,
            height: safeAreaTopInset
        )
    }
}

// Where the shelf hangs: from the notch, or at the top right below the menu bar on a
// screen without one (the "edge shelf", where the job cards have always been).
public enum ShelfAnchor: Hashable, Sendable {
    case notch(notchRect: CGRect)
    case screenEdge
}

// Which side of the notch a collapsed pill's status glyph sits on.
public enum ShelfPillSide: Hashable, Sendable {
    case leftOfNotch
    case rightOfNotch
}

extension ShelfStatusGlyph {
    // What the companion is doing sits left of the notch; the cards (jobs and meetings)
    // sit right of it.
    public var pillSide: ShelfPillSide {
        switch self {
        case .listening, .thinking, .speaking: return .leftOfNotch
        case .jobAwaitingApproval, .meetingStartingSoon, .jobsWorking: return .rightOfNotch
        }
    }
}

// The shelf's window frames for each anchor. Pure, so placement is tested without a
// screen; the app passes the measured content size.
public enum ShelfGeometry {
    // Gap between the edge shelf and the menu bar and the screen's right edge, the same
    // as the menu panel keeps under its icon.
    public static let screenEdgeMargin: CGFloat = 12
    // Room left under a shelf hanging from the notch, so its bottom never touches the
    // Dock or the screen edge, whatever the content.
    public static let notchShelfBottomMargin: CGFloat = 12
    // How far the collapsed pill reaches into the menu bar beside the notch, on the
    // side its status glyph sits on, while it shows one: enough for one glyph
    // (waveform, spinner, a count or a dot) with some air around it. Only that side
    // widens, so the menu bar items on the other side stay uncovered.
    public static let pillStatusWidthBesideNotch: CGFloat = 36
    // How far the pill reaches out on each side (where it shows no status) while the
    // pointer is over it. The idle pill is exactly the notch, where nothing can be
    // drawn, so without this it couldn't be seen to brighten and would be hard to
    // find; a thin black rim is enough to see, and too narrow to hide a menu title.
    public static let pillHoverWidthBesideNotch: CGFloat = 8
    // The tallest a peek's window may be. A peek is a glance at the
    // latest answer and its suggestions under the notch, not the conversation: past
    // this it scrolls, and a click expands the whole shelf.
    public static let maximumPeekHeight: CGFloat = 300

    public static func anchor(for screenMetrics: ShelfScreenMetrics) -> ShelfAnchor {
        if let notchRect = screenMetrics.notchRect {
            return .notch(notchRect: notchRect)
        }
        return .screenEdge
    }

    // The collapsed pill on a notch screen: the notch itself while idle and not
    // hovered. A status widens it into the menu bar on its glyph's side only
    // (`pillStatusWidthBesideNotch`); hovering adds `pillHoverWidthBesideNotch` on
    // each side without a status. Never past the screen's edges (the areas beside the
    // notch, measured by their widths like the notch). Nil on a screen without a
    // notch, which has no pill.
    public static func collapsedPillFrame(on screenMetrics: ShelfScreenMetrics, statusGlyph: ShelfStatusGlyph?, isHovered: Bool) -> CGRect? {
        guard case .notch(let notchRect) = anchor(for: screenMetrics),
              let auxiliaryTopLeftArea = screenMetrics.auxiliaryTopLeftArea,
              let auxiliaryTopRightArea = screenMetrics.auxiliaryTopRightArea
        else { return nil }
        let widthWithoutStatus = isHovered ? pillHoverWidthBesideNotch : 0
        let widthLeftOfNotch = statusGlyph?.pillSide == .leftOfNotch ? pillStatusWidthBesideNotch : widthWithoutStatus
        let widthRightOfNotch = statusGlyph?.pillSide == .rightOfNotch ? pillStatusWidthBesideNotch : widthWithoutStatus
        let leftLimit = notchRect.minX - auxiliaryTopLeftArea.width
        let rightLimit = notchRect.maxX + auxiliaryTopRightArea.width
        let minimumX = max(leftLimit, notchRect.minX - widthLeftOfNotch)
        let maximumX = min(rightLimit, notchRect.maxX + widthRightOfNotch)
        return CGRect(x: minimumX, y: notchRect.minY, width: maximumX - minimumX, height: notchRect.height)
    }

    // The tallest the shelf's window may be in `mode`; past it the content scrolls.
    // From the notch it starts under the menu bar strip and stops short of the Dock;
    // at the edge it stays inside the visible frame. A peek is also capped at
    // `maximumPeekHeight`.
    public static func maximumShelfHeight(on screenMetrics: ShelfScreenMetrics, mode: ShelfMode) -> CGFloat {
        let roomOnScreen: CGFloat
        switch anchor(for: screenMetrics) {
        case .notch(let notchRect):
            roomOnScreen = max(0, notchRect.minY - screenMetrics.visibleFrame.minY - notchShelfBottomMargin)
        case .screenEdge:
            roomOnScreen = max(0, screenMetrics.visibleFrame.height - 2 * screenEdgeMargin)
        }
        return mode == .peek ? min(roomOnScreen, maximumPeekHeight) : roomOnScreen
    }

    // The window frame for content of `contentSize`, shown open in `mode` (peek or
    // expanded, or the edge shelf's cards). From the notch: hanging from its bottom
    // edge, centred on it, at least as wide as it, kept on the screen. Its top is the
    // bottom of the menu bar strip, so the menu bar items beside the notch stay
    // visible and clickable however wide the shelf is (nothing can be drawn in the
    // notch itself, so starting there would show nothing more). At the edge: in the
    // top-right corner of the visible frame. The height is capped at
    // `maximumShelfHeight`.
    public static func openShelfFrame(on screenMetrics: ShelfScreenMetrics, contentSize: CGSize, mode: ShelfMode) -> CGRect {
        let shelfHeight = min(contentSize.height, maximumShelfHeight(on: screenMetrics, mode: mode))
        switch anchor(for: screenMetrics) {
        case .notch(let notchRect):
            let shelfWidth = min(max(contentSize.width, notchRect.width), screenMetrics.frame.width)
            let centredX = notchRect.midX - shelfWidth / 2
            let shelfX = min(max(centredX, screenMetrics.frame.minX), screenMetrics.frame.maxX - shelfWidth)
            return CGRect(x: shelfX, y: notchRect.minY - shelfHeight, width: shelfWidth, height: shelfHeight)
        case .screenEdge:
            let shelfWidth = min(contentSize.width, screenMetrics.visibleFrame.width - 2 * screenEdgeMargin)
            return CGRect(
                x: screenMetrics.visibleFrame.maxX - shelfWidth - screenEdgeMargin,
                y: screenMetrics.visibleFrame.maxY - shelfHeight - screenEdgeMargin,
                width: shelfWidth,
                height: shelfHeight
            )
        }
    }
}

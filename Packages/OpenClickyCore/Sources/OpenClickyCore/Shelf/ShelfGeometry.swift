import CoreGraphics

// What the shelf needs to know about the screen it lives on, read from `NSScreen` by
// the app: `frame`, `visibleFrame`, `safeAreaInsets.top`, `auxiliaryTopLeftArea` and
// `auxiliaryTopRightArea`, all in AppKit's global coordinates (origin bottom left).
// Nothing about the notch is assumed: its size comes from these values only.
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
    // areas on either side).
    public var notchRect: CGRect? {
        guard safeAreaTopInset > 0,
              let auxiliaryTopLeftArea,
              let auxiliaryTopRightArea,
              auxiliaryTopRightArea.minX > auxiliaryTopLeftArea.maxX
        else { return nil }
        return CGRect(
            x: auxiliaryTopLeftArea.maxX,
            y: frame.maxY - safeAreaTopInset,
            width: auxiliaryTopRightArea.minX - auxiliaryTopLeftArea.maxX,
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

// The shelf's window frames for each anchor. Pure, so placement is tested without a
// screen; the app passes the measured content size.
public enum ShelfGeometry {
    // Gap between the edge shelf and the menu bar and the screen's right edge, the same
    // as the menu panel keeps under its icon.
    public static let screenEdgeMargin: CGFloat = 12
    // Room left under a shelf hanging from the notch, so its bottom never touches the
    // Dock or the screen edge, whatever the content.
    public static let notchShelfBottomMargin: CGFloat = 12
    // How far the collapsed pill reaches into the menu bar on each side of the notch
    // while it shows a status: enough for one glyph (waveform, spinner, a count or a
    // dot) with some air around it. The idle pill is exactly the notch.
    public static let pillStatusWidthBesideNotch: CGFloat = 36

    public static func anchor(for screenMetrics: ShelfScreenMetrics) -> ShelfAnchor {
        if let notchRect = screenMetrics.notchRect {
            return .notch(notchRect: notchRect)
        }
        return .screenEdge
    }

    // The collapsed pill on a notch screen: the notch itself while idle, widened into
    // the areas beside it while it has a status to show, never past them. Nil on a
    // screen without a notch, which has no pill.
    public static func collapsedPillFrame(on screenMetrics: ShelfScreenMetrics, isShowingStatus: Bool) -> CGRect? {
        guard case .notch(let notchRect) = anchor(for: screenMetrics) else { return nil }
        guard isShowingStatus else { return notchRect }
        let leftLimit = screenMetrics.auxiliaryTopLeftArea?.minX ?? screenMetrics.frame.minX
        let rightLimit = screenMetrics.auxiliaryTopRightArea?.maxX ?? screenMetrics.frame.maxX
        let minimumX = max(leftLimit, notchRect.minX - pillStatusWidthBesideNotch)
        let maximumX = min(rightLimit, notchRect.maxX + pillStatusWidthBesideNotch)
        return CGRect(x: minimumX, y: notchRect.minY, width: maximumX - minimumX, height: notchRect.height)
    }

    // How far down the shelf's content must start: under the notch when it hangs from
    // one (the window covers the menu bar strip there), nothing at the edge.
    public static func contentTopInset(on screenMetrics: ShelfScreenMetrics) -> CGFloat {
        switch anchor(for: screenMetrics) {
        case .notch(let notchRect): return notchRect.height
        case .screenEdge: return 0
        }
    }

    // The tallest the shelf's window may be; past it the content scrolls.
    public static func maximumShelfHeight(on screenMetrics: ShelfScreenMetrics) -> CGFloat {
        switch anchor(for: screenMetrics) {
        case .notch:
            return max(0, screenMetrics.frame.maxY - screenMetrics.visibleFrame.minY - notchShelfBottomMargin)
        case .screenEdge:
            return max(0, screenMetrics.visibleFrame.height - 2 * screenEdgeMargin)
        }
    }

    // The window frame for content of `contentSize` (its top inset included), shown
    // open (peek or expanded, or the edge shelf's cards). From the notch: centred on
    // it, at least as wide as it, top at the top of the screen, kept on the screen.
    // At the edge: in the top-right corner of the visible frame. The height is capped
    // at `maximumShelfHeight`.
    public static func openShelfFrame(on screenMetrics: ShelfScreenMetrics, contentSize: CGSize) -> CGRect {
        let shelfHeight = min(contentSize.height, maximumShelfHeight(on: screenMetrics))
        switch anchor(for: screenMetrics) {
        case .notch(let notchRect):
            let shelfWidth = min(max(contentSize.width, notchRect.width), screenMetrics.frame.width)
            let centredX = notchRect.midX - shelfWidth / 2
            let shelfX = min(max(centredX, screenMetrics.frame.minX), screenMetrics.frame.maxX - shelfWidth)
            return CGRect(x: shelfX, y: screenMetrics.frame.maxY - shelfHeight, width: shelfWidth, height: shelfHeight)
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

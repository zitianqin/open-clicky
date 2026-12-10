import CoreGraphics

// How one display's screenshot relates to the screen: the display's frame in AppKit's
// global coordinates (origin bottom left of the main screen, in points) and the size of
// the screenshot the agent sees (origin top left, in pixels, e.g. 1280×831 for a
// 1512×982-point display). The agent answers POINT coordinates in screenshot pixels, and
// a circled region must be described in the same pixels, so both directions live here.
//
// Every location is clamped to the display (and so to the screenshot): the agent can
// name a pixel just past the image's edge, and a circled loop can run off the screen.
public struct ScreenshotCoordinateMapping: Hashable, Sendable {
    public let displayFrame: CGRect
    public let screenshotWidthInPixels: Int
    public let screenshotHeightInPixels: Int

    public init(displayFrame: CGRect, screenshotWidthInPixels: Int, screenshotHeightInPixels: Int) {
        self.displayFrame = displayFrame
        self.screenshotWidthInPixels = screenshotWidthInPixels
        self.screenshotHeightInPixels = screenshotHeightInPixels
    }

    private var screenshotPixelsPerDisplayPointHorizontally: CGFloat {
        CGFloat(screenshotWidthInPixels) / displayFrame.width
    }

    private var screenshotPixelsPerDisplayPointVertically: CGFloat {
        CGFloat(screenshotHeightInPixels) / displayFrame.height
    }

    // A screenshot pixel (top-left origin, as the agent returns it) to an AppKit global
    // screen point (bottom-left origin), for flying the cursor to a POINT target.
    public func globalAppKitLocation(forScreenshotPixel screenshotPixelLocation: CGPoint) -> CGPoint {
        let clampedPixelX = min(max(screenshotPixelLocation.x, 0), CGFloat(screenshotWidthInPixels))
        let clampedPixelY = min(max(screenshotPixelLocation.y, 0), CGFloat(screenshotHeightInPixels))
        let displayLocalXFromLeft = clampedPixelX / screenshotPixelsPerDisplayPointHorizontally
        let displayLocalYFromTop = clampedPixelY / screenshotPixelsPerDisplayPointVertically
        return CGPoint(
            x: displayFrame.minX + displayLocalXFromLeft,
            y: displayFrame.maxY - displayLocalYFromTop
        )
    }

    // The inverse: an AppKit global screen point to the screenshot pixel showing it, for
    // telling the agent where a circled region is in the screenshot it sees.
    public func screenshotPixelLocation(forGlobalAppKitLocation globalAppKitLocation: CGPoint) -> CGPoint {
        let clampedGlobalX = min(max(globalAppKitLocation.x, displayFrame.minX), displayFrame.maxX)
        let clampedGlobalY = min(max(globalAppKitLocation.y, displayFrame.minY), displayFrame.maxY)
        let displayLocalXFromLeft = clampedGlobalX - displayFrame.minX
        let displayLocalYFromTop = displayFrame.maxY - clampedGlobalY
        return CGPoint(
            x: displayLocalXFromLeft * screenshotPixelsPerDisplayPointHorizontally,
            y: displayLocalYFromTop * screenshotPixelsPerDisplayPointVertically
        )
    }

    // An AppKit global rectangle as the screenshot pixel rectangle showing its part on
    // this display (top-left origin), or nil when it doesn't touch the display at all.
    public func screenshotPixelRect(forGlobalAppKitRect globalAppKitRect: CGRect) -> CGRect? {
        let partOnDisplay = globalAppKitRect.intersection(displayFrame)
        guard !partOnDisplay.isNull, partOnDisplay.width > 0, partOnDisplay.height > 0 else { return nil }
        // The rectangle's top-left corner in AppKit is (minX, maxY).
        let topLeftPixel = screenshotPixelLocation(forGlobalAppKitLocation: CGPoint(x: partOnDisplay.minX, y: partOnDisplay.maxY))
        let bottomRightPixel = screenshotPixelLocation(forGlobalAppKitLocation: CGPoint(x: partOnDisplay.maxX, y: partOnDisplay.minY))
        return CGRect(
            x: topLeftPixel.x,
            y: topLeftPixel.y,
            width: bottomRightPixel.x - topLeftPixel.x,
            height: bottomRightPixel.y - topLeftPixel.y
        )
    }
}

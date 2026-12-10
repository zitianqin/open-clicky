import CoreGraphics
import Testing
@testable import OpenClickyCore

struct ScreenshotCoordinateMappingTests {
    // A 14-inch MacBook Pro's built-in display (1512×982 points at 2x), screenshot at 1280 px.
    private let retinaMapping = ScreenshotCoordinateMapping(
        displayFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        screenshotWidthInPixels: 1280,
        screenshotHeightInPixels: 831
    )
    // A scaled external display (2560×1440 points) to the left of and above the main one,
    // so its origin is negative in x and positive in y.
    private let scaledSecondaryMapping = ScreenshotCoordinateMapping(
        displayFrame: CGRect(x: -2560, y: 200, width: 2560, height: 1440),
        screenshotWidthInPixels: 1280,
        screenshotHeightInPixels: 720
    )

    private func expectClose(_ actual: CGPoint, _ expected: CGPoint, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(abs(actual.x - expected.x) < 1e-9 && abs(actual.y - expected.y) < 1e-9, "\(actual) != \(expected)", sourceLocation: sourceLocation)
    }

    // The values the app's own conversion gave before it moved here.
    @Test func screenshotPixelToGlobalMatchesTheAppsConversion() {
        expectClose(retinaMapping.globalAppKitLocation(forScreenshotPixel: CGPoint(x: 0, y: 0)), CGPoint(x: 0, y: 982))
        expectClose(retinaMapping.globalAppKitLocation(forScreenshotPixel: CGPoint(x: 1280, y: 831)), CGPoint(x: 1512, y: 0))
        expectClose(retinaMapping.globalAppKitLocation(forScreenshotPixel: CGPoint(x: 640, y: 415.5)), CGPoint(x: 756, y: 491))
        expectClose(scaledSecondaryMapping.globalAppKitLocation(forScreenshotPixel: CGPoint(x: 0, y: 0)), CGPoint(x: -2560, y: 1640))
        expectClose(scaledSecondaryMapping.globalAppKitLocation(forScreenshotPixel: CGPoint(x: 640, y: 360)), CGPoint(x: -1280, y: 920))
    }

    @Test func pixelToGlobalAndBackRoundTrips() {
        let screenshotPixels = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 123.5, y: 456.25), CGPoint(x: 1280, y: 720), CGPoint(x: 999, y: 3)]
        for mapping in [retinaMapping, scaledSecondaryMapping] {
            for screenshotPixel in screenshotPixels where screenshotPixel.y <= CGFloat(mapping.screenshotHeightInPixels) {
                let globalLocation = mapping.globalAppKitLocation(forScreenshotPixel: screenshotPixel)
                expectClose(mapping.screenshotPixelLocation(forGlobalAppKitLocation: globalLocation), screenshotPixel)
            }
        }
        let globalLocation = CGPoint(x: -100.75, y: 1000.5)
        expectClose(scaledSecondaryMapping.globalAppKitLocation(forScreenshotPixel: scaledSecondaryMapping.screenshotPixelLocation(forGlobalAppKitLocation: globalLocation)), globalLocation)
    }

    @Test func locationsOffTheDisplayAreClamped() {
        expectClose(retinaMapping.globalAppKitLocation(forScreenshotPixel: CGPoint(x: -40, y: 5000)), CGPoint(x: 0, y: 0))
        expectClose(retinaMapping.screenshotPixelLocation(forGlobalAppKitLocation: CGPoint(x: 2000, y: -50)), CGPoint(x: 1280, y: 831))
    }

    @Test func rectangleIsClippedToTheDisplayInScreenshotPixels() throws {
        // Top-left quarter of the retina display, and a rectangle hanging off its right edge.
        let topLeftQuarter = try #require(retinaMapping.screenshotPixelRect(forGlobalAppKitRect: CGRect(x: 0, y: 491, width: 756, height: 491)))
        #expect(abs(topLeftQuarter.minX) < 1e-9 && abs(topLeftQuarter.minY) < 1e-9)
        #expect(abs(topLeftQuarter.width - 640) < 1e-9 && abs(topLeftQuarter.height - 415.5) < 1e-9)
        let hangingOff = try #require(retinaMapping.screenshotPixelRect(forGlobalAppKitRect: CGRect(x: 1412, y: 0, width: 300, height: 100)))
        #expect(abs(hangingOff.maxX - 1280) < 1e-9 && abs(hangingOff.maxY - 831) < 1e-9)
        #expect(retinaMapping.screenshotPixelRect(forGlobalAppKitRect: CGRect(x: -500, y: 0, width: 100, height: 100)) == nil)
    }
}

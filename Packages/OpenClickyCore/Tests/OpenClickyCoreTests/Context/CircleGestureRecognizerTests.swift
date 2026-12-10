import CoreGraphics
import Foundation
import Testing
@testable import OpenClickyCore

// Synthetic traces until real ones are recorded (spike R10), sampled about as densely as
// mouse events arrive (a point every few points of travel).
struct CircleGestureRecognizerTests {
    private func recognizer(from points: [CGPoint]) -> CircleGestureRecognizer {
        var recognizer = CircleGestureRecognizer()
        for point in points {
            recognizer.append(point)
        }
        return recognizer
    }

    private func circle(center: CGPoint, radius: CGFloat, fromAngle startAngle: CGFloat = 0, sweep: CGFloat = 2 * .pi, pointCount: Int = 120) -> [CGPoint] {
        (0...pointCount).map { pointIndex in
            let angle = startAngle + sweep * CGFloat(pointIndex) / CGFloat(pointCount)
            return CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
        }
    }

    // A deterministic wobble, so the jitter test is the same on every run.
    private struct Wobble: RandomNumberGenerator {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
    }

    @Test func aCircleWithASmallOvershootIsRecognized() throws {
        let center = CGPoint(x: 500, y: 500)
        let loop = try #require(recognizer(from: circle(center: center, radius: 80, sweep: 2.15 * .pi)).lastClosedLoop())
        #expect(CircleGestureRecognizer.distance(loop.centroid, center) < 4)
        #expect(abs(loop.boundingBox.width - 160) < 6 && abs(loop.boundingBox.height - 160) < 6)
    }

    // People rarely close the circle exactly; a gap of a sixth of its size still counts.
    @Test func aCircleEndingShortOfItsStartIsRecognized() throws {
        let center = CGPoint(x: 300, y: 300)
        let loop = try #require(recognizer(from: circle(center: center, radius: 90, sweep: 1.93 * .pi)).lastClosedLoop())
        #expect(CircleGestureRecognizer.distance(loop.centroid, center) < 8)
    }

    @Test func aCOrAUIsNotALoop() {
        #expect(recognizer(from: circle(center: CGPoint(x: 300, y: 300), radius: 90, sweep: 1.5 * .pi)).lastClosedLoop() == nil)
        #expect(recognizer(from: circle(center: CGPoint(x: 300, y: 300), radius: 90, sweep: .pi)).lastClosedLoop() == nil)
    }

    @Test func aLoopTooSmallToBeRoundSomethingIsIgnored() {
        #expect(recognizer(from: circle(center: CGPoint(x: 300, y: 300), radius: 12, sweep: 2.2 * .pi, pointCount: 30)).lastClosedLoop() == nil)
    }

    // A figure eight (Gerono's lemniscate, stretched so its lobes cross at a slant) gives
    // its second lobe, the last loop drawn.
    @Test func aFigureEightGivesItsLastLoop() throws {
        let center = CGPoint(x: 800, y: 400)
        let lobeHalfWidth: CGFloat = 150
        let pointCount = 240
        let figureEight = (0...pointCount).map { pointIndex in
            let parameter = 2 * CGFloat.pi * CGFloat(pointIndex) / CGFloat(pointCount) + 0.05
            return CGPoint(x: center.x + lobeHalfWidth * sin(parameter), y: center.y + 2 * lobeHalfWidth * sin(parameter) * cos(parameter))
        }
        let loop = try #require(recognizer(from: figureEight).lastClosedLoop())
        // The first lobe is on the right (sin > 0 first), the second on the left.
        #expect(loop.centroid.x < center.x - 40)
        // At most the few points drawn past the crossing before the release.
        #expect(loop.boundingBox.maxX <= center.x + 10)
    }

    // Two laps, the second inside the first: the second one counts.
    @Test func twoLapsGiveTheSecond() throws {
        let firstLap = circle(center: CGPoint(x: 400, y: 400), radius: 100, sweep: 2.1 * .pi)
        let secondLap = circle(center: CGPoint(x: 420, y: 400), radius: 60, fromAngle: 0.1 * .pi, sweep: 2.2 * .pi)
        let loop = try #require(recognizer(from: firstLap + secondLap).lastClosedLoop())
        #expect(CircleGestureRecognizer.distance(loop.centroid, CGPoint(x: 420, y: 400)) < 10)
    }

    @Test func aStraightSwipeIsNotALoop() {
        let swipe = (0...200).map { pointIndex in
            CGPoint(x: 100 + 6 * CGFloat(pointIndex), y: 300 + 3 * sin(CGFloat(pointIndex) / 5))
        }
        let swipeRecognizer = recognizer(from: swipe)
        #expect(swipeRecognizer.lastClosedLoop() == nil)
        #expect(swipeRecognizer.isLongEnoughToDraw)
    }

    // A hand resting on the mouse while the user talks: many tiny moves round one spot.
    @Test func aJitteryHoldIsNotALoopAndDrawsNothing() {
        var wobble = Wobble()
        let jitter = (0..<600).map { _ in
            CGPoint(x: 700 + CGFloat.random(in: -6...6, using: &wobble), y: 450 + CGFloat.random(in: -6...6, using: &wobble))
        }
        let jitterRecognizer = recognizer(from: jitter)
        #expect(jitterRecognizer.lastClosedLoop() == nil)
        #expect(!jitterRecognizer.isLongEnoughToDraw)
    }

    @Test func pointsCloserThanTheSpacingAreDroppedAndTheOldestBeyondTheCap() {
        var spacingRecognizer = CircleGestureRecognizer()
        spacingRecognizer.append(CGPoint(x: 0, y: 0))
        spacingRecognizer.append(CGPoint(x: 0.5, y: 0.5))
        #expect(spacingRecognizer.points.count == 1)

        var capRecognizer = CircleGestureRecognizer()
        for pointIndex in 0..<(CircleGestureRecognizer.maximumKeptPointCount + 50) {
            capRecognizer.append(CGPoint(x: CGFloat(pointIndex) * 3, y: 0))
        }
        #expect(capRecognizer.points.count == CircleGestureRecognizer.maximumKeptPointCount)
        #expect(capRecognizer.points.first == CGPoint(x: 150, y: 0))
    }

    // A loop straddling two side-by-side screens belongs to the screen holding its
    // centroid, and its box is clipped to that screen.
    @Test func aLoopAcrossTwoScreensIsPlacedOnTheScreenHoldingItsCentroid() throws {
        let screenFrames = [CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 1512, y: 0, width: 1920, height: 1080)]
        let mostlyOnFirst = try #require(recognizer(from: circle(center: CGPoint(x: 1490, y: 500), radius: 60, sweep: 2.1 * .pi)).lastClosedLoop())
        let firstPlacement = try #require(mostlyOnFirst.placement(amongScreenFrames: screenFrames))
        #expect(firstPlacement.screenIndex == 0)
        #expect(firstPlacement.boundingBoxOnScreen.maxX == 1512)

        let mostlyOnSecond = try #require(recognizer(from: circle(center: CGPoint(x: 1540, y: 500), radius: 60, sweep: 2.1 * .pi)).lastClosedLoop())
        let secondPlacement = try #require(mostlyOnSecond.placement(amongScreenFrames: screenFrames))
        #expect(secondPlacement.screenIndex == 1)
        #expect(secondPlacement.boundingBoxOnScreen.minX == 1512)

        // Drawn round the gap between two screens that don't touch: nothing to crop.
        let apartScreenFrames = [CGRect(x: 0, y: 0, width: 1000, height: 800), CGRect(x: 1200, y: 0, width: 1000, height: 800)]
        let roundTheGap = try #require(recognizer(from: circle(center: CGPoint(x: 1100, y: 400), radius: 90, sweep: 2.1 * .pi)).lastClosedLoop())
        #expect(roundTheGap.placement(amongScreenFrames: apartScreenFrames) == nil)
    }
}

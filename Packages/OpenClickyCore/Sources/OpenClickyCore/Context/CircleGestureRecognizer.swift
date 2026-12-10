import CoreGraphics
import Foundation

// "Circle to ask": while push to talk is held, the pointer's path is collected here, and at
// the release the last loop the user drew round something becomes the circled region.
// Pure: the app feeds it pointer locations in AppKit's global coordinates (points, origin
// bottom left of the main screen) from its mouse monitor, and reads the result.
//
// A loop counts when
// - the path closes on itself: a later segment crosses an earlier one, or a point comes
//   back within `maximumClosureGapFractionOfLoopSize` of the loop's size of an earlier
//   point (people rarely close a circle exactly);
// - the path between the two ends turns at least `minimumLoopTurningAngle`;
// - the enclosed area is at least `minimumLoopAreaInSquarePoints`.
// Of all such loops, the one that closed last wins (a figure eight gives its second lobe,
// two laps give the second lap), and of the loops closing at that point the tightest.
//
// The thresholds are first values chosen from the shapes below; they will be tuned against
// pointer traces recorded on real presses (spike R10), which also become test fixtures.
public struct CircleGestureRecognizer: Sendable {
    // Points closer than this to the last kept point are dropped. Mouse events arrive at
    // the display's refresh rate or faster, so a slow-moving pointer reports many points a
    // fraction of a point apart; they add nothing to a loop's shape, only work, and
    // sub-two-point tremor never becomes part of the path.
    static let minimumPointSpacingInPoints: CGFloat = 2
    // The newest points kept. At the spacing above that is at least 4,000 points of path,
    // more than one lap round a whole laptop screen (a 900-point circle is about 2,800 points
    // round), and the loop that counts is the last one, so dropping the oldest never loses
    // it. It also bounds the release-time search, which compares every pair of points.
    static let maximumKeptPointCount = 2_000
    // The trail is drawn only once the path spans more than this (its bounding box's larger
    // side), so the drift and wobble of a hand resting on the mouse while the keys are held
    // and the user talks draws nothing, however long it goes on. A span, not a path length:
    // a wobble's path grows without bound while it stays in one place.
    static let minimumTrailSpanToDrawInPoints: CGFloat = 40
    // A deliberate loop whose ends cross at a right angle turns 270° between the crossings;
    // one closed end to end turns nearly 360°. A hook, a "C" or a zigzag turns less.
    static let minimumLoopTurningAngle: CGFloat = 1.5 * .pi
    // About a circle 36 points across: the smallest loop drawn round a toolbar-sized button
    // with some margin. A resting hand's wobble encloses far less.
    static let minimumLoopAreaInSquarePoints: CGFloat = 1_000
    // How far apart a loop's two ends may stay, as a fraction of the loop's larger side, and
    // still count as closed: a quarter leaves room for a hurried circle and still refuses a
    // "C" or a "U", whose gap is about as wide as the shape.
    static let maximumClosureGapFractionOfLoopSize: CGFloat = 0.25

    public private(set) var points: [CGPoint] = []
    // Every point appended, the oldest dropped ones included.
    private var spanBoundingBox: CGRect?

    public init() {}

    // Called for each pointer location while the shortcut is held, in order.
    public mutating func append(_ globalAppKitLocation: CGPoint) {
        if let lastKeptPoint = points.last {
            guard Self.distance(lastKeptPoint, globalAppKitLocation) >= Self.minimumPointSpacingInPoints else { return }
        }
        let pointRect = CGRect(origin: globalAppKitLocation, size: .zero)
        spanBoundingBox = spanBoundingBox?.union(pointRect) ?? pointRect
        points.append(globalAppKitLocation)
        if points.count > Self.maximumKeptPointCount {
            points.removeFirst(points.count - Self.maximumKeptPointCount)
        }
    }

    // Whether the overlay should draw the trail yet.
    public var isLongEnoughToDraw: Bool {
        guard let spanBoundingBox else { return false }
        return max(spanBoundingBox.width, spanBoundingBox.height) > Self.minimumTrailSpanToDrawInPoints
    }

    // The last loop drawn, or nil when the path holds none (a straight swipe, a hook, a
    // wobble). Compares every pair of points, so call it once, at the release.
    public func lastClosedLoop() -> CircledLoop? {
        let pointCount = points.count
        guard pointCount >= 4 else { return nil }
        let pathSums = PathPrefixSums(points: points)

        // Walk the loop's closing point back from the newest; the first valid loop found
        // closes last. At each closing point, the tightest loop is tried first.
        for closingIndex in stride(from: pointCount - 1, through: 3, by: -1) {
            if let crossingLoop = tightestValidCrossingLoop(closingSegmentEndIndex: closingIndex, pathSums: pathSums) {
                return crossingLoop
            }
            if let nearClosureLoop = tightestValidNearClosureLoop(closingPointIndex: closingIndex, pathSums: pathSums) {
                return nearClosureLoop
            }
        }
        return nil
    }

    // A loop closed by the segment ending at `closingSegmentEndIndex` crossing an earlier,
    // non-adjacent segment. The loop runs from the crossing, along the path, back to it.
    private func tightestValidCrossingLoop(closingSegmentEndIndex: Int, pathSums: PathPrefixSums) -> CircledLoop? {
        let closingSegmentStart = points[closingSegmentEndIndex - 1]
        let closingSegmentEnd = points[closingSegmentEndIndex]
        for earlierSegmentStartIndex in stride(from: closingSegmentEndIndex - 3, through: 0, by: -1) {
            guard let crossingPoint = Self.intersection(
                ofSegmentFrom: points[earlierSegmentStartIndex], to: points[earlierSegmentStartIndex + 1],
                withSegmentFrom: closingSegmentStart, to: closingSegmentEnd
            ) else { continue }
            let firstLoopPointIndex = earlierSegmentStartIndex + 1
            let lastLoopPointIndex = closingSegmentEndIndex - 1
            // Turns at the path's own points between the crossings; the crossing corner,
            // which a loop closing at a slant doesn't turn through, isn't counted.
            let turningAngle = pathSums.turningAngle(atPointsFrom: firstLoopPointIndex, through: lastLoopPointIndex)
            let doubledSignedArea = pathSums.doubledSignedAreaOfEdges(from: firstLoopPointIndex, through: lastLoopPointIndex)
                + Self.crossProduct(crossingPoint, points[firstLoopPointIndex])
                + Self.crossProduct(points[lastLoopPointIndex], crossingPoint)
            guard Self.isValidLoop(turningAngle: turningAngle, doubledSignedArea: doubledSignedArea) else { continue }
            return CircledLoop(polygon: [crossingPoint] + points[firstLoopPointIndex...lastLoopPointIndex])
        }
        return nil
    }

    // A loop closed by the point at `closingPointIndex` coming back near an earlier point.
    private func tightestValidNearClosureLoop(closingPointIndex: Int, pathSums: PathPrefixSums) -> CircledLoop? {
        let closingPoint = points[closingPointIndex]
        var loopBoundingBox = CGRect(origin: closingPoint, size: .zero)
        for intermediateIndex in stride(from: closingPointIndex - 1, through: closingPointIndex - 2, by: -1) {
            loopBoundingBox = loopBoundingBox.union(CGRect(origin: points[intermediateIndex], size: .zero))
        }
        for loopStartIndex in stride(from: closingPointIndex - 3, through: 0, by: -1) {
            loopBoundingBox = loopBoundingBox.union(CGRect(origin: points[loopStartIndex], size: .zero))
            let loopSize = max(loopBoundingBox.width, loopBoundingBox.height)
            guard Self.distance(points[loopStartIndex], closingPoint) <= Self.maximumClosureGapFractionOfLoopSize * loopSize else { continue }
            let turningAngle = pathSums.turningAngle(atPointsFrom: loopStartIndex + 1, through: closingPointIndex - 1)
            let doubledSignedArea = pathSums.doubledSignedAreaOfEdges(from: loopStartIndex, through: closingPointIndex)
                + Self.crossProduct(closingPoint, points[loopStartIndex])
            guard Self.isValidLoop(turningAngle: turningAngle, doubledSignedArea: doubledSignedArea) else { continue }
            return CircledLoop(polygon: Array(points[loopStartIndex...closingPointIndex]))
        }
        return nil
    }

    private static func isValidLoop(turningAngle: CGFloat, doubledSignedArea: CGFloat) -> Bool {
        abs(turningAngle) >= minimumLoopTurningAngle && abs(doubledSignedArea) / 2 >= minimumLoopAreaInSquarePoints
    }

    static func distance(_ firstPoint: CGPoint, _ secondPoint: CGPoint) -> CGFloat {
        hypot(secondPoint.x - firstPoint.x, secondPoint.y - firstPoint.y)
    }

    static func crossProduct(_ firstPoint: CGPoint, _ secondPoint: CGPoint) -> CGFloat {
        firstPoint.x * secondPoint.y - firstPoint.y * secondPoint.x
    }

    // Where two segments cross, or nil when they don't (parallel ones never count).
    static func intersection(ofSegmentFrom firstStart: CGPoint, to firstEnd: CGPoint, withSegmentFrom secondStart: CGPoint, to secondEnd: CGPoint) -> CGPoint? {
        let firstDirection = CGPoint(x: firstEnd.x - firstStart.x, y: firstEnd.y - firstStart.y)
        let secondDirection = CGPoint(x: secondEnd.x - secondStart.x, y: secondEnd.y - secondStart.y)
        let denominator = crossProduct(firstDirection, secondDirection)
        guard denominator != 0 else { return nil }
        let startOffset = CGPoint(x: secondStart.x - firstStart.x, y: secondStart.y - firstStart.y)
        let positionAlongFirst = crossProduct(startOffset, secondDirection) / denominator
        let positionAlongSecond = crossProduct(startOffset, firstDirection) / denominator
        guard (0...1).contains(positionAlongFirst), (0...1).contains(positionAlongSecond) else { return nil }
        return CGPoint(x: firstStart.x + positionAlongFirst * firstDirection.x, y: firstStart.y + positionAlongFirst * firstDirection.y)
    }
}

// Running sums over the path, so each candidate loop's turning and area cost O(1) instead
// of a walk round the loop.
private struct PathPrefixSums {
    // `turningPrefix[index]`: the signed turn at every point from 1 through `index`.
    private let turningPrefix: [CGFloat]
    // `crossPrefix[index]`: the cross products of the edges from point 0 to point `index`.
    private let crossPrefix: [CGFloat]

    init(points: [CGPoint]) {
        var turningPrefix = [CGFloat](repeating: 0, count: points.count)
        for pointIndex in 1..<max(points.count - 1, 1) {
            let incoming = CGPoint(x: points[pointIndex].x - points[pointIndex - 1].x, y: points[pointIndex].y - points[pointIndex - 1].y)
            let outgoing = CGPoint(x: points[pointIndex + 1].x - points[pointIndex].x, y: points[pointIndex + 1].y - points[pointIndex].y)
            let signedTurn = atan2(
                CircleGestureRecognizer.crossProduct(incoming, outgoing),
                incoming.x * outgoing.x + incoming.y * outgoing.y
            )
            turningPrefix[pointIndex] = turningPrefix[pointIndex - 1] + signedTurn
        }
        if points.count >= 2 {
            turningPrefix[points.count - 1] = turningPrefix[points.count - 2]
        }
        var crossPrefix = [CGFloat](repeating: 0, count: points.count)
        for pointIndex in 1..<points.count {
            crossPrefix[pointIndex] = crossPrefix[pointIndex - 1] + CircleGestureRecognizer.crossProduct(points[pointIndex - 1], points[pointIndex])
        }
        self.turningPrefix = turningPrefix
        self.crossPrefix = crossPrefix
    }

    // The summed signed turn at each point from `firstIndex` through `lastIndex`.
    func turningAngle(atPointsFrom firstIndex: Int, through lastIndex: Int) -> CGFloat {
        guard lastIndex >= firstIndex else { return 0 }
        return turningPrefix[lastIndex] - turningPrefix[firstIndex - 1]
    }

    // Twice the shoelace sum of the path's edges from point `firstIndex` to `lastIndex`.
    func doubledSignedAreaOfEdges(from firstIndex: Int, through lastIndex: Int) -> CGFloat {
        crossPrefix[lastIndex] - crossPrefix[firstIndex]
    }
}

// A loop the user drew, in AppKit global coordinates.
public struct CircledLoop: Hashable, Sendable {
    public let polygon: [CGPoint]

    public var boundingBox: CGRect {
        polygon.dropFirst().reduce(CGRect(origin: polygon[0], size: .zero)) { box, point in
            box.union(CGRect(origin: point, size: .zero))
        }
    }

    // The area centroid: what the loop is round, even when its outline bulges to one side.
    // Falls back to the box's centre for a degenerate outline with no area.
    public var centroid: CGPoint {
        var doubledArea: CGFloat = 0
        var weightedX: CGFloat = 0
        var weightedY: CGFloat = 0
        for (pointIndex, point) in polygon.enumerated() {
            let nextPoint = polygon[(pointIndex + 1) % polygon.count]
            let edgeCross = CircleGestureRecognizer.crossProduct(point, nextPoint)
            doubledArea += edgeCross
            weightedX += (point.x + nextPoint.x) * edgeCross
            weightedY += (point.y + nextPoint.y) * edgeCross
        }
        guard doubledArea != 0 else { return CGPoint(x: boundingBox.midX, y: boundingBox.midY) }
        return CGPoint(x: weightedX / (3 * doubledArea), y: weightedY / (3 * doubledArea))
    }

    // The screen the loop is about (the one holding its centroid) and the loop's box
    // clipped to it. Nil when the centroid is on no screen (a loop drawn round the gap
    // between two displays): there is nothing to crop, so no region is sent.
    public func placement(amongScreenFrames screenFrames: [CGRect]) -> CircledLoopPlacement? {
        let loopCentroid = centroid
        guard let screenIndex = screenFrames.firstIndex(where: { $0.contains(loopCentroid) }) else { return nil }
        let boundingBoxOnScreen = boundingBox.intersection(screenFrames[screenIndex])
        guard !boundingBoxOnScreen.isNull else { return nil }
        return CircledLoopPlacement(screenIndex: screenIndex, boundingBoxOnScreen: boundingBoxOnScreen)
    }
}

public struct CircledLoopPlacement: Hashable, Sendable {
    public let screenIndex: Int
    public let boundingBoxOnScreen: CGRect
}

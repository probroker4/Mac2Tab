import Foundation

/// A position on the display, 0...1 on each axis, origin top-left.
public struct NormalizedPoint: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// What the Mac should do with its pointer in response to tablet touches.
public enum PointerAction: Equatable, Sendable {
    /// Move the cursor without pressing anything.
    case move(NormalizedPoint)
    case down(NormalizedPoint)
    case drag(NormalizedPoint)
    case up(NormalizedPoint)
    /// Scroll by this many display points. Content follows the fingers:
    /// positive `dy` means the fingers moved down.
    case scroll(dx: Double, dy: Double)
    case rightClick(NormalizedPoint)
}

/// Turns raw touch snapshots into mouse-like actions.
///
/// - One finger: tap is a click, moving past the slop radius is a press-and-drag.
///   The press is deferred until the finger moves or lifts, so that landing a
///   second finger to scroll never produces a stray click.
/// - Two fingers: moving scrolls; a quick two-finger tap is a right click.
/// - Three or more fingers are treated like two.
public struct TouchMapper: Sendable {
    /// Display size in points, used to turn normalized motion into distances.
    public var displayWidth: Double
    public var displayHeight: Double
    /// How far a finger may wander (in points) and still count as a tap.
    public var slop: Double = 10
    /// Longest two-finger tap that still counts as a right click.
    public var rightClickMillis: UInt32 = 350

    private enum State: Equatable {
        case idle
        case pending(id: UInt8, start: NormalizedPoint)
        case dragging(id: UInt8, last: NormalizedPoint)
        case scrolling(fingers: Int, centroid: NormalizedPoint, origin: NormalizedPoint, startTime: UInt32, travelled: Double)
    }

    private var state: State = .idle

    public init(displayWidth: Double, displayHeight: Double) {
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
    }

    /// True while a mouse button is being held down on the Mac.
    public var isButtonDown: Bool {
        if case .dragging = state { return true }
        return false
    }

    /// Releases anything held, for use when the link drops mid-gesture.
    public mutating func reset() -> [PointerAction] {
        defer { state = .idle }
        if case .dragging(_, let last) = state { return [.up(last)] }
        return []
    }

    public mutating func handle(_ touch: Touch) -> [PointerAction] {
        let points = touch.pointers.map { (id: $0.id, point: Self.normalize($0)) }
        let cancelled = touch.action == .cancel

        switch state {
        case .idle:
            if points.count == 1 {
                state = .pending(id: points[0].id, start: points[0].point)
                return [.move(points[0].point)]
            }
            if points.count >= 2 {
                return [.move(beginScroll(points.map(\.point), time: touch.timeMillis))]
            }
            return []

        case .pending(let id, let start):
            if points.isEmpty {
                state = .idle
                return cancelled ? [] : [.down(start), .up(start)]
            }
            if points.count >= 2 {
                return [.move(beginScroll(points.map(\.point), time: touch.timeMillis))]
            }
            guard points[0].id == id else {
                state = .pending(id: points[0].id, start: points[0].point)
                return [.move(points[0].point)]
            }
            let current = points[0].point
            if distance(start, current) > slop {
                state = .dragging(id: id, last: current)
                return [.down(start), .drag(current)]
            }
            return []

        case .dragging(let id, let last):
            if points.isEmpty {
                state = .idle
                return [.up(last)]
            }
            if points.count >= 2 {
                return [.up(last), .move(beginScroll(points.map(\.point), time: touch.timeMillis))]
            }
            guard points[0].id == id else {
                // The dragging finger was swapped for another: end the drag where it was.
                state = .pending(id: points[0].id, start: points[0].point)
                return [.up(last), .move(points[0].point)]
            }
            let current = points[0].point
            state = .dragging(id: id, last: current)
            return current == last ? [] : [.drag(current)]

        case .scrolling(let fingers, let centroid, let origin, let startTime, let travelled):
            if points.isEmpty {
                state = .idle
                let quick = touch.timeMillis &- startTime <= rightClickMillis
                if !cancelled, quick, travelled <= slop {
                    return [.rightClick(origin)]
                }
                return []
            }
            let current = Self.centroid(points.map(\.point))
            if points.count != fingers {
                // A finger joined or left: re-anchor so the centroid jump is not read as motion.
                state = .scrolling(fingers: points.count, centroid: current, origin: origin, startTime: startTime, travelled: travelled)
                return []
            }
            guard points.count >= 2 else {
                // One finger left over after a scroll: wait for it to lift, do not start a drag.
                return []
            }
            let dx = (current.x - centroid.x) * displayWidth
            let dy = (current.y - centroid.y) * displayHeight
            state = .scrolling(
                fingers: fingers, centroid: current, origin: origin, startTime: startTime,
                travelled: travelled + (dx * dx + dy * dy).squareRoot())
            return dx == 0 && dy == 0 ? [] : [.scroll(dx: dx, dy: dy)]
        }
    }

    /// Enters scrolling and returns the centroid, where the cursor should sit so
    /// the scroll lands on whatever is under the fingers.
    private mutating func beginScroll(_ points: [NormalizedPoint], time: UInt32) -> NormalizedPoint {
        let center = Self.centroid(points)
        state = .scrolling(fingers: points.count, centroid: center, origin: center, startTime: time, travelled: 0)
        return center
    }

    private func distance(_ a: NormalizedPoint, _ b: NormalizedPoint) -> Double {
        let dx = (a.x - b.x) * displayWidth
        let dy = (a.y - b.y) * displayHeight
        return (dx * dx + dy * dy).squareRoot()
    }

    private static func normalize(_ pointer: Pointer) -> NormalizedPoint {
        NormalizedPoint(x: Double(pointer.x) / 65535, y: Double(pointer.y) / 65535)
    }

    private static func centroid(_ points: [NormalizedPoint]) -> NormalizedPoint {
        let count = Double(points.count)
        return NormalizedPoint(
            x: points.reduce(0) { $0 + $1.x } / count,
            y: points.reduce(0) { $0 + $1.y } / count)
    }
}

import CoreGraphics
import ExtendCore
import Foundation

/// Receives the pointer actions derived from tablet touches.
public protocol PointerSink: AnyObject {
    func perform(_ action: PointerAction)
}

public enum Permissions {
    /// Screen Recording: needed to capture the virtual display.
    public static var canCaptureScreen: Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult
    public static func requestScreenCapture() -> Bool { CGRequestScreenCaptureAccess() }

    /// Accessibility: needed to turn tablet touches into mouse events.
    public static var canPostEvents: Bool { CGPreflightPostEventAccess() }

    @discardableResult
    public static func requestPostEvents() -> Bool { CGRequestPostEventAccess() }
}

/// Posts real mouse and scroll events at positions on one display.
public final class CGEventPointerSink: PointerSink {
    private let displayID: CGDirectDisplayID
    private let source = CGEventSource(stateID: .hidSystemState)
    private var clickCount: Int64 = 1
    private var lastDownTime: TimeInterval = 0
    private var lastDownPoint = CGPoint.zero
    private var scrollRemainderX = 0.0
    private var scrollRemainderY = 0.0

    /// Longest gap between presses that still chains into a double click.
    public var doubleClickInterval: TimeInterval = 0.5
    /// How far apart (in points) two presses may be and still chain.
    public var doubleClickDistance: CGFloat = 12

    public init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
    }

    public func perform(_ action: PointerAction) {
        switch action {
        case .move(let point):
            post(.mouseMoved, at: global(point), button: .left)

        case .down(let point):
            let location = global(point)
            let now = ProcessInfo.processInfo.systemUptime
            let near = hypot(location.x - lastDownPoint.x, location.y - lastDownPoint.y) <= doubleClickDistance
            clickCount = (now - lastDownTime <= doubleClickInterval && near) ? clickCount + 1 : 1
            lastDownTime = now
            lastDownPoint = location
            post(.leftMouseDown, at: location, button: .left, clickState: clickCount)

        case .drag(let point):
            post(.leftMouseDragged, at: global(point), button: .left, clickState: clickCount)

        case .up(let point):
            post(.leftMouseUp, at: global(point), button: .left, clickState: clickCount)

        case .rightClick(let point):
            let location = global(point)
            post(.rightMouseDown, at: location, button: .right, clickState: 1)
            post(.rightMouseUp, at: location, button: .right, clickState: 1)

        case .scroll(let dx, let dy):
            // Scroll events carry whole pixels; keep the fraction for the next one.
            scrollRemainderX += dx
            scrollRemainderY += dy
            let wholeX = scrollRemainderX.rounded(.towardZero)
            let wholeY = scrollRemainderY.rounded(.towardZero)
            scrollRemainderX -= wholeX
            scrollRemainderY -= wholeY
            guard wholeX != 0 || wholeY != 0 else { return }
            // wheel1 is vertical (positive moves content down), wheel2 horizontal.
            CGEvent(
                scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                wheel1: Int32(clamping: Int(wholeY)), wheel2: Int32(clamping: Int(wholeX)), wheel3: 0
            )?.post(tap: .cghidEventTap)
        }
    }

    /// Converts a normalized display position to global desktop points. The
    /// bounds are read every time because the user can rearrange displays.
    private func global(_ point: NormalizedPoint) -> CGPoint {
        let bounds = CGDisplayBounds(displayID)
        let x = bounds.minX + CGFloat(min(max(point.x, 0), 1)) * bounds.width
        let y = bounds.minY + CGFloat(min(max(point.y, 0), 1)) * bounds.height
        // Keep the cursor on this display: the far edges belong to its neighbours.
        return CGPoint(x: min(x, bounds.maxX - 1), y: min(y, bounds.maxY - 1))
    }

    private func post(_ type: CGEventType, at location: CGPoint, button: CGMouseButton, clickState: Int64? = nil) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location, mouseButton: button) else { return }
        if let clickState { event.setIntegerValueField(.mouseEventClickState, value: clickState) }
        event.post(tap: .cghidEventTap)
    }
}

/// Records actions instead of performing them. For tests and probes.
public final class RecordingPointerSink: PointerSink, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [PointerAction] = []

    public init() {}

    public func perform(_ action: PointerAction) {
        lock.lock()
        recorded.append(action)
        lock.unlock()
    }

    public var actions: [PointerAction] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

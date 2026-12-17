import CVirtualDisplay
import CoreGraphics
import ExtendCore
import Foundation

public enum VirtualDisplayError: Error, CustomStringConvertible {
    case creationFailed
    case settingsRejected
    case neverCameOnline

    public var description: String {
        switch self {
        case .creationFailed:
            return "macOS refused to create a virtual display (the private CGVirtualDisplay API may have changed in this macOS version)"
        case .settingsRejected:
            return "macOS rejected the virtual display's resolution"
        case .neverCameOnline:
            return "the virtual display was created but never came online"
        }
    }
}

public struct DisplayModeInfo: Equatable, Sendable {
    public var pointWidth: Int
    public var pointHeight: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
}

/// A display that exists only in software. macOS treats it like a plugged-in
/// monitor: it shows up in System Settings > Displays and windows can live on it.
/// The display disappears when this object is removed or freed.
public final class VirtualDisplay {
    public let displayID: CGDirectDisplayID
    public let geometry: DisplayGeometry
    private var display: CGVirtualDisplay?

    /// The serial number macOS sees for a display of this shape.
    ///
    /// macOS stores settings per display identity (vendor, product, serial). If
    /// a virtual display comes back under the same identity with a different
    /// size, it is left half-configured and can no longer be removed until the
    /// process exits (observed on macOS 27.3; `extendctl identity-probe`
    /// reproduces the sequence). So everything that shapes the display is
    /// folded into its serial: each tablet-and-resolution pair is its own
    /// "monitor", which also gives each one its own remembered arrangement.
    public static func identitySerial(base: UInt32, geometry: DisplayGeometry, refreshRate: Double) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        func mix(_ value: UInt32) {
            for shift in stride(from: 0, to: 32, by: 8) {
                hash ^= (value >> UInt32(shift)) & 0xff
                hash = hash &* 16_777_619
            }
        }
        mix(base)
        mix(UInt32(geometry.pointWidth))
        mix(UInt32(geometry.pointHeight))
        mix(UInt32(geometry.backingWidth))
        mix(UInt32(geometry.backingHeight))
        mix(geometry.hiDPI ? 1 : 0)
        mix(UInt32(max(geometry.widthMillimeters, 0).rounded()))
        mix(UInt32(max(geometry.heightMillimeters, 0).rounded()))
        mix(UInt32(max(refreshRate * 1000, 0).rounded()))
        return hash == 0 ? 1 : hash
    }

    /// - Parameter serial: a stable number per tablet, so macOS remembers the
    ///   arrangement (left/right of the Mac) for each device.
    public init(name: String, geometry: DisplayGeometry, serial: UInt32, refreshRate: Double = 60) throws {
        // The display lives exactly as long as the CGVirtualDisplay object. The
        // API returns autoreleased references, and the threads this runs on
        // (a command-line main thread, the long-lived controller thread) never
        // drain a pool on their own. Without this explicit pool a "removed"
        // display would stay on screen indefinitely.
        let display: CGVirtualDisplay = try autoreleasepool {
            let descriptor = CGVirtualDisplayDescriptor()
            descriptor.name = name
            descriptor.vendorID = 0x4558  // "EX"
            descriptor.productID = 0x5442  // "TB"
            descriptor.serialNum = Self.identitySerial(base: serial, geometry: geometry, refreshRate: refreshRate)
            descriptor.maxPixelsWide = UInt32(geometry.backingWidth)
            descriptor.maxPixelsHigh = UInt32(geometry.backingHeight)
            descriptor.sizeInMillimeters = CGSize(width: geometry.widthMillimeters, height: geometry.heightMillimeters)
            // sRGB primaries and D65 white point.
            descriptor.redPrimary = CGPoint(x: 0.64, y: 0.33)
            descriptor.greenPrimary = CGPoint(x: 0.30, y: 0.60)
            descriptor.bluePrimary = CGPoint(x: 0.15, y: 0.06)
            descriptor.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
            descriptor.queue = DispatchQueue.global(qos: .userInteractive)
            descriptor.terminationHandler = { _, _ in }

            guard let created = CGVirtualDisplay(descriptor: descriptor) else {
                throw VirtualDisplayError.creationFailed
            }
            let settings = CGVirtualDisplaySettings()
            settings.hiDPI = geometry.hiDPI ? 1 : 0
            settings.modes = [
                CGVirtualDisplayMode(
                    width: UInt(geometry.pointWidth), height: UInt(geometry.pointHeight), refreshRate: refreshRate)
            ]
            guard created.apply(settings) else {
                throw VirtualDisplayError.settingsRejected
            }
            return created
        }

        self.display = display
        self.displayID = display.displayID
        self.geometry = geometry

        let id = display.displayID
        guard Self.waitUntil(timeout: 3, { Displays.activeIDs.contains(id) }) else {
            remove()
            throw VirtualDisplayError.neverCameOnline
        }
        // The display exists for the whole system at this point, but this
        // process learns its modes a moment later (around a second for any
        // display after the first, and only while an AppKit event loop is
        // running). Selecting a mode before then silently does nothing, which
        // would leave a 1x display on the half-size mode macOS starts it in.
        _ = Self.waitUntil(timeout: 4) { CGDisplayCopyDisplayMode(id) != nil }
        autoreleasepool { selectPreferredMode() }
    }

    deinit {
        remove()
    }

    /// The mode macOS is actually using right now.
    public var currentMode: DisplayModeInfo? {
        guard display != nil, let mode = CGDisplayCopyDisplayMode(displayID) else { return nil }
        return DisplayModeInfo(
            pointWidth: mode.width, pointHeight: mode.height,
            pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight)
    }

    /// Position and size in the global desktop coordinate space, in points.
    public var bounds: CGRect { CGDisplayBounds(displayID) }

    /// Removes the display and waits briefly for macOS to drop it. Returns
    /// false if macOS still lists the display afterwards.
    @discardableResult
    public func remove() -> Bool {
        guard display != nil else { return true }
        autoreleasepool { display = nil }
        let id = displayID
        return Self.waitUntil(timeout: 3) { !Displays.activeIDs.contains(id) }
    }

    /// With `hiDPI` set, macOS offers each size as both a 1x and a 2x mode and
    /// does not always start on the 2x one. Pick the mode that matches the geometry.
    private func selectPreferredMode() {
        let wantedPixels = geometry.backingWidth
        if let current = currentMode,
           current.pointWidth == geometry.pointWidth, current.pointHeight == geometry.pointHeight,
           current.pixelWidth == wantedPixels {
            return
        }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
              let wanted = modes.first(where: {
                  $0.width == geometry.pointWidth && $0.height == geometry.pointHeight && $0.pixelWidth == wantedPixels
              })
        else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayWithDisplayMode(config, displayID, wanted, nil)
        if CGCompleteDisplayConfiguration(config, .forSession) != .success {
            CGCancelDisplayConfiguration(config)
            return
        }
        _ = Self.waitUntil(timeout: 2) { self.currentMode?.pixelWidth == wantedPixels }
    }

    private static func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return condition()
    }
}

/// Holds on to the virtual display for a short while after a session ends.
///
/// Removing a display makes macOS move its windows elsewhere, and creating it
/// again moves them back (sometimes not to the same places). A loose cable or
/// the tablet briefly switching apps should not do that, so the display
/// survives a grace period and is reused if the next session wants the same one.
public final class DisplayKeeper: @unchecked Sendable {
    private struct Key: Equatable {
        var geometry: DisplayGeometry
        var name: String
        var serial: UInt32
        var fps: Int
    }

    private let lock = NSLock()
    private let gracePeriod: TimeInterval
    private var display: VirtualDisplay?
    private var key: Key?
    private var pendingRemoval: DispatchWorkItem?

    public init(gracePeriod: TimeInterval = 10) {
        self.gracePeriod = gracePeriod
    }

    public func acquire(geometry: DisplayGeometry, configuration: SessionConfiguration, fps: Int) throws -> VirtualDisplay {
        lock.lock()
        defer { lock.unlock() }
        pendingRemoval?.cancel()
        pendingRemoval = nil

        let wanted = Key(geometry: geometry, name: configuration.displayName, serial: configuration.displaySerial, fps: fps)
        if let display, key == wanted, Displays.activeIDs.contains(display.displayID) {
            return display
        }
        display?.remove()
        display = nil
        key = nil

        let created = try VirtualDisplay(
            name: wanted.name, geometry: geometry, serial: wanted.serial, refreshRate: Double(fps))
        display = created
        key = wanted
        return created
    }

    /// Schedules the display for removal unless it is acquired again first.
    public func release(_ released: VirtualDisplay) {
        lock.lock()
        defer { lock.unlock() }
        guard let display, display === released else {
            released.remove()
            return
        }
        pendingRemoval?.cancel()
        let removal = DispatchWorkItem { [weak self] in self?.removeIfStillPending(released) }
        pendingRemoval = removal
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + gracePeriod, execute: removal)
    }

    /// Removes the kept display immediately (pausing, quitting).
    public func removeNow() {
        lock.lock()
        defer { lock.unlock() }
        pendingRemoval?.cancel()
        pendingRemoval = nil
        display?.remove()
        display = nil
        key = nil
    }

    public var isHoldingDisplay: Bool {
        lock.lock()
        defer { lock.unlock() }
        return display != nil
    }

    private func removeIfStillPending(_ candidate: VirtualDisplay) {
        lock.lock()
        defer { lock.unlock() }
        guard pendingRemoval != nil, let display, display === candidate else { return }
        pendingRemoval = nil
        display.remove()
        self.display = nil
        key = nil
    }
}

public enum Displays {
    public static var activeCount: Int {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        return Int(count)
    }

    public static var activeIDs: [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }
}

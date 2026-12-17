import Foundation
import Testing

@testable import ExtendCore

@Suite struct AnnexBTests {
    @Test func convertsLengthPrefixedUnits() throws {
        let avcc = Data([0, 0, 0, 2, 0x67, 0x42, 0, 0, 0, 3, 0x65, 0x88, 0x84])
        let expected = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x65, 0x88, 0x84])
        #expect(try AnnexB.fromLengthPrefixed(avcc) == expected)
    }

    @Test func supportsShorterLengthFields() throws {
        let avcc = Data([0, 1, 0x41, 0, 2, 0x65, 0x01])
        #expect(try AnnexB.fromLengthPrefixed(avcc, lengthSize: 2) == Data([0, 0, 0, 1, 0x41, 0, 0, 0, 1, 0x65, 0x01]))
    }

    @Test func worksOnSlices() throws {
        let padded = Data([9, 9, 0, 0, 0, 1, 0x41])
        #expect(try AnnexB.fromLengthPrefixed(padded[2...]) == Data([0, 0, 0, 1, 0x41]))
    }

    @Test func rejectsMalformedInput() {
        #expect(throws: AnnexB.ConversionError.truncatedLength(at: 0)) {
            try AnnexB.fromLengthPrefixed(Data([0, 0, 0]))
        }
        #expect(throws: AnnexB.ConversionError.truncatedUnit(at: 0, declared: 5, available: 2)) {
            try AnnexB.fromLengthPrefixed(Data([0, 0, 0, 5, 1, 2]))
        }
        #expect(throws: AnnexB.ConversionError.emptyUnit(at: 0)) {
            try AnnexB.fromLengthPrefixed(Data([0, 0, 0, 0]))
        }
        #expect(throws: AnnexB.ConversionError.unsupportedLengthSize(5)) {
            try AnnexB.fromLengthPrefixed(Data(), lengthSize: 5)
        }
    }

    @Test func emptyInputIsEmptyOutput() throws {
        #expect(try AnnexB.fromLengthPrefixed(Data()) == Data())
        #expect(AnnexB.units(in: Data()) == [])
    }

    @Test func splitsMixedStartCodes() {
        let stream = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xce, 0, 0, 0, 1, 0x65, 0x88])
        let units = AnnexB.units(in: stream)
        #expect(units == [Data([0x67, 0x42]), Data([0x68, 0xce]), Data([0x65, 0x88])])
        #expect(units.compactMap(AnnexB.h264UnitType) == [7, 8, 5])
    }

    @Test func joinAndSplitRoundTrip() {
        let units = [Data([0x67, 1, 2, 3]), Data([0x68, 4]), Data([0x41, 0, 0, 3, 1])]
        #expect(AnnexB.units(in: AnnexB.join(units)) == units)
    }

    @Test func ignoresBytesBeforeTheFirstStartCode() {
        #expect(AnnexB.units(in: Data([0xff, 0xfe, 0, 0, 1, 0x41, 0x9a])) == [Data([0x41, 0x9a])])
    }
}

@Suite struct TouchMapperTests {
    // 1000 x 500 point display, so one normalized unit is easy to reason about.
    func mapper() -> TouchMapper { TouchMapper(displayWidth: 1000, displayHeight: 500) }

    func touch(_ action: TouchAction, _ time: UInt32, _ pointers: [(UInt8, Double, Double)]) -> Touch {
        Touch(action: action, timeMillis: time, pointers: pointers.map {
            Pointer(id: $0.0, x: UInt16(($0.1 * 65535).rounded()), y: UInt16(($0.2 * 65535).rounded()))
        })
    }

    func approx(_ a: Double, _ b: Double, tolerance: Double = 0.05) -> Bool { abs(a - b) <= tolerance }

    @Test func tapBecomesAClickAtTheTouchPoint() {
        var m = mapper()
        let down = m.handle(touch(.down, 0, [(0, 0.5, 0.5)]))
        guard case .move(let p) = down.first, down.count == 1 else { Issue.record("expected a move, got \(down)"); return }
        #expect(approx(p.x * 1000, 500) && approx(p.y * 500, 250))
        #expect(m.handle(touch(.move, 10, [(0, 0.502, 0.5)])) == [])  // 2 points: inside slop
        let up = m.handle(touch(.up, 80, []))
        #expect(up == [.down(p), .up(p)])
        #expect(!m.isButtonDown)
    }

    @Test func movingPastTheSlopStartsADragFromTheOriginalPoint() {
        var m = mapper()
        guard case .move(let start) = m.handle(touch(.down, 0, [(0, 0.1, 0.1)])).first else { Issue.record("no move"); return }
        let actions = m.handle(touch(.move, 16, [(0, 0.2, 0.1)]))  // 100 points
        guard actions.count == 2, case .down(let pressed) = actions[0], case .drag(let dragged) = actions[1] else {
            Issue.record("expected down+drag, got \(actions)"); return
        }
        #expect(pressed == start)
        #expect(approx(dragged.x * 1000, 200))
        #expect(m.isButtonDown)
        let more = m.handle(touch(.move, 32, [(0, 0.3, 0.2)]))
        guard more.count == 1, case .drag(let next) = more[0] else { Issue.record("expected drag, got \(more)"); return }
        #expect(m.handle(touch(.up, 48, [])) == [.up(next)])
        #expect(!m.isButtonDown)
    }

    @Test func aStationaryDragEmitsNothing() {
        var m = mapper()
        _ = m.handle(touch(.down, 0, [(0, 0.1, 0.1)]))
        _ = m.handle(touch(.move, 16, [(0, 0.5, 0.5)]))
        #expect(m.handle(touch(.move, 32, [(0, 0.5, 0.5)])) == [])
    }

    @Test func twoFingerMotionScrollsWithoutClicking() {
        var m = mapper()
        _ = m.handle(touch(.down, 0, [(0, 0.4, 0.5)]))
        // Landing the second finger parks the cursor between the fingers; it must not click.
        let landed = m.handle(touch(.down, 20, [(0, 0.4, 0.5), (1, 0.6, 0.5)]))
        guard landed.count == 1, case .move(let center) = landed[0] else {
            Issue.record("expected a move to the centroid, got \(landed)"); return
        }
        #expect(approx(center.x * 1000, 500) && approx(center.y * 500, 250))
        let actions = m.handle(touch(.move, 40, [(0, 0.4, 0.6), (1, 0.6, 0.6)]))  // both down by 50 points
        guard actions.count == 1, case .scroll(let dx, let dy) = actions[0] else {
            Issue.record("expected scroll, got \(actions)"); return
        }
        #expect(approx(dx, 0) && approx(dy, 50))
        #expect(m.handle(touch(.up, 60, [(1, 0.6, 0.6)])) == [])
        #expect(m.handle(touch(.move, 70, [(1, 0.9, 0.9)])) == [])  // leftover finger must not drag
        #expect(m.handle(touch(.up, 80, [])) == [])  // moved too far for a right click
    }

    @Test func quickTwoFingerTapIsARightClickAtTheCentroid() {
        var m = mapper()
        _ = m.handle(touch(.down, 0, [(0, 0.4, 0.4)]))
        _ = m.handle(touch(.down, 15, [(0, 0.4, 0.4), (1, 0.6, 0.6)]))
        _ = m.handle(touch(.up, 90, [(1, 0.6, 0.6)]))
        let actions = m.handle(touch(.up, 100, []))
        guard actions.count == 1, case .rightClick(let p) = actions[0] else {
            Issue.record("expected right click, got \(actions)"); return
        }
        #expect(approx(p.x * 1000, 500) && approx(p.y * 500, 250))
    }

    @Test func slowTwoFingerHoldIsNotARightClick() {
        var m = mapper()
        _ = m.handle(touch(.down, 0, [(0, 0.4, 0.4), (1, 0.6, 0.6)]))
        #expect(m.handle(touch(.up, 2000, [])) == [])
    }

    @Test func secondFingerDuringADragReleasesTheButtonFirst() {
        var m = mapper()
        _ = m.handle(touch(.down, 0, [(0, 0.1, 0.1)]))
        _ = m.handle(touch(.move, 16, [(0, 0.3, 0.3)]))
        #expect(m.isButtonDown)
        let actions = m.handle(touch(.down, 32, [(0, 0.3, 0.3), (1, 0.5, 0.5)]))
        guard actions.count == 2, case .up = actions[0], case .move = actions[1] else {
            Issue.record("expected up then move, got \(actions)"); return
        }
        #expect(!m.isButtonDown)
    }

    @Test func cancelNeverClicksButAlwaysReleases() {
        var pending = mapper()
        _ = pending.handle(touch(.down, 0, [(0, 0.5, 0.5)]))
        #expect(pending.handle(touch(.cancel, 10, [])) == [])

        var dragging = mapper()
        _ = dragging.handle(touch(.down, 0, [(0, 0.1, 0.1)]))
        _ = dragging.handle(touch(.move, 16, [(0, 0.5, 0.5)]))
        let released = dragging.handle(touch(.cancel, 30, []))
        guard released.count == 1, case .up = released[0] else { Issue.record("expected up, got \(released)"); return }

        var twoFinger = mapper()
        _ = twoFinger.handle(touch(.down, 0, [(0, 0.4, 0.4), (1, 0.6, 0.6)]))
        #expect(twoFinger.handle(touch(.cancel, 10, [])) == [])
    }

    @Test func resetReleasesAHeldButton() {
        var m = mapper()
        #expect(m.reset() == [])
        _ = m.handle(touch(.down, 0, [(0, 0.1, 0.1)]))
        _ = m.handle(touch(.move, 16, [(0, 0.5, 0.5)]))
        let actions = m.reset()
        guard actions.count == 1, case .up = actions[0] else { Issue.record("expected up, got \(actions)"); return }
        #expect(!m.isButtonDown)
        #expect(m.reset() == [])
    }

    @Test func addingAThirdFingerDoesNotJumpTheScroll() {
        var m = mapper()
        _ = m.handle(touch(.down, 0, [(0, 0.2, 0.5), (1, 0.4, 0.5)]))
        #expect(m.handle(touch(.down, 10, [(0, 0.2, 0.5), (1, 0.4, 0.5), (2, 0.9, 0.5)])) == [])
        let actions = m.handle(touch(.move, 20, [(0, 0.2, 0.6), (1, 0.4, 0.6), (2, 0.9, 0.6)]))
        guard actions.count == 1, case .scroll(let dx, let dy) = actions[0] else {
            Issue.record("expected scroll, got \(actions)"); return
        }
        #expect(approx(dx, 0) && approx(dy, 50))
    }

    @Test func tapTimeWrapsAroundTheUInt32Clock() {
        var m = mapper()
        _ = m.handle(touch(.down, UInt32.max - 20, [(0, 0.4, 0.4), (1, 0.6, 0.6)]))
        let actions = m.handle(touch(.up, 30, []))
        guard actions.count == 1, case .rightClick = actions[0] else {
            Issue.record("expected right click across the wrap, got \(actions)"); return
        }
    }
}

@Suite struct AdbParseTests {
    @Test func parsesPlainListing() {
        let text = "List of devices attached\nR52N123ABC\tdevice\nemulator-5554\toffline\n\n"
        #expect(AdbParse.devices(fromListing: text) == [
            AdbDevice(serial: "R52N123ABC", state: "device"),
            AdbDevice(serial: "emulator-5554", state: "offline"),
        ])
    }

    @Test func parsesUnauthorizedAndNoPermissions() {
        let text = "ABC\tunauthorized\nDEF\tno permissions (user in plugdev group; are your udev rules wrong?)\n"
        let devices = AdbParse.devices(fromListing: text)
        #expect(devices.map(\.serial) == ["ABC", "DEF"])
        #expect(devices[0].state == "unauthorized")
        #expect(!devices[0].isReady)
        #expect(devices[1].state.hasPrefix("no permissions"))
    }

    @Test func skipsDaemonChatterAndBlankListings() {
        let text = "* daemon not running; starting now at tcp:5037\n* daemon started successfully\nList of devices attached\n\n"
        #expect(AdbParse.devices(fromListing: text) == [])
    }

    @Test func readsVersionCode() {
        let dumpsys = "Packages:\n  Package [dev.extend.tablet] (abc):\n    versionCode=12 minSdk=26 targetSdk=36\n    versionName=0.1.0\n"
        #expect(AdbParse.versionCode(fromDumpsys: dumpsys) == 12)
        #expect(AdbParse.versionCode(fromDumpsys: "Unable to find package: dev.extend.tablet") == nil)
    }

    @Test func trackDevicesParserHandlesSplitAndBackToBackRecords() throws {
        var parser = TrackDevicesParser()
        parser.append(Data("0000".utf8))
        #expect(try parser.next() == [])
        #expect(try parser.next() == nil)

        let record = "ABC\tdevice\n"
        let framed = String(format: "%04x", record.utf8.count) + record
        let bytes = Data((framed + framed).utf8)
        parser.append(bytes.prefix(6))
        #expect(try parser.next() == nil)
        parser.append(bytes.dropFirst(6))
        #expect(try parser.next() == [AdbDevice(serial: "ABC", state: "device")])
        #expect(try parser.next() == [AdbDevice(serial: "ABC", state: "device")])
        #expect(try parser.next() == nil)
    }

    @Test func trackDevicesParserRejectsGarbage() {
        var parser = TrackDevicesParser()
        parser.append(Data("oops, not adb".utf8))
        #expect(throws: (any Error).self) { try parser.next() }
    }

    @Test func locatePrefersExplicitThenSdkThenPath() {
        let env = ["EXTEND_ADB": "/x/adb", "ANDROID_HOME": "/sdk", "HOME": "/home/u", "PATH": "/a:/b"]
        #expect(Adb.locate(environment: env, fileExists: { _ in true }) == "/x/adb")
        #expect(Adb.locate(environment: env, fileExists: { $0 != "/x/adb" }) == "/sdk/platform-tools/adb")
        #expect(Adb.locate(environment: env, fileExists: { $0 == "/b/adb" }) == "/b/adb")
        #expect(Adb.locate(environment: env, fileExists: { _ in false }) == nil)
    }
}

@Suite struct SocketTests {
    @Test func streamsBytesBothWaysOverLoopback() throws {
        let listener = try SocketListener()
        let client = try SocketStream.connect(port: listener.port)
        let server = try listener.accept()

        let payload = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
        let writer = Thread { try? client.writeAll(payload) }
        writer.start()
        var received = Data()
        while received.count < payload.count {
            let chunk = try server.read()
            #expect(!chunk.isEmpty)
            if chunk.isEmpty { break }
            received.append(chunk)
        }
        #expect(received == payload)

        try server.writeAll(Data([1, 2, 3]))
        #expect(try client.read() == Data([1, 2, 3]))
    }

    @Test func closingUnblocksAPendingRead() throws {
        let listener = try SocketListener()
        let client = try SocketStream.connect(port: listener.port)
        let server = try listener.accept()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { client.close() }
        #expect(try client.read().isEmpty)
        #expect(client.isClosed)
        #expect(try server.read().isEmpty)  // peer sees end of stream
        #expect(throws: (any Error).self) { try client.writeAll(Data([1])) }
    }

    @Test func connectingToAPortNobodyListensOnFails() throws {
        // Bind a port to learn a free number, then release it before connecting.
        let port: UInt16 = try { try SocketListener().port }()
        #expect(throws: (any Error).self) { try SocketStream.connect(port: port) }
    }
}

@Suite struct DisplayGeometryTests {
    @Test func autoUsesAndroidDensity() {
        let dense = DisplayGeometry.fit(surfaceWidth: 2560, surfaceHeight: 1600, dpi: 320, scaling: .auto)
        #expect(dense.pointWidth == 1280 && dense.pointHeight == 800 && dense.hiDPI)
        #expect(dense.streamWidth == 2560 && dense.streamHeight == 1600)
        #expect(dense.backingWidth == 2560 && dense.backingHeight == 1600)

        let medium = DisplayGeometry.fit(surfaceWidth: 1920, surfaceHeight: 1200, dpi: 240, scaling: .auto)
        #expect(medium.pointWidth == 1280 && medium.pointHeight == 800 && medium.hiDPI)
        #expect(medium.streamWidth == 1920 && medium.backingWidth == 2560)

        let coarse = DisplayGeometry.fit(surfaceWidth: 1280, surfaceHeight: 800, dpi: 160, scaling: .auto)
        #expect(coarse.pointWidth == 1280 && !coarse.hiDPI && coarse.backingWidth == 1280)
    }

    @Test func retinaAndNativeIgnoreDensity() {
        let retina = DisplayGeometry.fit(surfaceWidth: 2000, surfaceHeight: 1200, dpi: 160, scaling: .retina)
        #expect(retina.pointWidth == 1000 && retina.pointHeight == 600 && retina.hiDPI)
        let native = DisplayGeometry.fit(surfaceWidth: 2000, surfaceHeight: 1200, dpi: 400, scaling: .native)
        #expect(native.pointWidth == 2000 && native.pointHeight == 1200 && !native.hiDPI)
    }

    @Test func dimensionsAreAlwaysEven() {
        for scaling in ScalingMode.allCases {
            let g = DisplayGeometry.fit(surfaceWidth: 2561, surfaceHeight: 1601, dpi: 213, scaling: scaling)
            #expect(g.streamWidth == 2560 && g.streamHeight == 1600, "\(scaling)")
            #expect(g.pointWidth % 2 == 0 && g.pointHeight % 2 == 0, "\(scaling)")
        }
    }

    @Test func clampsAbsurdInput() {
        let tiny = DisplayGeometry.fit(surfaceWidth: 0, surfaceHeight: -5, dpi: 0, scaling: .auto)
        #expect(tiny.streamWidth == 320 && tiny.streamHeight == 320 && tiny.pointWidth == 320)
        let huge = DisplayGeometry.fit(surfaceWidth: 100_000, surfaceHeight: 100_000, dpi: 10_000, scaling: .auto)
        #expect(huge.streamWidth == 8192 && huge.pointWidth == 2730)  // density scale capped at 3x
    }

    @Test func physicalSizeComesFromDensity() {
        let g = DisplayGeometry.fit(surfaceWidth: 2560, surfaceHeight: 1600, dpi: 320, scaling: .auto)
        #expect(abs(g.widthMillimeters - 203.2) < 0.01)
        #expect(abs(g.heightMillimeters - 127.0) < 0.01)
    }
}

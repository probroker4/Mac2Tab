import AppKit
import CoreVideo
import ExtendCore
import ExtendKit
import Foundation

// extendctl: diagnostics and proofs for the Mac2Tab pipeline.
//
//   extendctl vectors <file>          decode and re-encode protocol test vectors
//   extendctl display-probe           create and remove a virtual display
//   extendctl keeper-probe            reuse a display across a simulated reconnect
//   extendctl identity-probe          cycle one tablet through several display sizes
//   extendctl loopback --out <file>   encode a test pattern through a real session
//   extendctl capture-probe --out <file>   capture a virtual display for real
//   extendctl stream [--seconds N]    run a real session to a connected tablet
//   extendctl doctor                  report what is ready and what is missing

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func printJSON(_ object: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

struct Options {
    private var values: [String: String] = [:]

    init(_ arguments: [String]) {
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            guard argument.hasPrefix("--") else { fail("unexpected argument \(argument)", code: 2) }
            guard index + 1 < arguments.count else { fail("\(argument) needs a value", code: 2) }
            values[String(argument.dropFirst(2))] = arguments[index + 1]
            index += 2
        }
    }

    func int(_ name: String, default fallback: Int) -> Int {
        guard let raw = values[name] else { return fallback }
        guard let value = Int(raw) else { fail("--\(name) must be a whole number", code: 2) }
        return value
    }

    func string(_ name: String) -> String? { values[name] }
}

func describe(_ error: Error) -> String {
    if type(of: error) is NSError.Type { return (error as NSError).localizedDescription }
    return String(describing: error)
}

// MARK: - vectors

/// Prints `name<TAB>hex<TAB>description` as this implementation understands each vector.
func runVectors(path: String) {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("cannot read \(path)") }
    for line in text.split(separator: "\n") {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 3, let bytes = Data(hexString: String(fields[1])) else {
            fail("malformed vector line: \(line)")
        }
        do {
            let message = try Message.decode(bytes)
            print("\(fields[0])\t\(message.encode().hexString)\t\(message.description)")
        } catch {
            fail("\(fields[0]): \(describe(error))")
        }
    }
}

// MARK: - display-probe

func runDisplayProbe(_ options: Options) {
    let geometry = DisplayGeometry.fit(
        surfaceWidth: options.int("width", default: 2560),
        surfaceHeight: options.int("height", default: 1600),
        dpi: options.int("dpi", default: 320),
        scaling: ScalingMode(rawValue: options.string("scaling") ?? "auto") ?? .auto)

    let before = Displays.activeCount
    let display: VirtualDisplay
    do {
        display = try VirtualDisplay(name: "Mac2Tab Probe", geometry: geometry, serial: 0xE7E7)
    } catch {
        fail("display-probe: \(describe(error))")
    }
    Thread.sleep(forTimeInterval: 0.3)
    let during = Displays.activeCount
    let listed = Displays.activeIDs.contains(display.displayID)
    let mode = display.currentMode
    display.remove()

    var after = Displays.activeCount
    let deadline = Date().addingTimeInterval(5)
    while after != before, Date() < deadline {
        Thread.sleep(forTimeInterval: 0.1)
        after = Displays.activeCount
    }

    printJSON([
        "before": before, "during": during, "after": after, "listed": listed,
        "requestedPointWidth": geometry.pointWidth, "requestedPointHeight": geometry.pointHeight,
        "requestedPixelWidth": geometry.backingWidth, "requestedPixelHeight": geometry.backingHeight,
        "pointWidth": mode?.pointWidth ?? 0, "pointHeight": mode?.pointHeight ?? 0,
        "pixelWidth": mode?.pixelWidth ?? 0, "pixelHeight": mode?.pixelHeight ?? 0,
    ])
}

// MARK: - identity-probe

/// Regression check for a macOS behaviour that bit this project: a virtual
/// display that returns under the same identity with a different size cannot be
/// removed. The same tablet (base serial) is cycled through different sizes;
/// every display must come up in its own mode and go away again.
func runIdentityProbe() {
    let shapes: [(String, DisplayGeometry)] = [
        ("auto-2560", DisplayGeometry.fit(surfaceWidth: 2560, surfaceHeight: 1600, dpi: 320, scaling: .auto)),
        ("native-1920", DisplayGeometry.fit(surfaceWidth: 1920, surfaceHeight: 1200, dpi: 240, scaling: .native)),
        ("auto-2560", DisplayGeometry.fit(surfaceWidth: 2560, surfaceHeight: 1600, dpi: 320, scaling: .auto)),
        ("retina-1920", DisplayGeometry.fit(surfaceWidth: 1920, surfaceHeight: 1200, dpi: 240, scaling: .retina)),
        ("native-1920", DisplayGeometry.fit(surfaceWidth: 1920, surfaceHeight: 1200, dpi: 240, scaling: .native)),
    ]
    let before = Displays.activeCount
    var steps: [[String: Any]] = []
    for (label, geometry) in shapes {
        do {
            let display = try VirtualDisplay(name: "Mac2Tab Identity Probe", geometry: geometry, serial: 0x1D1D)
            Thread.sleep(forTimeInterval: 0.3)
            let mode = display.currentMode
            let removed = display.remove()
            steps.append([
                "shape": label,
                "modeMatches": mode?.pointWidth == geometry.pointWidth && mode?.pixelWidth == geometry.backingWidth,
                "removed": removed,
                "activeAfter": Displays.activeCount,
            ])
        } catch {
            fail("identity-probe (\(label)): \(describe(error))")
        }
    }
    printJSON(["before": before, "after": Displays.activeCount, "steps": steps])
}

// MARK: - keeper-probe

/// Exercises the reconnect path: a display released and re-acquired within the
/// grace period must be the same display, and a changed size must replace it.
func runKeeperProbe() {
    let keeper = DisplayKeeper(gracePeriod: 1.5)
    var configuration = SessionConfiguration()
    configuration.displayName = "Mac2Tab Keeper Probe"
    configuration.displaySerial = 0x4B45
    let geometry = DisplayGeometry.fit(surfaceWidth: 1920, surfaceHeight: 1200, dpi: 240, scaling: .auto)
    let other = DisplayGeometry.fit(surfaceWidth: 1920, surfaceHeight: 1200, dpi: 240, scaling: .native)

    let before = Displays.activeCount
    do {
        let first = try keeper.acquire(geometry: geometry, configuration: configuration, fps: 60)
        let firstID = first.displayID
        keeper.release(first)
        Thread.sleep(forTimeInterval: 0.4)
        let heldCount = Displays.activeCount

        let second = try keeper.acquire(geometry: geometry, configuration: configuration, fps: 60)
        let reusedID = second.displayID
        // Past the original deadline: the cancelled removal must not fire.
        Thread.sleep(forTimeInterval: 1.6)
        let countAfterCancelledRemoval = Displays.activeCount

        let third = try keeper.acquire(geometry: other, configuration: configuration, fps: 60)
        Thread.sleep(forTimeInterval: 0.4)
        let replacedMode = third.currentMode
        let countAfterReplace = Displays.activeCount

        keeper.release(third)
        var afterGrace = Displays.activeCount
        let deadline = Date().addingTimeInterval(6)
        while afterGrace != before, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            afterGrace = Displays.activeCount
        }

        printJSON([
            "before": before, "heldCount": heldCount,
            "reused": firstID == reusedID,
            "countAfterCancelledRemoval": countAfterCancelledRemoval,
            "countAfterReplace": countAfterReplace,
            "replacedPointWidth": replacedMode?.pointWidth ?? 0,
            "wantedReplacedPointWidth": other.pointWidth,
            "afterGrace": afterGrace, "stillHolding": keeper.isHoldingDisplay,
        ])
    } catch {
        fail("keeper-probe: \(describe(error))")
    }
}

// MARK: - loopback

/// Plays the tablet's part of the protocol on a local socket.
final class FakeTablet: @unchecked Sendable {
    struct Report {
        var configs = 0
        var frames = 0
        var keyframes = 0
        var firstFrameWasKeyframe = false
        var configBeforeFirstFrame = false
        var pings = 0
        var bytes = 0
        var error: String?
    }

    private let listener: SocketListener
    private let hello: Hello
    private let framesBeforeInput: Int
    private let output: FileHandle
    private let done = DispatchSemaphore(value: 0)
    private var report = Report()

    var port: UInt16 { listener.port }

    init(hello: Hello, framesBeforeInput: Int, output: FileHandle) throws {
        self.listener = try SocketListener()
        self.hello = hello
        self.framesBeforeInput = framesBeforeInput
        self.output = output
    }

    func start() {
        let thread = Thread { [self] in
            do {
                try serve()
            } catch {
                report.error = describe(error)
            }
            done.signal()
        }
        thread.name = "extendctl.fake-tablet"
        thread.start()
    }

    func waitForReport(timeout: TimeInterval) -> Report? {
        done.wait(timeout: .now() + timeout) == .success ? report : nil
    }

    private func serve() throws {
        let socket = try listener.accept()
        defer { socket.close() }
        try socket.writeAll(Message.hello(hello).encode())

        var parser = MessageParser()
        var inputSent = false
        var keyframesAtInput = 0
        while true {
            let chunk = try socket.read()
            if chunk.isEmpty { return }
            parser.append(chunk)
            while let message = try parser.next() {
                switch message {
                case .config(let config):
                    report.configs += 1
                    if report.frames == 0 { report.configBeforeFirstFrame = true }
                    output.write(config.data)
                    report.bytes += config.data.count
                case .frame(let frame):
                    if report.frames == 0 { report.firstFrameWasKeyframe = frame.keyframe }
                    report.frames += 1
                    if frame.keyframe { report.keyframes += 1 }
                    output.write(frame.data)
                    report.bytes += frame.data.count
                case .ping(let nanos):
                    report.pings += 1
                    try socket.writeAll(Message.pong(nanos).encode())
                default:
                    break
                }

                if !inputSent, report.frames >= framesBeforeInput {
                    // A tap in the middle of the screen, then ask for a keyframe.
                    // Messages are handled in order, so once the requested keyframe
                    // comes back the tap has been processed too.
                    inputSent = true
                    keyframesAtInput = report.keyframes
                    let center = Pointer(id: 0, x: 32768, y: 32768)
                    try socket.writeAll(Message.touch(Touch(action: .down, timeMillis: 100, pointers: [center])).encode())
                    try socket.writeAll(Message.touch(Touch(action: .up, timeMillis: 160, pointers: [])).encode())
                    try socket.writeAll(Message.keyframeRequest.encode())
                } else if inputSent, report.keyframes > keyframesAtInput, report.pings >= 1 {
                    return
                }
            }
        }
    }
}

func runLoopback(_ options: Options) {
    guard let outPath = options.string("out") else { fail("loopback needs --out <file>", code: 2) }
    let width = options.int("width", default: 1280)
    let height = options.int("height", default: 800)
    let frames = options.int("frames", default: 60)

    FileManager.default.createFile(atPath: outPath, contents: nil)
    guard let output = FileHandle(forWritingAtPath: outPath) else { fail("cannot write \(outPath)") }

    let sink = RecordingPointerSink()
    let report: FakeTablet.Report
    var info: SessionInfo?
    do {
        // 160 dpi keeps the display at 1x so the stream size equals the request.
        let tablet = try FakeTablet(
            hello: Hello(width: UInt32(width), height: UInt32(height), dpi: 160, refreshMilliHz: 60_000),
            framesBeforeInput: frames, output: output)
        tablet.start()

        let socket = try SocketStream.connect(port: tablet.port)
        let hooks = SessionHooks(
            makeDisplay: { _, _, _ in nil },
            makeSource: { _, geometry, fps in
                SyntheticFrameSource(width: geometry.streamWidth, height: geometry.streamHeight, fps: fps)
            },
            makeSink: { _ in sink })
        let session = StreamSession(socket: socket, configuration: SessionConfiguration(), hooks: hooks)
        session.onStarted = { info = $0 }
        session.onWarning = { FileHandle.standardError.write(Data("warning: \($0)\n".utf8)) }

        // Never hang a gate: give up if the exchange has not finished in time.
        let guardTimer = DispatchWorkItem { session.stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: guardTimer)
        try session.run()
        guardTimer.cancel()

        guard let finished = tablet.waitForReport(timeout: 5) else { fail("loopback: the fake tablet never finished") }
        report = finished
    } catch {
        fail("loopback: \(describe(error))")
    }
    try? output.close()
    if let error = report.error { fail("loopback: fake tablet failed: \(error)") }

    let actionNames = sink.actions.map { action -> String in
        switch action {
        case .move: return "move"
        case .down: return "down"
        case .drag: return "drag"
        case .up: return "up"
        case .scroll: return "scroll"
        case .rightClick: return "rightClick"
        }
    }
    printJSON([
        "width": info?.geometry.streamWidth ?? 0, "height": info?.geometry.streamHeight ?? 0,
        "fps": info?.fps ?? 0, "lowLatencyEncoder": info?.lowLatencyEncoder ?? false,
        "configs": report.configs, "frames": report.frames, "keyframes": report.keyframes,
        "firstFrameWasKeyframe": report.firstFrameWasKeyframe,
        "configBeforeFirstFrame": report.configBeforeFirstFrame,
        "pings": report.pings, "bytes": report.bytes, "pointerActions": actionNames,
        "requestedFrames": frames, "out": outPath,
    ])
}

// MARK: - capture-probe

func runCaptureProbe(_ options: Options) {
    guard let outPath = options.string("out") else { fail("capture-probe needs --out <file>", code: 2) }
    guard Permissions.canCaptureScreen else {
        Permissions.requestScreenCapture()
        fail("capture-probe: Screen Recording permission is missing for the app running this command. "
            + "Allow it in System Settings > Privacy & Security > Screen & System Audio Recording, then run again.", code: 3)
    }

    let geometry = DisplayGeometry.fit(
        surfaceWidth: options.int("width", default: 1920), surfaceHeight: options.int("height", default: 1200),
        dpi: options.int("dpi", default: 240), scaling: .auto)

    final class Collector: @unchecked Sendable {
        let lock = NSLock()
        var stream = Data()
        var frames = 0
        var captured = 0
        var stopReason: String?
    }
    let collector = Collector()
    let firstFrame = DispatchSemaphore(value: 0)

    do {
        let display = try VirtualDisplay(name: "Mac2Tab Capture Probe", geometry: geometry, serial: 0xCA97)
        defer { display.remove() }

        let encoder = try H264Encoder(settings: EncoderSettings(
            width: geometry.streamWidth, height: geometry.streamHeight, fps: 60, bitsPerSecond: 16_000_000))
        encoder.onFrame = { frame in
            collector.lock.lock()
            if let sets = frame.parameterSets { collector.stream.append(sets) }
            collector.stream.append(frame.data)
            collector.frames += 1
            collector.lock.unlock()
            firstFrame.signal()
        }

        let capturer = DisplayCapturer(
            displayID: display.displayID, width: geometry.streamWidth, height: geometry.streamHeight, fps: 60)
        let started = DispatchSemaphore(value: 0)
        var startError: Error?
        var pts: UInt64 = 0
        Task.detached {
            do {
                try await capturer.start(
                    onFrame: { buffer in
                        collector.lock.lock()
                        collector.captured += 1
                        pts += 16_666
                        let stamp = pts
                        collector.lock.unlock()
                        encoder.encode(buffer, ptsMicros: stamp)
                    },
                    onStop: { reason in
                        collector.lock.lock()
                        collector.stopReason = reason
                        collector.lock.unlock()
                    })
            } catch {
                startError = error
            }
            started.signal()
        }
        guard started.wait(timeout: .now() + 15) == .success else { fail("capture-probe: capture did not start in time") }
        if let startError { fail("capture-probe: \(describe(startError))", code: startError is CaptureError ? 3 : 1) }

        // A freshly created display is static, so one frame is all that is guaranteed.
        guard firstFrame.wait(timeout: .now() + 10) == .success else {
            fail("capture-probe: no frame arrived from the virtual display (\(collector.stopReason ?? "no error reported"))")
        }
        Thread.sleep(forTimeInterval: 0.5)
        encoder.flush()
        let stopped = DispatchSemaphore(value: 0)
        Task.detached {
            await capturer.stop()
            stopped.signal()
        }
        _ = stopped.wait(timeout: .now() + 5)
        encoder.invalidate()
    } catch {
        fail("capture-probe: \(describe(error))")
    }

    collector.lock.lock()
    let stream = collector.stream
    let frames = collector.frames
    let captured = collector.captured
    collector.lock.unlock()
    do {
        try stream.write(to: URL(fileURLWithPath: outPath))
    } catch {
        fail("capture-probe: cannot write \(outPath): \(describe(error))")
    }
    printJSON([
        "width": geometry.streamWidth, "height": geometry.streamHeight,
        "captured": captured, "frames": frames, "bytes": stream.count, "out": outPath,
    ])
}

// MARK: - doctor

func runDoctor() {
    func line(_ label: String, _ value: String) { print("\(label): \(value)") }

    var tabletReady: String?
    if let path = Adb.locate() {
        let adb = Adb(path: path)
        line("adb", path)
        do {
            try adb.startServer()
            let devices = AdbParse.devices(fromListing: try adb.check(["devices"]))
            if devices.isEmpty {
                line("tablet", "none connected. Plug it in over USB and enable Developer options > USB debugging.")
            }
            for device in devices {
                switch device.state {
                case "device":
                    line("tablet", "\(device.serial) is connected and authorized")
                    if tabletReady == nil { tabletReady = device.serial }
                case "unauthorized":
                    line("tablet", "\(device.serial) is waiting for approval. Unlock it and accept \"Allow USB debugging?\".")
                default:
                    line("tablet", "\(device.serial) is \(device.state)")
                }
            }
            if let serial = tabletReady {
                let dumpsys = try adb.run(["shell", "dumpsys", "package", DeviceController.tabletPackage], serial: serial)
                if let version = AdbParse.versionCode(fromDumpsys: dumpsys.output) {
                    line("tablet app", "installed (versionCode \(version))")
                } else {
                    line("tablet app", "not installed. The Mac2Tab Mac app installs it when the tablet connects.")
                }
            } else {
                line("tablet app", "unknown (no authorized tablet)")
            }
        } catch {
            line("adb server", "problem: \(describe(error))")
            line("tablet", "unknown")
            line("tablet app", "unknown")
        }
    } else {
        line("adb", "not found. Install it with: brew install android-platform-tools")
        line("tablet", "unknown (adb missing)")
        line("tablet app", "unknown (adb missing)")
    }

    // macOS attributes these permissions to the app that launched the command,
    // so from a terminal this reports the terminal's own access.
    line("screen recording", Permissions.canCaptureScreen
        ? "allowed for the app running this command"
        : "not allowed for the app running this command. Mac2Tab.app asks for its own access on first launch.")
    line("accessibility", Permissions.canPostEvents
        ? "allowed for the app running this command"
        : "not allowed for the app running this command. Mac2Tab.app asks for its own access on first launch.")
    line("displays", "\(Displays.activeCount) active")
    print("doctor finished")
}

// MARK: - stream

/// Runs a real session to a connected tablet for a while, printing every
/// state change. Uses the permissions of the app running this command.
func runStream(_ options: Options) {
    let seconds = options.int("seconds", default: 20)
    let controller = DeviceController(
        configuration: SessionConfiguration(), apkURL: options.string("apk").map { URL(fileURLWithPath: $0) },
        apkVersionCode: nil)
    controller.onStateChange = { print("state: \($0)") }
    controller.onLog = { print("log: \($0)") }
    var last: SessionStats?
    controller.onStats = { stats in if let stats { last = stats } }
    controller.start()
    Thread.sleep(forTimeInterval: TimeInterval(seconds))
    print("stats: \(last.map { String(describing: $0) } ?? "none")")
    controller.stop()
    Thread.sleep(forTimeInterval: 1)
    print("stream finished")
}

// MARK: - entry

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else {
    fail("usage: extendctl <vectors FILE | display-probe | keeper-probe | identity-probe | loopback --out FILE | capture-probe --out FILE | doctor>", code: 2)
}
let rest = Array(arguments.dropFirst())

// macOS only keeps a process's view of the display list current while an
// AppKit event loop is running: without one, every virtual display after the
// first reports no modes. So the command runs on its own thread and the main
// thread belongs to AppKit, exactly as in Mac2Tab.app.
let application = NSApplication.shared
application.setActivationPolicy(.prohibited)
Thread.detachNewThread {
    switch command {
    case "vectors":
        guard rest.count == 1 else { fail("usage: extendctl vectors <file>", code: 2) }
        runVectors(path: rest[0])
    case "display-probe":
        runDisplayProbe(Options(rest))
    case "keeper-probe":
        runKeeperProbe()
    case "identity-probe":
        runIdentityProbe()
    case "loopback":
        runLoopback(Options(rest))
    case "capture-probe":
        runCaptureProbe(Options(rest))
    case "stream":
        runStream(Options(rest))
    case "doctor":
        runDoctor()
    default:
        fail("unknown command \(command)", code: 2)
    }
    exit(0)
}
application.run()

import CoreGraphics
import CoreVideo
import ExtendCore
import Foundation

public struct SessionConfiguration: Equatable, Sendable {
    public var scaling: ScalingMode = .auto
    public var bitsPerSecond: Int = 16_000_000
    public var maxFPS: Int = 60
    public var displayName: String = "Mac2Tab Tablet"
    public var displaySerial: UInt32 = 1
    /// How long to wait for the tablet to introduce itself after connecting.
    public var helloTimeout: TimeInterval = 4
    /// How long the tablet may go without answering pings before the link is dropped.
    public var pongTimeout: TimeInterval = 6

    public init() {}
}

public struct SessionInfo: Sendable {
    public let hello: Hello
    public let geometry: DisplayGeometry
    public let fps: Int
    public let displayID: CGDirectDisplayID?
    public let lowLatencyEncoder: Bool
}

public struct SessionStats: Equatable, Sendable {
    public var framesPerSecond: Double
    public var megabitsPerSecond: Double
    /// Time for a message to reach the tablet and come back, including any queueing behind video.
    public var roundTripMillis: Double?
    public var framesDropped: Int
}

public enum SessionError: Error, CustomStringConvertible {
    /// Nothing answered: the tablet app is not open (adb accepts the connection, then closes it).
    case noHello
    case unexpectedFirstMessage(String)
    case versionMismatch(tablet: UInt16)
    case sourceStartTimedOut
    case sourceFailed(String)

    public var description: String {
        switch self {
        case .noHello:
            return "the tablet app did not answer"
        case .unexpectedFirstMessage(let name):
            return "the tablet sent \(name) before introducing itself"
        case .versionMismatch(let tablet):
            return "the tablet app speaks protocol version \(tablet) but this Mac app speaks \(Message.protocolVersion); reinstall the tablet app from the Extend menu"
        case .sourceStartTimedOut:
            return "screen capture did not start in time"
        case .sourceFailed(let why):
            return why
        }
    }
}

/// The pieces of a session that touch the real system, swappable for probes and tests.
public struct SessionHooks {
    public var makeDisplay: (DisplayGeometry, SessionConfiguration, Int) throws -> VirtualDisplay?
    public var makeSource: (VirtualDisplay?, DisplayGeometry, Int) -> FrameSource
    public var makeSink: (VirtualDisplay?) -> PointerSink?
    /// Called when the session is done with its display. Defaults to removing it.
    public var releaseDisplay: (VirtualDisplay) -> Void

    public init(
        makeDisplay: @escaping (DisplayGeometry, SessionConfiguration, Int) throws -> VirtualDisplay?,
        makeSource: @escaping (VirtualDisplay?, DisplayGeometry, Int) -> FrameSource,
        makeSink: @escaping (VirtualDisplay?) -> PointerSink?,
        releaseDisplay: @escaping (VirtualDisplay) -> Void = { $0.remove() }
    ) {
        self.makeDisplay = makeDisplay
        self.makeSource = makeSource
        self.makeSink = makeSink
        self.releaseDisplay = releaseDisplay
    }

    /// A real virtual display, captured live, with touches posted as mouse events.
    /// The display is kept alive briefly between sessions by `keeper`, so a
    /// reconnect does not make macOS shuffle every window off it and back.
    public static func keeping(_ keeper: DisplayKeeper) -> SessionHooks {
        var hooks = SessionHooks.live
        hooks.makeDisplay = { geometry, configuration, fps in
            try keeper.acquire(geometry: geometry, configuration: configuration, fps: fps)
        }
        hooks.releaseDisplay = { keeper.release($0) }
        return hooks
    }

    /// A real virtual display that is removed the moment the session ends.
    public static var live: SessionHooks {
        SessionHooks(
            makeDisplay: { geometry, configuration, fps in
                try VirtualDisplay(
                    name: configuration.displayName, geometry: geometry,
                    serial: configuration.displaySerial, refreshRate: Double(fps))
            },
            makeSource: { display, geometry, fps in
                if let display {
                    return DisplayCapturer(
                        displayID: display.displayID, width: geometry.streamWidth, height: geometry.streamHeight, fps: fps)
                }
                return SyntheticFrameSource(width: geometry.streamWidth, height: geometry.streamHeight, fps: fps)
            },
            makeSink: { display in display.map { CGEventPointerSink(displayID: $0.displayID) } })
    }
}

/// One connection's worth of work: learn the tablet's size, create a matching
/// display, capture and encode it, and act on what the tablet sends back.
public final class StreamSession: @unchecked Sendable {
    public var onStarted: ((SessionInfo) -> Void)?
    public var onStats: ((SessionStats) -> Void)?
    public var onWarning: ((String) -> Void)?

    private let socket: SocketStream
    private let configuration: SessionConfiguration
    private let hooks: SessionHooks
    private let link: TabletLink

    private let encodeLock = NSLock()
    private var encoder: H264Encoder?
    private var lastBuffer: CVPixelBuffer?
    private var lastPtsMicros: UInt64 = 0
    private let refreshQueue = DispatchQueue(label: "extend.session.refresh", qos: .userInteractive)

    private let stateLock = NSLock()
    private var sourceFailure: String?
    private var lastPongAt: TimeInterval = 0
    private var roundTripMillis: Double?
    private var streamSize: (width: UInt32, height: UInt32) = (0, 0)

    public init(socket: SocketStream, configuration: SessionConfiguration, hooks: SessionHooks = .live) {
        self.socket = socket
        self.configuration = configuration
        self.hooks = hooks
        self.link = TabletLink(socket: socket)
    }

    /// Ends the session from any thread; `run` then returns.
    public func stop() {
        link.close()
    }

    /// Runs the session on the calling thread until the link ends. Returns
    /// normally when the tablet disconnects or `stop` is called; throws when
    /// the session could not be set up or broke on the Mac side.
    public func run() throws {
        defer { link.close() }

        let hello = try readHello()
        let geometry = DisplayGeometry.fit(
            surfaceWidth: Int(hello.width), surfaceHeight: Int(hello.height),
            dpi: Int(hello.dpi), scaling: configuration.scaling)
        let tabletFPS = hello.refreshMilliHz >= 1000 ? Int(hello.refreshMilliHz / 1000) : 60
        let fps = max(min(tabletFPS, configuration.maxFPS), 15)
        streamSize = (UInt32(geometry.streamWidth), UInt32(geometry.streamHeight))

        // Create the encoder first: if the size is unsupported we find out
        // before a display has flashed into existence.
        let encoder = try H264Encoder(settings: EncoderSettings(
            width: geometry.streamWidth, height: geometry.streamHeight, fps: fps,
            bitsPerSecond: configuration.bitsPerSecond))
        defer { encoder.invalidate() }
        encoder.onFrame = { [weak self] frame in self?.forward(frame) }
        encoder.onError = { [weak self] message in self?.onWarning?(message) }
        encodeLock.lock()
        self.encoder = encoder
        encodeLock.unlock()
        defer {
            encodeLock.lock()
            self.encoder = nil
            self.lastBuffer = nil
            encodeLock.unlock()
        }

        let display = try hooks.makeDisplay(geometry, configuration, fps)
        defer { if let display { hooks.releaseDisplay(display) } }

        var mapper = TouchMapper(displayWidth: Double(geometry.pointWidth), displayHeight: Double(geometry.pointHeight))
        let sink = hooks.makeSink(display)
        defer { mapper.reset().forEach { sink?.perform($0) } }

        link.onNeedKeyframe = { [weak self] in self?.refresh() }
        link.startWriter()

        let source = hooks.makeSource(display, geometry, fps)
        try Self.runBlocking(timeout: 10, onTimeout: SessionError.sourceStartTimedOut) {
            try await source.start(
                onFrame: { [weak self] buffer in self?.submit(buffer) },
                onStop: { [weak self] reason in self?.sourceDied(reason) })
        }
        defer { try? Self.runBlocking(timeout: 3, onTimeout: SessionError.sourceStartTimedOut) { await source.stop() } }

        setLastPong(ProcessInfo.processInfo.systemUptime)
        let heartbeat = startHeartbeat()
        defer { heartbeat.cancel() }

        onStarted?(SessionInfo(
            hello: hello, geometry: geometry, fps: fps, displayID: display?.displayID,
            lowLatencyEncoder: encoder.usesLowLatencyRateControl))

        while let message = try link.readMessage() {
            switch message {
            case .touch(let touch):
                for action in mapper.handle(touch) { sink?.perform(action) }
            case .keyframeRequest:
                refresh()
            case .pong(let sentNanos):
                let now = DispatchTime.now().uptimeNanoseconds
                stateLock.lock()
                lastPongAt = ProcessInfo.processInfo.systemUptime
                if now >= sentNanos { roundTripMillis = Double(now - sentNanos) / 1_000_000 }
                stateLock.unlock()
            case .ping(let nanos):
                link.send(.pong(nanos))
            case .hello, .config, .frame:
                break  // not meaningful from the tablet mid-session
            }
        }

        stateLock.lock()
        let failure = sourceFailure
        stateLock.unlock()
        if let failure { throw SessionError.sourceFailed(failure) }
    }

    private func readHello() throws -> Hello {
        // adb accepts the TCP connection even when nothing is listening on the
        // tablet, so a silent peer has to be timed out.
        let watchdog = DispatchWorkItem { [socket] in socket.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + configuration.helloTimeout, execute: watchdog)
        defer { watchdog.cancel() }

        guard let first = try link.readMessage() else { throw SessionError.noHello }
        guard case .hello(let hello) = first else { throw SessionError.unexpectedFirstMessage(first.name) }
        guard hello.version == Message.protocolVersion else {
            throw SessionError.versionMismatch(tablet: hello.version)
        }
        return hello
    }

    /// Encodes a new image, or re-encodes the last one when `buffer` is nil.
    private func submit(_ buffer: CVPixelBuffer?) {
        encodeLock.lock()
        defer { encodeLock.unlock() }
        guard let encoder, let image = buffer ?? lastBuffer else { return }
        lastBuffer = image
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        let pts = max(now, lastPtsMicros + 1)
        lastPtsMicros = pts
        encoder.encode(image, ptsMicros: pts)
    }

    /// Sends a fresh keyframe now. The screen may be static (no new frames are
    /// captured while nothing changes), so the last image is encoded again.
    private func refresh() {
        // Hop threads before touching the encoder: this can be reached from
        // inside the encoder's own callback, which may run while `submit`
        // still holds the encode lock.
        refreshQueue.async { [weak self] in
            guard let self else { return }
            self.encodeLock.lock()
            self.encoder?.requestKeyframe()
            self.encodeLock.unlock()
            self.submit(nil)
        }
    }

    private func forward(_ frame: EncodedFrame) {
        let config = frame.parameterSets.map { Config(width: streamSize.width, height: streamSize.height, data: $0) }
        link.sendFrame(config: config, frame: Frame(ptsMicros: frame.ptsMicros, keyframe: frame.keyframe, data: frame.data))
    }

    private func sourceDied(_ reason: String) {
        stateLock.lock()
        sourceFailure = reason
        stateLock.unlock()
        link.close()
    }

    private func setLastPong(_ time: TimeInterval) {
        stateLock.lock()
        lastPongAt = time
        stateLock.unlock()
    }

    private func startHeartbeat() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "extend.session.heartbeat"))
        var previous = link.snapshot
        var previousTime = ProcessInfo.processInfo.systemUptime
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, !self.link.isClosed else { return }
            let now = ProcessInfo.processInfo.systemUptime

            self.stateLock.lock()
            let silentFor = now - self.lastPongAt
            let roundTrip = self.roundTripMillis
            self.stateLock.unlock()
            if silentFor > self.configuration.pongTimeout {
                self.onWarning?("the tablet stopped responding")
                self.link.close()
                return
            }
            self.link.send(.ping(DispatchTime.now().uptimeNanoseconds))

            let current = self.link.snapshot
            let elapsed = max(now - previousTime, 0.001)
            self.onStats?(SessionStats(
                framesPerSecond: Double(current.framesSent - previous.framesSent) / elapsed,
                megabitsPerSecond: Double(current.bytesSent - previous.bytesSent) * 8 / 1_000_000 / elapsed,
                roundTripMillis: roundTrip,
                framesDropped: current.framesDropped))
            previous = current
            previousTime = now
        }
        timer.resume()
        return timer
    }

    /// Runs async work to completion from a plain thread.
    private static func runBlocking<T>(timeout: TimeInterval, onTimeout: Error, _ operation: @escaping () async throws -> T) throws -> T {
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                box.result = Result<T, Error>.success(try await operation())
            } catch {
                box.result = Result<T, Error>.failure(error)
            }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success, let result = box.result else { throw onTimeout }
        return try result.get()
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

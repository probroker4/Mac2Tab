import ExtendCore
import Foundation

public enum ControllerState: Equatable, Sendable {
    case adbMissing
    case waitingForDevice
    /// The tablet is plugged in but has not approved this Mac for USB debugging.
    case unauthorized(serial: String)
    case deviceNotReady(serial: String, state: String)
    case needsScreenRecording
    case preparing(serial: String, step: String)
    case connecting(serial: String)
    /// Connected over USB, but the tablet app is not open.
    case waitingForTabletApp(serial: String)
    case streaming(serial: String, summary: String)
    case paused
    case failed(message: String)
}

public enum ControllerError: Error, CustomStringConvertible {
    case tabletAppMissing
    case forwardFailed(String)
    case installBlocked
    case installFailed(String)

    public var description: String {
        switch self {
        case .tabletAppMissing:
            return "the Mac2Tab app is not installed on the tablet and no APK is bundled with this Mac app"
        case .installBlocked:
            return "The tablet refused to install the Mac2Tab app. On the tablet, open Settings > Additional settings > Developer options, turn on \"Install via USB\", then choose Reconnect. If the tablet shows an install prompt, tap Install."
        case .installFailed(let output):
            return "could not install the tablet app: \(output)"
        case .forwardFailed(let output):
            return "could not set up the USB tunnel: \(output)"
        }
    }
}

/// Watches for a tablet over adb and keeps a stream session running to it.
public final class DeviceController: @unchecked Sendable {
    public static let tabletPackage = "dev.extend.tablet"
    public static let tabletActivity = "dev.extend.tablet/.MainActivity"
    public static let tabletSocketName = "extend"

    /// Called on a background thread whenever the state changes.
    public var onStateChange: ((ControllerState) -> Void)?
    /// Called about once a second while streaming; nil when streaming stops.
    public var onStats: ((SessionStats?) -> Void)?
    /// Diagnostic lines (state changes, warnings). Must be cheap and thread-safe.
    public var onLog: ((String) -> Void)?

    private let apkURL: URL?
    private let apkVersionCode: Int?
    private let condition = NSCondition()
    private let keeper = DisplayKeeper()
    /// How long after opening the tablet app a silent socket is just "still starting".
    private let launchGrace: TimeInterval = 6

    // Guarded by `condition`.
    private var configuration: SessionConfiguration
    private var devices: [AdbDevice] = []
    private var launched: Set<String> = []
    private var forwardedPorts: [String: UInt16] = [:]
    private var modelNames: [String: String] = [:]
    private var paused = false
    private var stopping = false
    private var started = false
    private var wantLaunch = false
    private var wantInstall = false
    private var wake = false
    private var session: StreamSession?
    private var sessionSerial: String?
    private var state: ControllerState = .waitingForDevice
    private var tracker: Process?

    public init(configuration: SessionConfiguration = SessionConfiguration(), apkURL: URL?, apkVersionCode: Int?) {
        self.configuration = configuration
        self.apkURL = apkURL
        self.apkVersionCode = apkVersionCode
    }

    public func start() {
        condition.lock()
        let shouldStart = !started
        started = true
        condition.unlock()
        guard shouldStart else { return }
        let thread = Thread { [weak self] in self?.runLoop() }
        thread.name = "extend.controller"
        thread.start()
    }

    public func stop() {
        condition.lock()
        stopping = true
        let session = self.session
        let tracker = self.tracker
        condition.broadcast()
        condition.unlock()
        session?.stop()
        tracker?.terminate()
        keeper.removeNow()
    }

    public var currentState: ControllerState {
        condition.lock()
        defer { condition.unlock() }
        return state
    }

    public var currentConfiguration: SessionConfiguration {
        condition.lock()
        defer { condition.unlock() }
        return configuration
    }

    public var isPaused: Bool {
        condition.lock()
        defer { condition.unlock() }
        return paused
    }

    /// Applies new settings; a running session restarts with them.
    public func update(_ change: (inout SessionConfiguration) -> Void) {
        condition.lock()
        let before = configuration
        change(&configuration)
        let changed = configuration != before
        let session = self.session
        condition.unlock()
        if changed { session?.stop() }
    }

    public func setPaused(_ paused: Bool) {
        condition.lock()
        self.paused = paused
        if !paused { wantLaunch = true }
        let session = self.session
        wake = true
        condition.broadcast()
        condition.unlock()
        if paused { session?.stop() }
    }

    /// Opens the tablet app again and reconnects.
    public func reconnect(reinstall: Bool = false) {
        condition.lock()
        wantLaunch = true
        if reinstall { wantInstall = true }
        paused = false
        let session = self.session
        wake = true
        condition.broadcast()
        condition.unlock()
        session?.stop()
    }

    // MARK: - Main loop

    private func runLoop() {
        guard let adb = waitForAdb() else { return }
        startTracking(adb)

        var consecutiveFailures = 0
        var launchedAt: [String: Date] = [:]

        // This thread lives as long as the app, so each pass gets its own
        // autorelease pool; otherwise system objects from every session would
        // accumulate (and a virtual display could outlive its session).
        while autoreleasepool(invoking: { runOnce(adb, &consecutiveFailures, &launchedAt) }) {}
    }

    /// One pass of the main loop. Returns false when shutting down.
    private func runOnce(_ adb: Adb, _ consecutiveFailures: inout Int, _ launchedAt: inout [String: Date]) -> Bool {
        guard let target = waitForTarget() else { return false }

        if !Permissions.canCaptureScreen {
            publish(.needsScreenRecording)
            return pause(seconds: 2)
        }

        var streamed = false
        do {
                if target.launch {
                    try prepare(adb, serial: target.serial, forceInstall: target.install)
                    markLaunched(target.serial)
                    launchedAt[target.serial] = Date()
                }
                let port = try forwardedPort(adb, serial: target.serial)
                if !isWaitingForTabletApp(target.serial) { publish(.connecting(serial: target.serial)) }

                let socket: SocketStream
                do {
                    socket = try SocketStream.connect(port: port)
                } catch {
                    forgetForward(target.serial)  // the tunnel is gone; rebuild it next time
                    throw error
                }

                var settings = currentConfiguration
                settings.displayName = "Mac2Tab (\(modelName(adb, serial: target.serial)))"
                settings.displaySerial = Self.stableSerial(target.serial)
                let session = StreamSession(socket: socket, configuration: settings, hooks: .keeping(keeper))
                session.onStarted = { [weak self] info in
                    streamed = true
                    self?.publish(.streaming(serial: target.serial, summary: "\(info.geometry.description), \(info.fps) fps"))
                }
                session.onStats = { [weak self] stats in self?.onStats?(stats) }
                session.onWarning = { [weak self] message in self?.onLog?("warning: \(message)") }
                setSession(session, serial: target.serial)
                defer {
                    setSession(nil, serial: nil)
                    onStats?(nil)
                }
                try session.run()
                consecutiveFailures = 0
            } catch SessionError.noHello {
                consecutiveFailures = 0
                // Right after opening the tablet app it needs a moment before it listens.
                let startingUp = launchedAt[target.serial].map { Date().timeIntervalSince($0) < launchGrace } ?? false
                if startingUp { return pause(seconds: 0.3) }
                publish(.waitingForTabletApp(serial: target.serial))
            } catch {
                if isStopping { return false }
                consecutiveFailures += 1
                publish(.failed(message: Self.describe(error)))
                // Back off so a persistent failure does not spin (or flash a display) every second.
                pause(seconds: min(2 * Double(consecutiveFailures), 15))
            }
        if isPausedOrStopping { keeper.removeNow() }
        // After a real session ends (cable pulled, app closed, settings
        // changed) try again shortly; while nothing answers, poll gently.
        return pause(seconds: streamed ? 0.5 : 1)
    }

    private struct Target {
        var serial: String
        var launch: Bool
        var install: Bool
    }

    /// Blocks until there is a ready device to connect to. Nil means shutting down.
    private func waitForTarget() -> Target? {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if stopping { return nil }
            if paused {
                keeper.removeNow()
                setStateLocked(.paused)
            } else if let ready = devices.first(where: \.isReady) {
                let launch = wantLaunch || !launched.contains(ready.serial)
                let install = wantInstall
                wantLaunch = false
                wantInstall = false
                return Target(serial: ready.serial, launch: launch, install: install)
            } else if let other = devices.first {
                setStateLocked(other.state == "unauthorized"
                    ? .unauthorized(serial: other.serial)
                    : .deviceNotReady(serial: other.serial, state: other.state))
            } else {
                setStateLocked(.waitingForDevice)
            }
            condition.wait()
        }
    }

    // MARK: - adb

    private func waitForAdb() -> Adb? {
        while true {
            if let path = Adb.locate() {
                let adb = Adb(path: path)
                if (try? adb.startServer()) != nil { return adb }
            }
            publish(.adbMissing)
            if !pause(seconds: 5) { return nil }
        }
    }

    private func startTracking(_ adb: Adb) {
        if isStopping { return }
        do {
            let process = try adb.trackDevices(
                onChange: { [weak self] devices in self?.devicesChanged(devices) },
                onExit: { [weak self] in
                    // The adb daemon went away (killed, upgraded). Start over shortly.
                    guard let self, !self.isStopping else { return }
                    self.devicesChanged([])
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                        _ = try? adb.startServer()
                        self.startTracking(adb)
                    }
                })
            condition.lock()
            tracker = process
            let stopNow = stopping
            condition.unlock()
            if stopNow { process.terminate() }
        } catch {
            publish(.failed(message: Self.describe(error)))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.startTracking(adb)
            }
        }
    }

    private func devicesChanged(_ current: [AdbDevice]) {
        condition.lock()
        devices = current
        let ready = Set(current.filter(\.isReady).map(\.serial))
        // Forget per-connection facts for devices that left, so replugging starts fresh.
        launched.formIntersection(ready)
        forwardedPorts = forwardedPorts.filter { ready.contains($0.key) }
        let orphaned = sessionSerial.map { !ready.contains($0) } ?? false
        let session = orphaned ? self.session : nil
        condition.broadcast()
        condition.unlock()
        session?.stop()
    }

    private func prepare(_ adb: Adb, serial: String, forceInstall: Bool) throws {
        publish(.preparing(serial: serial, step: "Checking the tablet app"))
        let dumpsys = try adb.run(["shell", "dumpsys", "package", Self.tabletPackage], serial: serial)
        let installed = AdbParse.versionCode(fromDumpsys: dumpsys.output)

        let outdated: Bool
        if let installed, let bundled = apkVersionCode { outdated = installed < bundled } else { outdated = false }
        if let apkURL, forceInstall || installed == nil || outdated {
            publish(.preparing(serial: serial, step: "Installing the tablet app"))
            let result = try adb.run(["install", "-r", apkURL.path], serial: serial, timeout: 180)
            if result.status != 0 || result.output.contains("Failure [") {
                // Xiaomi, Redmi and POCO tablets block adb installs until
                // "Install via USB" is switched on; some others show a prompt
                // that times out. Both report INSTALL_FAILED_USER_RESTRICTED.
                if result.output.contains("INSTALL_FAILED_USER_RESTRICTED") { throw ControllerError.installBlocked }
                let reason = result.output.split(separator: "\n").last.map(String.init) ?? "adb install failed"
                throw ControllerError.installFailed(reason)
            }
        } else if installed == nil {
            throw ControllerError.tabletAppMissing
        }

        publish(.preparing(serial: serial, step: "Opening the tablet app"))
        _ = try? adb.run(["shell", "input", "keyevent", "KEYCODE_WAKEUP"], serial: serial, timeout: 10)
        try adb.check(["shell", "am", "start", "-n", Self.tabletActivity], serial: serial, timeout: 20)
    }

    private func forwardedPort(_ adb: Adb, serial: String) throws -> UInt16 {
        condition.lock()
        let known = forwardedPorts[serial]
        condition.unlock()
        if let known { return known }

        // tcp:0 lets adb pick a free port and print it.
        let output = try adb.check(["forward", "tcp:0", "localabstract:\(Self.tabletSocketName)"], serial: serial, timeout: 15)
        guard let port = UInt16(output.trimmingCharacters(in: .whitespacesAndNewlines)), port != 0 else {
            throw ControllerError.forwardFailed(output)
        }
        condition.lock()
        forwardedPorts[serial] = port
        condition.unlock()
        return port
    }

    private func forgetForward(_ serial: String) {
        condition.lock()
        forwardedPorts[serial] = nil
        condition.unlock()
    }

    private func modelName(_ adb: Adb, serial: String) -> String {
        condition.lock()
        let known = modelNames[serial]
        condition.unlock()
        if let known { return known }
        let output = (try? adb.run(["shell", "getprop", "ro.product.model"], serial: serial, timeout: 10).output) ?? ""
        let name = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = name.isEmpty || name.count > 40 ? "Tablet" : name
        condition.lock()
        modelNames[serial] = model
        condition.unlock()
        return model
    }

    // MARK: - State

    private var isStopping: Bool {
        condition.lock()
        defer { condition.unlock() }
        return stopping
    }

    private func markLaunched(_ serial: String) {
        condition.lock()
        launched.insert(serial)
        condition.unlock()
    }

    private func setSession(_ session: StreamSession?, serial: String?) {
        condition.lock()
        self.session = session
        self.sessionSerial = serial
        let stopNow = session != nil && (stopping || paused)
        condition.unlock()
        if stopNow { session?.stop() }
    }

    private func isWaitingForTabletApp(_ serial: String) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if case .waitingForTabletApp(serial) = state { return true }
        return false
    }

    private var isPausedOrStopping: Bool {
        condition.lock()
        defer { condition.unlock() }
        return paused || stopping
    }

    private func publish(_ newState: ControllerState) {
        condition.lock()
        setStateLocked(newState)
        condition.unlock()
    }

    /// Call with `condition` held.
    private func setStateLocked(_ newState: ControllerState) {
        guard newState != state else { return }
        state = newState
        onLog?("state: \(newState)")
        let handler = onStateChange
        // Deliver outside the lock so a handler can call back into the controller.
        DispatchQueue.global(qos: .userInitiated).async { handler?(newState) }
    }

    /// Sleeps, but wakes early for shutdown, pause changes or device changes.
    /// Returns false when shutting down.
    @discardableResult
    private func pause(seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        condition.lock()
        defer { condition.unlock() }
        wake = false
        while !stopping && !wake {
            if !condition.wait(until: deadline) { break }
        }
        return !stopping
    }

    private static func describe(_ error: Error) -> String {
        // Our own error enums describe themselves; system errors carry a localized message.
        if type(of: error) is NSError.Type { return (error as NSError).localizedDescription }
        return String(describing: error)
    }

    /// A display serial number derived from the tablet's adb serial (FNV-1a),
    /// so macOS recognises the same tablet next time.
    public static func stableSerial(_ serial: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in serial.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return hash == 0 ? 1 : hash
    }
}

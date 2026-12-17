import Foundation

public struct AdbDevice: Equatable, Sendable {
    public var serial: String
    /// `device` when usable; otherwise `unauthorized`, `offline`, `no permissions`, ...
    public var state: String

    public init(serial: String, state: String) {
        self.serial = serial
        self.state = state
    }

    public var isReady: Bool { state == "device" }
}

public enum AdbParse {
    /// Parses `adb devices` output or a `track-devices` payload: one
    /// `serial<TAB>state` per line. Header and daemon chatter lines are skipped.
    public static func devices(fromListing text: String) -> [AdbDevice] {
        var devices: [AdbDevice] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.hasPrefix("*") || line.hasPrefix("List of devices") { continue }
            guard let tab = line.firstIndex(of: "\t") else { continue }
            let serial = line[line.startIndex..<tab].trimmingCharacters(in: .whitespaces)
            // `adb devices -l` appends ` product:... model:...` after the state.
            var state = line[line.index(after: tab)...].trimmingCharacters(in: .whitespaces)
            if let range = state.range(of: #"\s+\w+:"#, options: .regularExpression) {
                state = String(state[state.startIndex..<range.lowerBound])
            }
            guard !serial.isEmpty, !state.isEmpty else { continue }
            devices.append(AdbDevice(serial: serial, state: state))
        }
        return devices
    }

    /// Extracts `versionCode=N` from `dumpsys package <name>`. Nil when the package is absent.
    public static func versionCode(fromDumpsys text: String) -> Int? {
        guard let range = text.range(of: #"versionCode=(\d+)"#, options: .regularExpression) else { return nil }
        return Int(text[range].dropFirst("versionCode=".count))
    }
}

/// Parses the `adb track-devices` stream: repeated `<4 hex digits length><payload>`.
public struct TrackDevicesParser {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ data: Data) {
        buffer.append(data)
    }

    /// Returns the next complete device list, or nil if more bytes are needed.
    /// Throws if the stream is not in the expected format.
    public mutating func next() throws -> [AdbDevice]? {
        guard buffer.count >= 4 else { return nil }
        let header = String(decoding: buffer.prefix(4), as: UTF8.self)
        guard header.utf8.count == 4, let length = Int(header, radix: 16) else {
            throw AdbError.unexpectedOutput("track-devices header \(header.debugDescription)")
        }
        guard buffer.count >= 4 + length else { return nil }
        let payload = buffer.dropFirst(4).prefix(length)
        let devices = AdbParse.devices(fromListing: String(decoding: payload, as: UTF8.self))
        buffer = Data(buffer.dropFirst(4 + length))
        return devices
    }
}

public enum AdbError: Error, CustomStringConvertible {
    case notFound
    case launchFailed(String)
    case timedOut(String)
    case failed(command: String, status: Int32, output: String)
    case unexpectedOutput(String)

    public var description: String {
        switch self {
        case .notFound:
            return "adb was not found. Install Android platform-tools (brew install android-platform-tools) or set EXTEND_ADB."
        case .launchFailed(let why):
            return "could not start adb: \(why)"
        case .timedOut(let command):
            return "adb \(command) timed out"
        case .failed(let command, let status, let output):
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return "adb \(command) exited with \(status)" + (detail.isEmpty ? "" : ": \(detail)")
        case .unexpectedOutput(let what):
            return "unexpected adb output: \(what)"
        }
    }
}

public struct AdbResult: Sendable {
    public var status: Int32
    public var output: String
}

public final class Adb: @unchecked Sendable {
    public let path: String

    public init(path: String) {
        self.path = path
    }

    /// Finds adb: `EXTEND_ADB`, the Android SDK, Homebrew, then `PATH`.
    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment,
                              fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        var candidates: [String] = []
        if let explicit = environment["EXTEND_ADB"], !explicit.isEmpty { candidates.append(explicit) }
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let sdk = environment[key], !sdk.isEmpty { candidates.append(sdk + "/platform-tools/adb") }
        }
        if let home = environment["HOME"], !home.isEmpty {
            candidates.append(home + "/Library/Android/sdk/platform-tools/adb")
        }
        candidates.append("/opt/homebrew/bin/adb")
        candidates.append("/usr/local/bin/adb")
        for directory in (environment["PATH"] ?? "").split(separator: ":") where !directory.isEmpty {
            candidates.append(directory + "/adb")
        }
        return candidates.first(where: fileExists)
    }

    /// Runs adb and returns its combined output. Throws on timeout; does not
    /// throw on a nonzero exit (use `check` for that).
    public func run(_ arguments: [String], serial: String? = nil, timeout: TimeInterval = 30) throws -> AdbResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = (serial.map { ["-s", $0] } ?? []) + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            throw AdbError.launchFailed(error.localizedDescription)
        }

        let collected = Collected()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            collected.set(pipe.fileHandleForReading.readDataToEndOfFile())
            drained.signal()
        }

        let command = arguments.joined(separator: " ")
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 2)
            throw AdbError.timedOut(command)
        }
        // The adb daemon may inherit the pipe and keep it open, so do not wait for EOF forever.
        _ = drained.wait(timeout: .now() + 1)
        return AdbResult(status: process.terminationStatus, output: String(decoding: collected.get(), as: UTF8.self))
    }

    /// Like `run`, but a nonzero exit is an error.
    @discardableResult
    public func check(_ arguments: [String], serial: String? = nil, timeout: TimeInterval = 30) throws -> String {
        let result = try run(arguments, serial: serial, timeout: timeout)
        guard result.status == 0 else {
            throw AdbError.failed(command: arguments.joined(separator: " "), status: result.status, output: result.output)
        }
        return result.output
    }

    /// Starts the adb daemon if needed. Output is discarded so the daemon cannot hold our pipe.
    public func startServer(timeout: TimeInterval = 15) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["start-server"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            throw AdbError.launchFailed(error.localizedDescription)
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            throw AdbError.timedOut("start-server")
        }
        guard process.terminationStatus == 0 else {
            throw AdbError.failed(command: "start-server", status: process.terminationStatus, output: "")
        }
    }

    /// Streams device-list changes until the returned process is terminated or adb exits.
    /// `onChange` and `onExit` are called on a background queue.
    public func trackDevices(onChange: @escaping ([AdbDevice]) -> Void, onExit: @escaping () -> Void) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["track-devices"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw AdbError.launchFailed(error.localizedDescription)
        }
        DispatchQueue.global(qos: .utility).async {
            var parser = TrackDevicesParser()
            let handle = pipe.fileHandleForReading
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                parser.append(chunk)
                do {
                    while let devices = try parser.next() { onChange(devices) }
                } catch {
                    process.terminate()
                    break
                }
            }
            onExit()
        }
        return process
    }
}

private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.lock()
        data = value
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

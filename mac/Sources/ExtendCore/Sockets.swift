import Darwin
import Foundation

public enum SocketError: Error, CustomStringConvertible {
    case posix(operation: String, code: Int32)
    case invalidAddress(String)
    case closed

    public var description: String {
        switch self {
        case .posix(let operation, let code):
            return "\(operation) failed: \(String(cString: strerror(code)))"
        case .invalidAddress(let address):
            return "invalid address \(address)"
        case .closed:
            return "connection closed"
        }
    }
}

/// A blocking TCP stream. Reads happen on one thread; writes may come from any
/// thread and are serialized. `close()` unblocks a reader stuck in `read`.
public final class SocketStream: @unchecked Sendable {
    private let fd: Int32
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var isShutDown = false

    init(fd: Int32, sendTimeout: TimeInterval) {
        self.fd = fd
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // A stalled peer must surface as an error instead of blocking the sender forever.
        var timeout = timeval(tv_sec: Int(sendTimeout), tv_usec: Int32((sendTimeout - sendTimeout.rounded(.down)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit {
        Darwin.close(fd)
    }

    public static func connect(host: String = "127.0.0.1", port: UInt16, sendTimeout: TimeInterval = 5) throws -> SocketStream {
        var address = try makeAddress(host: host, port: port)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.posix(operation: "socket", code: errno) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            throw SocketError.posix(operation: "connect", code: code)
        }
        return SocketStream(fd: fd, sendTimeout: sendTimeout)
    }

    /// Shrinks the kernel send buffer so a slow link pushes back on the sender
    /// quickly instead of hiding hundreds of milliseconds of video in a queue.
    public func setSendBufferSize(_ bytes: Int) {
        var size = Int32(clamping: bytes)
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Blocks until some bytes arrive. Returns empty data at end of stream.
    public func read(maxLength: Int = 64 * 1024) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: maxLength)
        while true {
            let count = recv(fd, &buffer, maxLength, 0)
            if count > 0 { return Data(buffer[0..<count]) }
            if count == 0 { return Data() }
            if errno == EINTR { continue }
            if isClosed { return Data() }
            throw SocketError.posix(operation: "recv", code: errno)
        }
    }

    public func writeAll(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var sent = 0
            while sent < raw.count {
                let count = send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                if count > 0 {
                    sent += count
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    if isClosed { throw SocketError.closed }
                    throw SocketError.posix(operation: "send", code: count == 0 ? EPIPE : errno)
                }
            }
        }
    }

    public var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isShutDown
    }

    /// Idempotent. The descriptor itself is released when the object is freed,
    /// so a thread still inside `read` never sees a recycled descriptor.
    public func close() {
        stateLock.lock()
        let already = isShutDown
        isShutDown = true
        stateLock.unlock()
        if !already { shutdown(fd, SHUT_RDWR) }
    }
}

/// Listens on a loopback port. Used by tests and the loopback probe to stand in for the tablet.
public final class SocketListener: @unchecked Sendable {
    private let fd: Int32
    public let port: UInt16

    public init(port: UInt16 = 0) throws {
        var address = try makeAddress(host: "127.0.0.1", port: port)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.posix(operation: "socket", code: errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw SocketError.posix(operation: "bind/listen", code: code)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else {
            let code = errno
            Darwin.close(fd)
            throw SocketError.posix(operation: "getsockname", code: code)
        }
        self.fd = fd
        self.port = UInt16(bigEndian: actual.sin_port)
    }

    deinit {
        Darwin.close(fd)
    }

    public func accept(sendTimeout: TimeInterval = 5) throws -> SocketStream {
        while true {
            let client = Darwin.accept(fd, nil, nil)
            if client >= 0 { return SocketStream(fd: client, sendTimeout: sendTimeout) }
            if errno == EINTR { continue }
            throw SocketError.posix(operation: "accept", code: errno)
        }
    }

    public func close() {
        shutdown(fd, SHUT_RDWR)
    }
}

private func makeAddress(host: String, port: UInt16) throws -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
        throw SocketError.invalidAddress(host)
    }
    return address
}

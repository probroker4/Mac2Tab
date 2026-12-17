import Foundation

// Wire protocol between the Mac and the tablet. See protocol/PROTOCOL.md.
// Every message is `[type: u8][length: u32][payload]`, big-endian.

public enum ProtocolError: Error, Equatable, CustomStringConvertible {
    case unknownType(UInt8)
    case truncated(String)
    case trailingBytes(String)
    case invalidValue(String)
    case payloadTooLarge(Int)

    public var description: String {
        switch self {
        case .unknownType(let type): return "unknown message type \(type)"
        case .truncated(let what): return "truncated \(what)"
        case .trailingBytes(let what): return "unexpected trailing bytes in \(what)"
        case .invalidValue(let what): return "invalid value: \(what)"
        case .payloadTooLarge(let size): return "payload of \(size) bytes exceeds the limit"
        }
    }
}

public struct Hello: Equatable, Sendable {
    public var version: UInt16
    public var width: UInt32
    public var height: UInt32
    public var dpi: UInt32
    public var refreshMilliHz: UInt32

    public init(version: UInt16 = Message.protocolVersion, width: UInt32, height: UInt32, dpi: UInt32, refreshMilliHz: UInt32) {
        self.version = version
        self.width = width
        self.height = height
        self.dpi = dpi
        self.refreshMilliHz = refreshMilliHz
    }
}

public struct Config: Equatable, Sendable {
    public var width: UInt32
    public var height: UInt32
    /// Annex-B parameter sets (SPS then PPS for H.264).
    public var data: Data

    public init(width: UInt32, height: UInt32, data: Data) {
        self.width = width
        self.height = height
        self.data = data
    }
}

public struct Frame: Equatable, Sendable {
    public var ptsMicros: UInt64
    public var keyframe: Bool
    /// Annex-B access unit.
    public var data: Data

    public init(ptsMicros: UInt64, keyframe: Bool, data: Data) {
        self.ptsMicros = ptsMicros
        self.keyframe = keyframe
        self.data = data
    }
}

public enum TouchAction: UInt8, Sendable {
    case down = 0
    case move = 1
    case up = 2
    case cancel = 3

    public var name: String {
        switch self {
        case .down: return "down"
        case .move: return "move"
        case .up: return "up"
        case .cancel: return "cancel"
        }
    }
}

public struct Pointer: Equatable, Sendable {
    public var id: UInt8
    /// Position normalized to 0...65535 across the tablet surface.
    public var x: UInt16
    public var y: UInt16

    public init(id: UInt8, x: UInt16, y: UInt16) {
        self.id = id
        self.x = x
        self.y = y
    }
}

/// A snapshot of the pointers that are down *after* the event described by `action`.
public struct Touch: Equatable, Sendable {
    public var action: TouchAction
    public var timeMillis: UInt32
    public var pointers: [Pointer]

    public init(action: TouchAction, timeMillis: UInt32, pointers: [Pointer]) {
        self.action = action
        self.timeMillis = timeMillis
        self.pointers = pointers
    }
}

public enum Message: Equatable, Sendable {
    case hello(Hello)
    case config(Config)
    case frame(Frame)
    case touch(Touch)
    case keyframeRequest
    case ping(UInt64)
    case pong(UInt64)

    public static let protocolVersion: UInt16 = 1
    public static let headerSize = 5
    public static let maxPayload = 16 * 1024 * 1024

    public var type: UInt8 {
        switch self {
        case .hello: return 1
        case .config: return 2
        case .frame: return 3
        case .touch: return 4
        case .keyframeRequest: return 5
        case .ping: return 6
        case .pong: return 7
        }
    }

    public func encode() -> Data {
        var payload = ByteWriter()
        switch self {
        case .hello(let hello):
            payload.u16(hello.version)
            payload.u32(hello.width)
            payload.u32(hello.height)
            payload.u32(hello.dpi)
            payload.u32(hello.refreshMilliHz)
        case .config(let config):
            payload.u32(config.width)
            payload.u32(config.height)
            payload.bytes(config.data)
        case .frame(let frame):
            payload.u64(frame.ptsMicros)
            payload.u8(frame.keyframe ? 1 : 0)
            payload.bytes(frame.data)
        case .touch(let touch):
            precondition(touch.pointers.count <= 255, "a touch carries at most 255 pointers")
            payload.u8(touch.action.rawValue)
            payload.u32(touch.timeMillis)
            payload.u8(UInt8(touch.pointers.count))
            for pointer in touch.pointers {
                payload.u8(pointer.id)
                payload.u16(pointer.x)
                payload.u16(pointer.y)
            }
        case .keyframeRequest:
            break
        case .ping(let nanos), .pong(let nanos):
            payload.u64(nanos)
        }
        var out = ByteWriter(capacity: Message.headerSize + payload.data.count)
        out.u8(type)
        out.u32(UInt32(payload.data.count))
        out.bytes(payload.data)
        return out.data
    }

    public static func decode(type: UInt8, payload: Data) throws -> Message {
        var reader = ByteReader(payload)
        let message: Message
        switch type {
        case 1:
            message = .hello(Hello(
                version: try reader.u16("HELLO"),
                width: try reader.u32("HELLO"),
                height: try reader.u32("HELLO"),
                dpi: try reader.u32("HELLO"),
                refreshMilliHz: try reader.u32("HELLO")))
        case 2:
            message = .config(Config(
                width: try reader.u32("CONFIG"),
                height: try reader.u32("CONFIG"),
                data: reader.rest()))
        case 3:
            let pts = try reader.u64("FRAME")
            let flags = try reader.u8("FRAME")
            message = .frame(Frame(ptsMicros: pts, keyframe: flags & 1 == 1, data: reader.rest()))
        case 4:
            let rawAction = try reader.u8("TOUCH")
            guard let action = TouchAction(rawValue: rawAction) else {
                throw ProtocolError.invalidValue("touch action \(rawAction)")
            }
            let time = try reader.u32("TOUCH")
            let count = Int(try reader.u8("TOUCH"))
            var pointers: [Pointer] = []
            pointers.reserveCapacity(count)
            for _ in 0..<count {
                pointers.append(Pointer(
                    id: try reader.u8("TOUCH"),
                    x: try reader.u16("TOUCH"),
                    y: try reader.u16("TOUCH")))
            }
            message = .touch(Touch(action: action, timeMillis: time, pointers: pointers))
        case 5:
            message = .keyframeRequest
        case 6:
            message = .ping(try reader.u64("PING"))
        case 7:
            message = .pong(try reader.u64("PONG"))
        default:
            throw ProtocolError.unknownType(type)
        }
        guard reader.isAtEnd else { throw ProtocolError.trailingBytes(message.name) }
        return message
    }

    /// Decodes exactly one whole message; fails if bytes are missing or left over.
    public static func decode(_ data: Data) throws -> Message {
        var parser = MessageParser()
        parser.append(data)
        guard let message = try parser.next() else { throw ProtocolError.truncated("message") }
        guard parser.bufferedCount == 0 else { throw ProtocolError.trailingBytes("message") }
        return message
    }

    public var name: String {
        switch self {
        case .hello: return "HELLO"
        case .config: return "CONFIG"
        case .frame: return "FRAME"
        case .touch: return "TOUCH"
        case .keyframeRequest: return "KEYFRAME_REQ"
        case .ping: return "PING"
        case .pong: return "PONG"
        }
    }
}

extension Message: CustomStringConvertible {
    /// Canonical text form. It is part of the cross-language test contract
    /// (protocol/vectors.tsv), so the Kotlin side prints the same thing.
    public var description: String {
        switch self {
        case .hello(let h):
            return "HELLO version=\(h.version) width=\(h.width) height=\(h.height) dpi=\(h.dpi) refreshMilliHz=\(h.refreshMilliHz)"
        case .config(let c):
            return "CONFIG width=\(c.width) height=\(c.height) data=\(c.data.hexString)"
        case .frame(let f):
            return "FRAME ptsMicros=\(f.ptsMicros) keyframe=\(f.keyframe) data=\(f.data.hexString)"
        case .touch(let t):
            let pointers = t.pointers.map { "\($0.id):\($0.x),\($0.y)" }.joined(separator: " ")
            return "TOUCH action=\(t.action.name) timeMillis=\(t.timeMillis) pointers=[\(pointers)]"
        case .keyframeRequest:
            return "KEYFRAME_REQ"
        case .ping(let nanos):
            return "PING nanos=\(nanos)"
        case .pong(let nanos):
            return "PONG nanos=\(nanos)"
        }
    }
}

/// Incremental parser: feed it bytes as they arrive, pull whole messages out.
public struct MessageParser {
    private var buffer = Data()
    private var offset = 0

    public init() {}

    public var bufferedCount: Int { buffer.count - offset }

    public mutating func append(_ data: Data) {
        if offset > 0, offset >= 64 * 1024 || offset == buffer.count {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
            offset = 0
        }
        buffer.append(data)
    }

    public mutating func next() throws -> Message? {
        guard bufferedCount >= Message.headerSize else { return nil }
        let base = buffer.startIndex + offset
        let type = buffer[base]
        let length = Int(buffer[base + 1]) << 24 | Int(buffer[base + 2]) << 16
            | Int(buffer[base + 3]) << 8 | Int(buffer[base + 4])
        guard length <= Message.maxPayload else { throw ProtocolError.payloadTooLarge(length) }
        guard bufferedCount >= Message.headerSize + length else { return nil }
        let start = base + Message.headerSize
        let payload = Data(buffer[start..<(start + length)])
        offset += Message.headerSize + length
        return try Message.decode(type: type, payload: payload)
    }
}

struct ByteWriter {
    private(set) var data: Data

    init(capacity: Int = 32) {
        data = Data()
        data.reserveCapacity(capacity)
    }

    mutating func u8(_ value: UInt8) { data.append(value) }
    mutating func u16(_ value: UInt16) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ value: UInt64) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
    mutating func bytes(_ value: Data) { data.append(value) }
}

struct ByteReader {
    private let data: Data
    private var index: Data.Index

    init(_ data: Data) {
        self.data = data
        self.index = data.startIndex
    }

    var isAtEnd: Bool { index == data.endIndex }

    private mutating func take(_ count: Int, _ what: String) throws -> Data.SubSequence {
        guard data.endIndex - index >= count else { throw ProtocolError.truncated(what) }
        defer { index += count }
        return data[index..<(index + count)]
    }

    mutating func u8(_ what: String) throws -> UInt8 {
        try take(1, what).first!
    }

    mutating func u16(_ what: String) throws -> UInt16 {
        try take(2, what).reduce(UInt16(0)) { $0 << 8 | UInt16($1) }
    }

    mutating func u32(_ what: String) throws -> UInt32 {
        try take(4, what).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    mutating func u64(_ what: String) throws -> UInt64 {
        try take(8, what).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    mutating func rest() -> Data {
        defer { index = data.endIndex }
        return Data(data[index..<data.endIndex])
    }
}

extension Data {
    public var hexString: String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(count * 2)
        for byte in self {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    public init?(hexString: String) {
        let chars = Array(hexString.utf8)
        guard chars.count % 2 == 0 else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
            default: return nil
            }
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            bytes.append(hi << 4 | lo)
            i += 2
        }
        self.init(bytes)
    }
}

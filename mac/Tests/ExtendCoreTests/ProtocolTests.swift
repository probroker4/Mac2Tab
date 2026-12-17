import Foundation
import Testing

@testable import ExtendCore

struct Vector {
    let name: String
    let bytes: Data
    let description: String
}

func loadVectors() throws -> [Vector] {
    // mac/Tests/ExtendCoreTests/ProtocolTests.swift -> repository root
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let text = try String(contentsOf: root.appendingPathComponent("protocol/vectors.tsv"), encoding: .utf8)
    return try text.split(separator: "\n").map { line in
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        try #require(fields.count == 3, "bad vector line: \(line)")
        let bytes = try #require(Data(hexString: String(fields[1])), "bad hex in \(fields[0])")
        return Vector(name: String(fields[0]), bytes: bytes, description: String(fields[2]))
    }
}

@Suite struct ProtocolVectorTests {
    @Test func everyVectorDecodesToItsDescription() throws {
        let vectors = try loadVectors()
        #expect(vectors.count >= 7)
        for vector in vectors {
            let message = try Message.decode(vector.bytes)
            #expect(message.description == vector.description, "\(vector.name)")
        }
    }

    @Test func everyVectorReencodesToTheSameBytes() throws {
        for vector in try loadVectors() {
            let message = try Message.decode(vector.bytes)
            #expect(message.encode() == vector.bytes, "\(vector.name)")
        }
    }

    @Test func vectorsCoverEveryMessageType() throws {
        let types = Set(try loadVectors().map { $0.bytes[0] })
        #expect(types == Set(1...7))
    }
}

@Suite struct MessageParserTests {
    @Test func parsesMessagesSplitAcrossArbitraryChunks() throws {
        let messages: [Message] = [
            .hello(Hello(width: 2560, height: 1600, dpi: 320, refreshMilliHz: 60000)),
            .frame(Frame(ptsMicros: 42, keyframe: true, data: Data(repeating: 0xab, count: 5000))),
            .keyframeRequest,
            .touch(Touch(action: .move, timeMillis: 7, pointers: [Pointer(id: 1, x: 2, y: 3)])),
            .pong(99),
        ]
        let stream = messages.reduce(Data()) { $0 + $1.encode() }
        for chunkSize in [1, 2, 3, 7, 64, 4096, stream.count] {
            var parser = MessageParser()
            var decoded: [Message] = []
            var index = 0
            while index < stream.count {
                let end = min(index + chunkSize, stream.count)
                parser.append(stream.subdata(in: index..<end))
                while let message = try parser.next() { decoded.append(message) }
                index = end
            }
            #expect(decoded == messages, "chunk size \(chunkSize)")
            #expect(parser.bufferedCount == 0)
        }
    }

    @Test func compactsItsBufferOverALongStream() throws {
        var parser = MessageParser()
        let frame = Message.frame(Frame(ptsMicros: 1, keyframe: false, data: Data(repeating: 1, count: 40_000)))
        let encoded = frame.encode()
        for _ in 0..<50 {
            parser.append(encoded)
            #expect(try parser.next() == frame)
            #expect(try parser.next() == nil)
        }
        #expect(parser.bufferedCount == 0)
    }

    @Test func returnsNilUntilTheWholeMessageArrives() throws {
        var parser = MessageParser()
        let encoded = Message.ping(5).encode()
        parser.append(encoded.prefix(encoded.count - 1))
        #expect(try parser.next() == nil)
        parser.append(encoded.suffix(1))
        #expect(try parser.next() == .ping(5))
    }

    @Test func rejectsUnknownTypes() {
        var parser = MessageParser()
        parser.append(Data([0x63, 0, 0, 0, 0]))
        #expect(throws: ProtocolError.unknownType(0x63)) { try parser.next() }
    }

    @Test func rejectsOversizedPayloadsBeforeBuffering() {
        var parser = MessageParser()
        parser.append(Data([3, 0xff, 0xff, 0xff, 0xff]))
        #expect(throws: ProtocolError.payloadTooLarge(0xffff_ffff)) { try parser.next() }
    }

    @Test func rejectsTruncatedAndOverlongPayloads() {
        // HELLO needs 18 payload bytes.
        #expect(throws: ProtocolError.truncated("HELLO")) {
            try Message.decode(type: 1, payload: Data(repeating: 0, count: 17))
        }
        #expect(throws: ProtocolError.trailingBytes("HELLO")) {
            try Message.decode(type: 1, payload: Data(repeating: 0, count: 19))
        }
        #expect(throws: ProtocolError.trailingBytes("KEYFRAME_REQ")) {
            try Message.decode(type: 5, payload: Data([0]))
        }
        // TOUCH declaring two pointers but carrying one.
        #expect(throws: ProtocolError.truncated("TOUCH")) {
            try Message.decode(type: 4, payload: Data([1, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0]))
        }
        #expect(throws: ProtocolError.invalidValue("touch action 9")) {
            try Message.decode(type: 4, payload: Data([9, 0, 0, 0, 0, 0]))
        }
    }

    @Test func ignoresUnknownFrameFlagBits() throws {
        let payload = Data([0, 0, 0, 0, 0, 0, 0, 1, 0b1111_1110, 0xaa])
        #expect(try Message.decode(type: 3, payload: payload) == .frame(Frame(ptsMicros: 1, keyframe: false, data: Data([0xaa]))))
    }

    @Test func decodingASliceUsesItsOwnIndices() throws {
        let padded = Data([0xee, 0xee]) + Message.ping(0x0102030405060708).encode()
        let slice = padded[2...]
        #expect(try Message.decode(Data(slice)) == .ping(0x0102030405060708))
        #expect(try Message.decode(type: 6, payload: slice[7...]) == .ping(0x0102030405060708))
    }
}

@Suite struct HexTests {
    @Test func roundTrips() {
        let data = Data([0x00, 0x0f, 0xa0, 0xff])
        #expect(data.hexString == "000fa0ff")
        #expect(Data(hexString: "000FA0ff") == data)
        #expect(Data(hexString: "") == Data())
    }

    @Test func rejectsMalformedInput() {
        #expect(Data(hexString: "abc") == nil)
        #expect(Data(hexString: "zz") == nil)
    }
}

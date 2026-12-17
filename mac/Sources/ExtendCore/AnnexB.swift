import Foundation

/// H.264 byte-stream helpers. VideoToolbox emits length-prefixed NAL units
/// (AVCC); MediaCodec on the tablet wants start-code-prefixed ones (Annex B).
public enum AnnexB {
    public static let startCode = Data([0, 0, 0, 1])

    public enum ConversionError: Error, Equatable {
        case unsupportedLengthSize(Int)
        case truncatedLength(at: Int)
        case truncatedUnit(at: Int, declared: Int, available: Int)
        case emptyUnit(at: Int)
    }

    /// Converts `[length][nal][length][nal]...` into `00 00 00 01 nal 00 00 00 01 nal ...`.
    public static func fromLengthPrefixed(_ data: Data, lengthSize: Int = 4) throws -> Data {
        guard (1...4).contains(lengthSize) else { throw ConversionError.unsupportedLengthSize(lengthSize) }
        var out = Data()
        out.reserveCapacity(data.count + 16)
        let end = data.endIndex
        var index = data.startIndex
        while index < end {
            let position = index - data.startIndex
            guard end - index >= lengthSize else { throw ConversionError.truncatedLength(at: position) }
            var length = 0
            for i in 0..<lengthSize {
                length = length << 8 | Int(data[index + i])
            }
            index += lengthSize
            guard length > 0 else { throw ConversionError.emptyUnit(at: position) }
            guard end - index >= length else {
                throw ConversionError.truncatedUnit(at: position, declared: length, available: end - index)
            }
            out.append(startCode)
            out.append(data[index..<(index + length)])
            index += length
        }
        return out
    }

    /// Joins raw NAL units into an Annex-B stream.
    public static func join(_ units: [Data]) -> Data {
        var out = Data()
        out.reserveCapacity(units.reduce(0) { $0 + $1.count + 4 })
        for unit in units {
            out.append(startCode)
            out.append(unit)
        }
        return out
    }

    /// Splits an Annex-B stream into raw NAL units (start codes removed).
    /// Accepts both 3-byte and 4-byte start codes.
    public static func units(in stream: Data) -> [Data] {
        let bytes = [UInt8](stream)
        var units: [Data] = []
        var unitStart: Int? = nil
        var i = 0
        func close(at end: Int) {
            guard let start = unitStart else { return }
            // A NAL unit never ends in 0x00, so trailing zeros belong to the next start code.
            var stop = end
            while stop > start, bytes[stop - 1] == 0 { stop -= 1 }
            if stop > start { units.append(Data(bytes[start..<stop])) }
        }
        while i + 2 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                close(at: i)
                unitStart = i + 3
                i += 3
            } else {
                i += 1
            }
        }
        close(at: bytes.count)
        return units
    }

    /// The H.264 `nal_unit_type` (5 = IDR slice, 7 = SPS, 8 = PPS, 1 = non-IDR slice).
    public static func h264UnitType(_ unit: Data) -> UInt8? {
        unit.first.map { $0 & 0x1f }
    }
}

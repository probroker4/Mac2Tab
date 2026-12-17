import Foundation

public enum ScalingMode: String, CaseIterable, Sendable {
    /// Size the desktop from the tablet's pixel density, like Android does for its own UI.
    case auto
    /// Exactly two tablet pixels per point: sharpest, least room.
    case retina
    /// One tablet pixel per point: most room, small text on dense panels.
    case native
}

/// How a tablet surface maps onto a macOS virtual display.
///
/// Three sizes are involved:
/// - `point*`: the desktop size macOS lays windows out in.
/// - `backing*`: the pixels macOS renders (2x the points when `hiDPI`).
/// - `stream*`: the pixels captured, encoded and shown on the tablet. This
///   always matches the tablet surface, so capture rescales when the backing
///   size differs (the same thing macOS does for "scaled" resolutions).
public struct DisplayGeometry: Equatable, Sendable {
    public let streamWidth: Int
    public let streamHeight: Int
    public let pointWidth: Int
    public let pointHeight: Int
    public let hiDPI: Bool
    public let widthMillimeters: Double
    public let heightMillimeters: Double

    public var backingWidth: Int { hiDPI ? pointWidth * 2 : pointWidth }
    public var backingHeight: Int { hiDPI ? pointHeight * 2 : pointHeight }

    public static let minimumSide = 320
    public static let maximumSide = 8192

    public static func fit(surfaceWidth: Int, surfaceHeight: Int, dpi: Int, scaling: ScalingMode) -> DisplayGeometry {
        // H.264 4:2:0 needs even dimensions.
        let width = even(min(max(surfaceWidth, minimumSide), maximumSide))
        let height = even(min(max(surfaceHeight, minimumSide), maximumSide))
        let density = dpi > 0 ? Double(dpi) : 160

        let scale: Double
        switch scaling {
        case .auto: scale = min(max(density / 160, 1), 3)
        case .retina: scale = 2
        case .native: scale = 1
        }
        // Below ~1.25x a Retina backing store buys little and costs 4x the pixels.
        let hiDPI = scale >= 1.25
        let pointWidth = max(even(Int((Double(width) / scale).rounded())), 2)
        let pointHeight = max(even(Int((Double(height) / scale).rounded())), 2)

        return DisplayGeometry(
            streamWidth: width,
            streamHeight: height,
            pointWidth: pointWidth,
            pointHeight: pointHeight,
            hiDPI: hiDPI,
            widthMillimeters: Double(width) / density * 25.4,
            heightMillimeters: Double(height) / density * 25.4)
    }

    private static func even(_ value: Int) -> Int { value & ~1 }
}

extension DisplayGeometry: CustomStringConvertible {
    public var description: String {
        "\(pointWidth)x\(pointHeight) pt\(hiDPI ? " @2x" : ""), streamed at \(streamWidth)x\(streamHeight)"
    }
}

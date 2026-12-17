import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Something that produces frames to encode: the live display, or a test pattern.
public protocol FrameSource: AnyObject {
    /// `onFrame` is called on a background queue for each new image.
    /// `onStop` is called once if the source dies on its own.
    func start(onFrame: @escaping (CVPixelBuffer) -> Void, onStop: @escaping (String) -> Void) async throws
    func stop() async
}

public enum CaptureError: Error, CustomStringConvertible {
    case permissionDenied
    case displayNotFound(CGDirectDisplayID)
    case failed(String)

    public var description: String {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is needed. Allow Mac2Tab in System Settings > Privacy & Security > Screen & System Audio Recording, then reopen it."
        case .displayNotFound(let id):
            return "the virtual display (\(id)) is not available for capture"
        case .failed(let why):
            return "screen capture failed: \(why)"
        }
    }
}

/// Captures one display with ScreenCaptureKit, scaled to the requested size.
public final class DisplayCapturer: NSObject, FrameSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let displayID: CGDirectDisplayID
    private let width: Int
    private let height: Int
    private let fps: Int
    private let queue = DispatchQueue(label: "extend.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var onFrame: ((CVPixelBuffer) -> Void)?
    private var onStop: ((String) -> Void)?

    public init(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int) {
        self.displayID = displayID
        self.width = width
        self.height = height
        self.fps = fps
    }

    public func start(onFrame: @escaping (CVPixelBuffer) -> Void, onStop: @escaping (String) -> Void) async throws {
        self.onFrame = onFrame
        self.onStop = onStop

        // A display created a moment ago can take a beat to be listed.
        var found: SCDisplay?
        for attempt in 0..<20 {
            let content: SCShareableContent
            do {
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            } catch {
                throw Self.translate(error)
            }
            found = content.displays.first { $0.displayID == displayID }
            if found != nil { break }
            if attempt < 19 { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        guard let display = found else { throw CaptureError.displayNotFound(displayID) }

        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = true
        configuration.queueDepth = 4

        let stream = SCStream(
            filter: SCContentFilter(display: display, excludingWindows: []),
            configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
        } catch {
            throw Self.translate(error)
        }
        self.stream = stream
    }

    public func stop() async {
        guard let stream else { return }
        self.stream = nil
        onStop = nil
        try? await stream.stopCapture()
        onFrame = nil
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }  // idle and blank frames carry no new image
        onFrame?(pixelBuffer)
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let handler = onStop
        onStop = nil
        handler?(Self.translate(error).description)
    }

    private static func translate(_ error: Error) -> CaptureError {
        let nsError = error as NSError
        // -3801: the user declined TCC authorization for screen capture.
        if nsError.domain == SCStreamErrorDomain, nsError.code == -3801 {
            return .permissionDenied
        }
        if !CGPreflightScreenCaptureAccess() {
            return .permissionDenied
        }
        return .failed(nsError.localizedDescription)
    }
}

/// Generates a moving test pattern. Used to prove the encode and transport
/// pipeline without needing Screen Recording permission or a real display.
public final class SyntheticFrameSource: FrameSource, @unchecked Sendable {
    private let width: Int
    private let height: Int
    private let fps: Int
    private let lock = NSLock()
    private var running = false
    private var thread: Thread?

    public init(width: Int, height: Int, fps: Int) {
        self.width = width
        self.height = height
        self.fps = fps
    }

    public func start(onFrame: @escaping (CVPixelBuffer) -> Void, onStop: @escaping (String) -> Void) async throws {
        setRunning(true)
        let interval = 1.0 / Double(fps)
        let thread = Thread { [weak self] in
            var index = 0
            while let self, self.isRunning {
                if let buffer = Self.makeFrame(width: self.width, height: self.height, index: index) {
                    onFrame(buffer)
                }
                index += 1
                Thread.sleep(forTimeInterval: interval)
            }
        }
        thread.name = "extend.synthetic-frames"
        thread.start()
        self.thread = thread
    }

    public func stop() async {
        setRunning(false)
    }

    private func setRunning(_ value: Bool) {
        lock.lock()
        running = value
        lock.unlock()
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// An NV12 frame: a diagonal luma gradient that shifts every frame, with a
    /// bright vertical bar that sweeps across, on neutral chroma.
    public static func makeFrame(width: Int, height: Int, index: Int) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &created)
        guard status == kCVReturnSuccess, let buffer = created else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        if let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let barStart = (index * 16) % max(width - 32, 1)
            var row = [UInt8](repeating: 0, count: width)
            for y in 0..<height {
                for x in 0..<width {
                    row[x] = UInt8(16 + ((x / 4 + y / 4 + index * 2) % 200))
                }
                for x in barStart..<min(barStart + 32, width) { row[x] = 235 }
                memcpy(luma + y * stride, row, width)
            }
        }
        if let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            memset(chroma, 128, stride * CVPixelBufferGetHeightOfPlane(buffer, 1))
        }
        return buffer
    }
}

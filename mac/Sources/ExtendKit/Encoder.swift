import CoreMedia
import CoreVideo
import ExtendCore
import Foundation
import VideoToolbox

public struct EncodedFrame: Sendable {
    public let ptsMicros: UInt64
    public let keyframe: Bool
    /// Annex-B access unit (slices only).
    public let data: Data
    /// Annex-B SPS + PPS, present on keyframes.
    public let parameterSets: Data?
}

public struct EncoderSettings: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var fps: Int
    public var bitsPerSecond: Int

    public init(width: Int, height: Int, fps: Int, bitsPerSecond: Int) {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitsPerSecond = bitsPerSecond
    }
}

public enum EncoderError: Error, CustomStringConvertible {
    case sessionCreationFailed(OSStatus)
    case prepareFailed(OSStatus)

    public var description: String {
        switch self {
        case .sessionCreationFailed(let status):
            return "could not create the H.264 encoder (VideoToolbox error \(status)); the resolution may be too large for hardware encoding"
        case .prepareFailed(let status):
            return "the H.264 encoder would not start (VideoToolbox error \(status))"
        }
    }
}

/// Hardware H.264 encoder tuned for interactive latency: no frame reordering,
/// no lookahead, keyframes only on demand.
public final class H264Encoder: @unchecked Sendable {
    public let settings: EncoderSettings
    /// True when VideoToolbox accepted its low-latency rate controller.
    public let usesLowLatencyRateControl: Bool
    /// Called on a VideoToolbox thread for every encoded frame, in order.
    public var onFrame: ((EncodedFrame) -> Void)?
    public var onError: ((String) -> Void)?

    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var keyframeWanted = true

    public init(settings: EncoderSettings) throws {
        self.settings = settings

        var created: VTCompressionSession?
        func create(_ specification: CFDictionary?) -> OSStatus {
            VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(settings.width),
                height: Int32(settings.height),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: specification,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &created)
        }

        let lowLatency = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue] as CFDictionary
        var status = create(lowLatency)
        var lowLatencyAccepted = status == noErr && created != nil
        if !lowLatencyAccepted {
            created = nil
            status = create(nil)
        }
        guard status == noErr, let session = created else {
            throw EncoderError.sessionCreationFailed(status)
        }
        // If the low-latency controller was accepted but cannot take a bitrate, fall back too.
        if lowLatencyAccepted,
           VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: settings.bitsPerSecond as CFNumber) != noErr {
            VTCompressionSessionInvalidate(session)
            created = nil
            status = create(nil)
            guard status == noErr, created != nil else { throw EncoderError.sessionCreationFailed(status) }
            lowLatencyAccepted = false
        }
        let active = created!
        self.session = active
        self.usesLowLatencyRateControl = lowLatencyAccepted

        func set(_ key: CFString, _ value: CFTypeRef) {
            // Individual properties are best-effort: encoders differ in what they support.
            _ = VTSessionSetProperty(active, key: key, value: value)
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_AverageBitRate, settings.bitsPerSecond as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, settings.fps as CFNumber)
        // Keyframes are large and cause latency spikes, so only send them when
        // asked. A long interval remains as a safety net.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (settings.fps * 600) as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 600 as CFNumber)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        if !lowLatencyAccepted {
            // Cap bursts at 1.5x the average over one second: [bytes, seconds].
            let limit = [(settings.bitsPerSecond * 3 / 2 / 8) as CFNumber, 1 as CFNumber] as CFArray
            set(kVTCompressionPropertyKey_DataRateLimits, limit)
        }

        let prepared = VTCompressionSessionPrepareToEncodeFrames(active)
        guard prepared == noErr else {
            VTCompressionSessionInvalidate(active)
            self.session = nil
            throw EncoderError.prepareFailed(prepared)
        }
    }

    deinit {
        invalidate()
    }

    /// The next encoded frame will be a keyframe.
    public func requestKeyframe() {
        lock.lock()
        keyframeWanted = true
        lock.unlock()
    }

    public func setBitrate(_ bitsPerSecond: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let session else { return }
        _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitsPerSecond as CFNumber)
    }

    /// Submits a frame. Timestamps must increase.
    public func encode(_ pixelBuffer: CVPixelBuffer, ptsMicros: UInt64) {
        lock.lock()
        guard let session else {
            lock.unlock()
            return
        }
        let forceKeyframe = keyframeWanted
        keyframeWanted = false
        lock.unlock()

        let properties = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let pts = CMTime(value: CMTimeValue(clamping: ptsMicros), timescale: 1_000_000)
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, flags, sampleBuffer in
            self?.handleOutput(status: status, flags: flags, sampleBuffer: sampleBuffer, ptsMicros: ptsMicros, wasForcedKeyframe: forceKeyframe)
        }
        if status != noErr {
            if forceKeyframe { requestKeyframe() }
            onError?("encoder rejected a frame (VideoToolbox error \(status))")
        }
    }

    /// Waits for in-flight frames to be emitted.
    public func flush() {
        lock.lock()
        let session = self.session
        lock.unlock()
        if let session { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) }
    }

    public func invalidate() {
        lock.lock()
        let session = self.session
        self.session = nil
        lock.unlock()
        if let session { VTCompressionSessionInvalidate(session) }
    }

    private func handleOutput(status: OSStatus, flags: VTEncodeInfoFlags, sampleBuffer: CMSampleBuffer?, ptsMicros: UInt64, wasForcedKeyframe: Bool) {
        guard status == noErr, !flags.contains(.frameDropped), let sampleBuffer,
              let block = CMSampleBufferGetDataBuffer(sampleBuffer)
        else {
            // A dropped keyframe must be asked for again or the tablet would wait forever.
            if wasForcedKeyframe { requestKeyframe() }
            if status != noErr { onError?("encoder failed on a frame (VideoToolbox error \(status))") }
            return
        }

        let length = CMBlockBufferGetDataLength(block)
        var lengthPrefixed = Data(count: length)
        let copied = lengthPrefixed.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copied == kCMBlockBufferNoErr else {
            if wasForcedKeyframe { requestKeyframe() }
            return
        }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        var unitLengthSize = 4
        var parameterSets: Data? = nil
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var count = 0
            var headerLength: Int32 = 0
            let probed = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
            if probed == noErr {
                if headerLength > 0 { unitLengthSize = Int(headerLength) }
                if isKeyframe {
                    var sets: [Data] = []
                    for index in 0..<count {
                        var pointer: UnsafePointer<UInt8>?
                        var size = 0
                        let fetched = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                            format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                        if fetched == noErr, let pointer, size > 0 {
                            sets.append(Data(bytes: pointer, count: size))
                        }
                    }
                    if !sets.isEmpty { parameterSets = AnnexB.join(sets) }
                }
            }
        }

        guard let annexB = try? AnnexB.fromLengthPrefixed(lengthPrefixed, lengthSize: unitLengthSize) else {
            if wasForcedKeyframe { requestKeyframe() }
            onError?("encoder produced a malformed frame")
            return
        }
        if isKeyframe, parameterSets == nil {
            // Without SPS/PPS the tablet cannot start decoding from this frame.
            requestKeyframe()
            onError?("encoder produced a keyframe without parameter sets")
            return
        }
        onFrame?(EncodedFrame(ptsMicros: ptsMicros, keyframe: isKeyframe, data: annexB, parameterSets: parameterSets))
    }
}

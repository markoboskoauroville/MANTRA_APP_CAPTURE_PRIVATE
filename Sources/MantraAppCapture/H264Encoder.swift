import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Hardware-accelerated H.264 encoder (VideoToolbox) producing AVCC-format frames for Matroska.
final class H264Encoder {
    struct Frame {
        let timestampMs: Int64
        let keyframe: Bool
        let data: [UInt8]
    }

    enum EncoderError: Error, CustomStringConvertible {
        case createFailed(OSStatus)
        var description: String {
            switch self {
            case let .createFailed(status): return "Could not create the H.264 encoder (error \(status))."
            }
        }
    }

    /// Called once, with the `avcC` decoder configuration record, before the first frame.
    var onFormat: (([UInt8]) -> Void)?
    var onFrame: ((Frame) -> Void)?
    var onError: ((String) -> Void)?

    private var session: VTCompressionSession?
    private var sentFormat = false
    private var lastTimestampMs: Int64 = -1

    init(width: Int, height: Int, fps: Int, bitrateKbps: Int) throws {
        var created: VTCompressionSession?
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created)
        guard status == noErr, let session = created else { throw EncoderError.createFailed(status) }
        self.session = session

        let bitsPerSecond = bitrateKbps * 1000
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse) // no B-frames: PTS == DTS
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitsPerSecond))
        // [bytes, seconds]: allow short bursts up to 2x the average (keyframes) within any second.
        set(kVTCompressionPropertyKey_DataRateLimits,
            [NSNumber(value: bitsPerSecond / 8 * 2), NSNumber(value: 1)] as CFArray)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 2))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 2))
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    private func set(_ key: CFString, _ value: CFTypeRef) {
        guard let session else { return }
        VTSessionSetProperty(session, key: key, value: value)
    }

    /// Submit one frame. Timestamps must increase; equal/older ones are nudged forward.
    func encode(_ pixelBuffer: CVPixelBuffer, timestampMs: Int64, forceKeyframe: Bool = false) {
        guard let session else { return }
        let stamp = max(timestampMs, lastTimestampMs + 1)
        lastTimestampMs = stamp
        let properties: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: stamp, timescale: 1000),
            duration: .invalid,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            self?.handleOutput(status: status, sampleBuffer: sampleBuffer)
        }
        if status != noErr { onError?("Video encoder error \(status).") }
    }

    /// Flush all pending frames (their callbacks fire before this returns) and shut the session down.
    func finish() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    // MARK: Output

    private func handleOutput(status: OSStatus, sampleBuffer: CMSampleBuffer?) {
        guard status == noErr else {
            onError?("Video encoder error \(status).")
            return
        }
        guard let sampleBuffer, CMSampleBufferDataIsReady(sampleBuffer) else { return }

        if !sentFormat,
           let description = CMSampleBufferGetFormatDescription(sampleBuffer),
           let avcC = H264Encoder.avcC(from: description) {
            sentFormat = true
            onFormat?(avcC)
        }
        guard sentFormat, let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        let length = CMBlockBufferGetDataLength(block)
        var bytes = [UInt8](repeating: 0, count: length)
        let copyStatus = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &bytes)
        guard copyStatus == kCMBlockBufferNoErr else { return }

        var keyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[CFString: Any]],
            let first = attachments.first,
            let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            keyframe = !notSync
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let milliseconds = CMTimeConvertScale(pts, timescale: 1000, method: .default).value
        onFrame?(Frame(timestampMs: milliseconds, keyframe: keyframe, data: bytes))
    }

    /// The `avcC` box (AVCDecoderConfigurationRecord) for Matroska's CodecPrivate.
    private static func avcC(from description: CMFormatDescription) -> [UInt8]? {
        if let extensions = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms),
            let atoms = extensions as? [String: Any],
            let data = atoms["avcC"] as? Data {
            return [UInt8](data)
        }

        // Fallback: build it from the SPS / PPS parameter sets.
        var parameterSetCount = 0
        var nalHeaderLength: Int32 = 0
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            description, parameterSetIndex: 0, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
            parameterSetCountOut: &parameterSetCount, nalUnitHeaderLengthOut: &nalHeaderLength) == noErr,
            let spsPointer = pointer, size >= 4
        else { return nil }
        let sps = Array(UnsafeBufferPointer(start: spsPointer, count: size))

        pointer = nil
        size = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            description, parameterSetIndex: 1, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
            let ppsPointer = pointer
        else { return nil }
        let pps = Array(UnsafeBufferPointer(start: ppsPointer, count: size))

        var record: [UInt8] = [1, sps[1], sps[2], sps[3], 0xFC | UInt8((nalHeaderLength - 1) & 0x03), 0xE1]
        record += [UInt8(sps.count >> 8), UInt8(sps.count & 0xFF)] + sps
        record += [1, UInt8(pps.count >> 8), UInt8(pps.count & 0xFF)] + pps
        return record
    }
}

import AVFoundation
import CoreMedia

/// Every audio track is normalised to this before AAC encoding: 48 kHz, stereo, interleaved float32.
enum AudioFormats {
    static let sampleRate: Double = 48_000
    static let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2,
                                   interleaved: true)!
    /// AudioSpecificConfig for AAC-LC / 48 kHz / stereo (Matroska CodecPrivate).
    static let aacAudioSpecificConfig: [UInt8] = [0x11, 0x90]
}

enum AudioUtil {
    /// Copy a CMSampleBuffer's PCM payload into an AVAudioPCMBuffer.
    static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: asbd)
        else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }

    /// Peak sample magnitude (0...1) of a PCM buffer.
    static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        var result: Float = 0
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let data = buffer.floatChannelData else { return 0 }
            if buffer.format.isInterleaved {
                let pointer = data[0]
                for i in 0..<(frames * channels) { result = max(result, abs(pointer[i])) }
            } else {
                for c in 0..<channels {
                    let pointer = data[c]
                    for i in 0..<frames { result = max(result, abs(pointer[i])) }
                }
            }
        case .pcmFormatInt16:
            guard let data = buffer.int16ChannelData else { return 0 }
            if buffer.format.isInterleaved {
                let pointer = data[0]
                for i in 0..<(frames * channels) { result = max(result, abs(Float(pointer[i])) / 32768) }
            } else {
                for c in 0..<channels {
                    let pointer = data[c]
                    for i in 0..<frames { result = max(result, abs(Float(pointer[i])) / 32768) }
                }
            }
        default:
            break
        }
        return min(result, 1)
    }
}

/// Converts whatever the capture APIs deliver into `AudioFormats.pcm`.
final class AudioNormalizer {
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioFormat?

    func normalize(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let target = AudioFormats.pcm
        if input.format == target { return input }

        if converter == nil || converterInput != input.format {
            converter = AVAudioConverter(from: input.format, to: target)
            converterInput = input.format
        }
        guard let converter else { return nil }

        let ratio = target.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }

        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error || output.frameLength == 0 { return nil }
        return output
    }
}

/// AAC-LC encoder: feed it exactly 1024 frames of `AudioFormats.pcm`, get back raw AAC packets.
final class AACEncoder {
    static let framesPerPacket = 1024

    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat

    init?(bitrate: Int = 160_000) {
        var description = AudioStreamBasicDescription(
            mSampleRate: AudioFormats.sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(AACEncoder.framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0)
        guard let format = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: AudioFormats.pcm, to: format)
        else { return nil }
        // Setting an unsupported bit rate raises an Objective-C exception, so check first.
        if let allowed = converter.applicableEncodeBitRates, allowed.contains(NSNumber(value: bitrate)) {
            converter.bitRate = bitrate
        }
        self.converter = converter
        self.outputFormat = format
    }

    func encode(_ chunk: AVAudioPCMBuffer) -> [UInt8]? {
        let output = AVAudioCompressedBuffer(format: outputFormat, packetCapacity: 1,
                                             maximumPacketSize: converter.maximumOutputPacketSize)
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return chunk
        }
        guard status != .error, output.packetCount > 0, output.byteLength > 0 else { return nil }
        let bytes = output.data.assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: bytes, count: Int(output.byteLength)))
    }
}

/// One recorded audio track: normalise -> buffer into 1024-frame chunks -> AAC -> timestamped packets.
///
/// Packet timestamps come from a running sample count anchored to the first buffer's capture time,
/// so they stay perfectly regular; the anchor is re-set if the source jumps by more than 200 ms.
/// Not thread-safe: call from one serial queue.
final class AudioTrackPipeline {
    private let normalizer = AudioNormalizer()
    private let encoder: AACEncoder
    private let chunkBuffer: AVAudioPCMBuffer
    private var fifo: [Float] = [] // interleaved stereo
    private var anchorSeconds: Double?
    private var framesFed: Int64 = 0
    private var packetsEmitted: Int64 = 0

    /// (timestamp in ms from recording start, raw AAC packet)
    var onPacket: ((Int64, [UInt8]) -> Void)?

    init?() {
        guard let encoder = AACEncoder(),
              let chunk = AVAudioPCMBuffer(pcmFormat: AudioFormats.pcm,
                                           frameCapacity: AVAudioFrameCount(AACEncoder.framesPerPacket))
        else { return nil }
        self.encoder = encoder
        self.chunkBuffer = chunk
        fifo.reserveCapacity(AACEncoder.framesPerPacket * 8)
    }

    /// - Parameter startSeconds: capture time of the buffer's first frame, relative to the recording start.
    func append(_ input: AVAudioPCMBuffer, startSeconds: Double) {
        guard let normalized = normalizer.normalize(input),
              let channelData = normalized.floatChannelData
        else { return }
        var frames = Int(normalized.frameLength)
        var skip = 0
        var start = startSeconds

        // Audio captured before the recording started is trimmed.
        if start < 0 {
            skip = Int((-start * AudioFormats.sampleRate).rounded())
            if skip >= frames { return }
            frames -= skip
            start = 0
        }

        if let anchor = anchorSeconds {
            let expected = anchor + Double(framesFed + Int64(fifo.count / 2)) / AudioFormats.sampleRate
            if abs(expected - start) > 0.2 {
                fifo.removeAll(keepingCapacity: true)
                anchorSeconds = start
                framesFed = 0
                packetsEmitted = 0
            }
        } else {
            anchorSeconds = start
            framesFed = 0
            packetsEmitted = 0
        }

        fifo.append(contentsOf: UnsafeBufferPointer(start: channelData[0] + skip * 2, count: frames * 2))
        drain()
    }

    private func drain() {
        let chunkSamples = AACEncoder.framesPerPacket * 2
        guard let anchor = anchorSeconds, let destination = chunkBuffer.floatChannelData?[0] else { return }
        while fifo.count >= chunkSamples {
            fifo.withUnsafeBufferPointer { source in
                destination.update(from: source.baseAddress!, count: chunkSamples)
            }
            chunkBuffer.frameLength = AVAudioFrameCount(AACEncoder.framesPerPacket)
            fifo.removeFirst(chunkSamples)
            framesFed += Int64(AACEncoder.framesPerPacket)

            if let packet = encoder.encode(chunkBuffer) {
                let seconds = anchor + Double(packetsEmitted * Int64(AACEncoder.framesPerPacket)) / AudioFormats.sampleRate
                packetsEmitted += 1
                onPacket?(Int64((seconds * 1000).rounded()), packet)
            }
        }
    }
}

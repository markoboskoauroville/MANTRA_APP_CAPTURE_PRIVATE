import AVFoundation
import CoreMedia
import Foundation
import MatroskaKit

/// Records one MKV file: H.264 video + AAC "Application Audio" track + (optional) AAC "Microphone" track.
///
/// All work happens on one serial queue; the public `append…` methods can be called from any thread.
final class Recorder {
    struct Settings {
        var url: URL
        var width: Int
        var height: Int
        var fps: Int
        var bitrateKbps: Int
        var includeMicrophone: Bool
    }

    let settings: Settings

    private let queue = DispatchQueue(label: "mantra.recorder", qos: .userInitiated)
    private let encoder: H264Encoder
    private let appAudio: AudioTrackPipeline
    private let micAudio: AudioTrackPipeline?

    private var writer: MatroskaWriter?
    private var pendingBlocks: [(track: Int, ms: Int64, key: Bool, data: [UInt8])] = []
    private var startTime = CMTime.invalid
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastVideoMs: Int64 = -1
    private var heartbeat: DispatchSourceTimer?
    private var stopped = false

    private let statsLock = NSLock()
    private var _bytesWritten: UInt64 = 0
    private var _error: String?

    var bytesWritten: UInt64 {
        statsLock.lock(); defer { statsLock.unlock() }
        return _bytesWritten
    }

    var errorMessage: String? {
        statsLock.lock(); defer { statsLock.unlock() }
        return _error
    }

    init(settings: Settings) throws {
        self.settings = settings
        encoder = try H264Encoder(width: settings.width, height: settings.height, fps: settings.fps,
                                  bitrateKbps: settings.bitrateKbps)
        guard let app = AudioTrackPipeline() else {
            throw NSError(domain: "Mantra", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Could not create the AAC audio encoder."])
        }
        appAudio = app
        if settings.includeMicrophone {
            guard let mic = AudioTrackPipeline() else {
                throw NSError(domain: "Mantra", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Could not create the AAC audio encoder."])
            }
            micAudio = mic
        } else {
            micAudio = nil
        }

        encoder.onFormat = { [weak self] avcC in
            self?.queue.async { self?.startWriter(avcC: avcC) }
        }
        encoder.onFrame = { [weak self] frame in
            self?.queue.async { self?.emit(track: 1, ms: frame.timestampMs, key: frame.keyframe, data: frame.data) }
        }
        encoder.onError = { [weak self] message in
            self?.queue.async { self?.fail(message) }
        }
        appAudio.onPacket = { [weak self] ms, data in
            self?.emit(track: 2, ms: ms, key: true, data: data)
        }
        micAudio?.onPacket = { [weak self] ms, data in
            self?.emit(track: 3, ms: ms, key: true, data: data)
        }
    }

    // MARK: Control

    /// Start the clock. `initialFrame` (the most recent screen frame) is encoded immediately so the
    /// video starts at t = 0 even when the screen is static.
    func start(initialFrame: CVPixelBuffer?) {
        queue.async {
            self.startTime = CMClockGetTime(CMClockGetHostTimeClock())
            if let frame = initialFrame {
                self.lastPixelBuffer = frame
                self.lastVideoMs = 0
                self.encoder.encode(frame, timestampMs: 0, forceKeyframe: true)
            }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
            timer.setEventHandler { [weak self] in self?.heartbeatTick() }
            timer.resume()
            self.heartbeat = timer
        }
    }

    /// Stop, flush the encoders and finalise the file. `completion` runs on the main queue.
    func stop(completion: @escaping () -> Void) {
        queue.async {
            guard !self.stopped else {
                DispatchQueue.main.async(execute: completion)
                return
            }
            self.stopped = true
            self.heartbeat?.cancel()
            self.heartbeat = nil
            // Flushes the encoder; its output callbacks are queued on this queue ahead of the block below.
            self.encoder.finish()
            self.queue.async {
                if self.writer == nil {
                    self.fail("Nothing was recorded: no video frames arrived from the selected application.")
                }
                self.writer?.finish()
                self.updateStats()
                self.writer = nil
                self.lastPixelBuffer = nil
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    // MARK: Input (any thread)

    func appendVideo(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        queue.async {
            guard !self.stopped, self.startTime.isValid else { return }
            let ms = self.milliseconds(since: presentationTime)
            guard ms >= 0 else { return } // captured before the recording started
            self.lastPixelBuffer = pixelBuffer
            self.lastVideoMs = ms
            self.encoder.encode(pixelBuffer, timestampMs: ms)
        }
    }

    func appendAppAudio(_ sampleBuffer: CMSampleBuffer) {
        queue.async { self.appendAudio(sampleBuffer, to: self.appAudio) }
    }

    func appendMicrophoneAudio(_ sampleBuffer: CMSampleBuffer) {
        queue.async {
            if let mic = self.micAudio { self.appendAudio(sampleBuffer, to: mic) }
        }
    }

    // MARK: Internals (on `queue`)

    private func appendAudio(_ sampleBuffer: CMSampleBuffer, to pipeline: AudioTrackPipeline) {
        guard !stopped, startTime.isValid, let pcm = AudioUtil.pcmBuffer(from: sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let seconds = CMTimeGetSeconds(CMTimeSubtract(pts, startTime))
        pipeline.append(pcm, startSeconds: seconds)
    }

    private func milliseconds(since time: CMTime) -> Int64 {
        Int64((CMTimeGetSeconds(CMTimeSubtract(time, startTime)) * 1000).rounded())
    }

    /// Screen content that does not change produces no new frames; repeat the last one so the
    /// video track keeps a pulse (and regular keyframes) for as long as we record.
    private func heartbeatTick() {
        guard !stopped, startTime.isValid, let frame = lastPixelBuffer else { return }
        let now = milliseconds(since: CMClockGetTime(CMClockGetHostTimeClock()))
        if now - lastVideoMs >= 1000 {
            lastVideoMs = now
            encoder.encode(frame, timestampMs: now)
        }
    }

    private func startWriter(avcC: [UInt8]) {
        guard writer == nil else { return }
        var audioTracks: [MatroskaWriter.AudioConfig] = [
            .init(name: "Application Audio", codecPrivate: AudioFormats.aacAudioSpecificConfig,
                  sampleRate: AudioFormats.sampleRate, channels: 2, isDefault: true),
        ]
        if settings.includeMicrophone {
            audioTracks.append(
                .init(name: "Microphone", codecPrivate: AudioFormats.aacAudioSpecificConfig,
                      sampleRate: AudioFormats.sampleRate, channels: 2, isDefault: false))
        }
        do {
            let created = try MatroskaWriter(
                path: settings.url.path,
                video: .init(width: settings.width, height: settings.height, frameRate: Double(settings.fps),
                             codecPrivate: avcC),
                audio: audioTracks,
                writingApp: "Mantra App Capture")
            writer = created
            for block in pendingBlocks {
                created.addFrame(track: block.track, timestampMs: block.ms, keyframe: block.key, data: block.data)
            }
            pendingBlocks.removeAll()
            updateStats()
        } catch {
            fail("\(error)")
        }
    }

    private func emit(track: Int, ms: Int64, key: Bool, data: [UInt8]) {
        if let writer {
            writer.addFrame(track: track, timestampMs: ms, keyframe: key, data: data)
            updateStats()
        } else {
            // Header not written yet (it needs the encoder's first frame); hold audio until then.
            pendingBlocks.append((track, ms, key, data))
        }
    }

    private func updateStats() {
        statsLock.lock()
        if let writer {
            _bytesWritten = writer.bytesWritten
            if let error = writer.error, _error == nil { _error = error }
        }
        statsLock.unlock()
    }

    private func fail(_ message: String) {
        statsLock.lock()
        if _error == nil { _error = message }
        statsLock.unlock()
    }
}

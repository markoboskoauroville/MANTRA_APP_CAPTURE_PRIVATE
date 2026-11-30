import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Wires the capture sources (app video + app audio, microphone) to the live preview, the level
/// meters and — while recording — the `Recorder`.
///
/// Everything here is touched from capture threads, so it is deliberately *not* main-actor bound;
/// shared state sits behind a lock.
final class CaptureHub {
    let engine = CaptureEngine()
    let microphone = MicCapture()
    let preview = PreviewSink()

    private let lock = NSLock()
    private var _recorder: Recorder?
    private var _latestFrame: CVPixelBuffer?
    private var _appPeak: Float = 0
    private var _micPeak: Float = 0

    init() {
        engine.onVideo = { [weak self] pixelBuffer, time in self?.handleVideo(pixelBuffer, time) }
        engine.onAudio = { [weak self] sampleBuffer in self?.handleAppAudio(sampleBuffer) }
        microphone.onAudio = { [weak self] sampleBuffer in self?.handleMicAudio(sampleBuffer) }
    }

    /// While set, captured frames and audio are fed to the recorder.
    var recorder: Recorder? {
        get { lock.lock(); defer { lock.unlock() }; return _recorder }
        set { lock.lock(); _recorder = newValue; lock.unlock() }
    }

    /// Most recent screen frame (used to start a recording on a static screen).
    var latestFrame: CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        return _latestFrame
    }

    /// Peak levels since the last call (0...1), then reset.
    func takePeaks() -> (app: Float, mic: Float) {
        lock.lock(); defer { lock.unlock() }
        let result = (_appPeak, _micPeak)
        _appPeak = 0
        _micPeak = 0
        return result
    }

    func clearLatestFrame() {
        lock.lock(); _latestFrame = nil; lock.unlock()
    }

    // MARK: Handlers (capture threads)

    private func handleVideo(_ pixelBuffer: CVPixelBuffer, _ time: CMTime) {
        lock.lock()
        _latestFrame = pixelBuffer
        let recorder = _recorder
        lock.unlock()
        preview.submit(pixelBuffer)
        recorder?.appendVideo(pixelBuffer, presentationTime: time)
    }

    private func handleAppAudio(_ sampleBuffer: CMSampleBuffer) {
        if let pcm = AudioUtil.pcmBuffer(from: sampleBuffer) {
            let peak = AudioUtil.peak(of: pcm)
            lock.lock(); _appPeak = max(_appPeak, peak); lock.unlock()
        }
        recorder?.appendAppAudio(sampleBuffer)
    }

    private func handleMicAudio(_ sampleBuffer: CMSampleBuffer) {
        if let pcm = AudioUtil.pcmBuffer(from: sampleBuffer) {
            let peak = AudioUtil.peak(of: pcm)
            lock.lock(); _micPeak = max(_micPeak, peak); lock.unlock()
        }
        recorder?.appendMicrophoneAudio(sampleBuffer)
    }
}

import AVFoundation
import CoreMedia
import Foundation

/// Microphone capture (AVCaptureSession) for the second audio track.
final class MicCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    var onAudio: (@Sendable (CMSampleBuffer) -> Void)?
    var onError: (@Sendable (String) -> Void)?

    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let sessionQueue = DispatchQueue(label: "mantra.mic.session")
    private let sampleQueue = DispatchQueue(label: "mantra.mic.samples", qos: .userInteractive)

    /// All audio input devices, built-in and external (USB, Bluetooth, interfaces).
    static func availableDevices() -> [AVCaptureDevice] {
        if #available(macOS 14.0, *) {
            return AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        } else {
            return AVCaptureDevice.devices(for: .audio)
        }
    }

    func start(deviceID: String) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
            guard let device = AVCaptureDevice(uniqueID: deviceID) else {
                self.onError?("The selected microphone is not available.")
                return
            }
            do {
                let input = try AVCaptureDeviceInput(device: device)
                self.session.beginConfiguration()
                for existing in self.session.inputs { self.session.removeInput(existing) }
                if self.session.canAddInput(input) { self.session.addInput(input) }
                if !self.session.outputs.contains(self.output) {
                    // Ask for 48 kHz stereo float so any device (mono, multichannel, 44.1 kHz) arrives uniform.
                    self.output.audioSettings = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: 48_000,
                        AVNumberOfChannelsKey: 2,
                        AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsFloatKey: true,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false,
                    ]
                    self.output.setSampleBufferDelegate(self, queue: self.sampleQueue)
                    if self.session.canAddOutput(self.output) { self.session.addOutput(self.output) }
                }
                self.session.commitConfiguration()
                self.session.startRunning()
            } catch {
                self.onError?("Could not open the microphone: \(error.localizedDescription)")
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        onAudio?(sampleBuffer)
    }
}

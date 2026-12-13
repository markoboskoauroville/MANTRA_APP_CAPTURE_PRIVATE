import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// ScreenCaptureKit capture of one application (video of that app's windows on the chosen monitor,
/// plus that application's audio) — the same approach as OBS's "macOS Screen Capture" in
/// *Application* mode combined with its "macOS Audio Capture" in *Application Audio* mode.
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Target {
        var display: SCDisplay
        /// The application's processes to capture; empty = the whole display (all desktop audio).
        var applications: [SCRunningApplication]
        /// Applications to leave out when capturing a whole display (this app).
        var excludedApplications: [SCRunningApplication]
        var width: Int
        var height: Int
        var fps: Int
    }

    var onVideo: (@Sendable (CVPixelBuffer, CMTime) -> Void)?
    var onAudio: (@Sendable (CMSampleBuffer) -> Void)?
    var onStopped: (@Sendable (String) -> Void)?

    private var activeStream: SCStream?
    private var activeConfiguration: SCStreamConfiguration?
    /// Whether the pointer is drawn into the frames (the "Capture mouse" check box).
    var showsCursor = true
    private var stopping = false
    private let videoQueue = DispatchQueue(label: "mantra.capture.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "mantra.capture.audio", qos: .userInteractive)

    func start(_ target: Target) async throws {
        let filter: SCContentFilter
        if !target.applications.isEmpty {
            // Like OBS: the display, restricted to one application's windows.
            filter = SCContentFilter(display: target.display, including: target.applications, exceptingWindows: [])
        } else {
            filter = SCContentFilter(display: target.display, excludingApplications: target.excludedApplications,
                                     exceptingWindows: [])
        }

        let configuration = SCStreamConfiguration()
        configuration.width = target.width
        configuration.height = target.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(target.fps))
        configuration.queueDepth = 8
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = showsCursor
        // `backgroundColor` is an unretained (assign) CGColorRef: a temporary colour is freed before
        // ScreenCaptureKit reads it and the app crashes. CGColor.black is a long-lived constant.
        configuration.backgroundColor = CGColor.black
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2

        let newStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        stopping = false
        try await newStream.startCapture()
        activeStream = newStream
        activeConfiguration = configuration
    }

    /// Applies the pointer setting to the running stream, also during a recording.
    func setShowsCursor(_ on: Bool) async {
        showsCursor = on
        guard let stream = activeStream, let configuration = activeConfiguration else { return }
        configuration.showsCursor = on
        try? await stream.updateConfiguration(configuration)
    }

    func stop() async {
        stopping = true
        let current = activeStream
        activeStream = nil
        activeConfiguration = nil
        if let current {
            try? await current.stopCapture()
        }
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            // Only "complete" frames carry new pixels (the others are idle/blank/suspended markers).
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
                let info = attachments.first,
                let rawStatus = info[SCStreamFrameInfo.status] as? Int,
                let status = SCFrameStatus(rawValue: rawStatus),
                status == .complete,
                let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
            else { return }
            onVideo?(pixelBuffer, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        case .audio:
            onAudio?(sampleBuffer)
        @unknown default:
            break
        }
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !stopping else { return }
        onStopped?(error.localizedDescription)
    }
}

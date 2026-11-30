import AppKit
import CoreVideo
import SwiftUI

/// Black, aspect-fit view that shows the most recent captured frame (an IOSurface-backed layer, so
/// the GPU does the scaling and no pixels are copied).
final class PreviewLayerView: NSView {
    private var current: CVPixelBuffer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ pixelBuffer: CVPixelBuffer?) {
        current = pixelBuffer // keep the buffer alive while the layer displays it
        if let pixelBuffer, let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() {
            layer?.contents = surface
        } else {
            layer?.contents = nil
        }
    }
}

/// Hands frames from the capture thread to the preview view, dropping any the UI can't keep up with.
final class PreviewSink {
    weak var view: PreviewLayerView?
    private let lock = NSLock()
    private var pending: CVPixelBuffer?
    private var scheduled = false

    func submit(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        pending = pixelBuffer
        let needsSchedule = !scheduled
        scheduled = true
        lock.unlock()
        if needsSchedule {
            DispatchQueue.main.async { [weak self] in self?.flush() }
        }
    }

    func clear() {
        lock.lock(); pending = nil; lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.view?.show(nil) }
    }

    private func flush() {
        lock.lock()
        let buffer = pending
        pending = nil
        scheduled = false
        lock.unlock()
        if let buffer { view?.show(buffer) }
    }
}

struct PreviewView: NSViewRepresentable {
    let sink: PreviewSink

    func makeNSView(context: Context) -> PreviewLayerView {
        let view = PreviewLayerView()
        sink.view = view
        return view
    }

    func updateNSView(_ nsView: PreviewLayerView, context: Context) {
        sink.view = nsView
    }
}

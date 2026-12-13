import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            preview

            if model.needsScreenPermission {
                permissionBanner
            }

            settings

            recordBar

            if let message = model.errorMessage, !model.needsScreenPermission {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(16)
    }

    // MARK: Preview

    private var preview: some View {
        ZStack {
            PreviewView(sink: model.hub.preview)
                .aspectRatio(model.previewAspect, contentMode: .fit)
                .frame(maxWidth: .infinity)
            if !model.captureRunning {
                Text("Choose a monitor and an application")
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity, minHeight: 220)
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .topLeading) {
            if model.isRecording {
                HStack(spacing: 6) {
                    Circle().fill(.red).frame(width: 10, height: 10)
                    Text("REC \(ContentView.clock(model.elapsed))")
                        .font(.system(.callout, design: .monospaced).bold())
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.6), in: Capsule())
                .padding(10)
            }
        }
    }

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.errorMessage ?? "Screen recording is not allowed yet.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open Screen Recording Settings") { model.openScreenRecordingSettings() }
                Button("Try again") { model.refresh() }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: Settings

    private var settings: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                label("Monitor")
                Picker("Monitor", selection: $model.selectedDisplay) {
                    ForEach(model.displays) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .disabled(locked)
            }
            GridRow {
                label("Application")
                HStack {
                    Picker("Application", selection: $model.selectedApplication) {
                        ForEach(model.applications) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden()
                    .disabled(locked)
                    Button {
                        model.refresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh the list of monitors, applications and microphones")
                    .disabled(locked)
                }
                LevelBar(level: model.appLevel)
            }
            GridRow {
                label("Microphone")
                Picker("Microphone", selection: $model.selectedMicrophone) {
                    ForEach(model.microphones) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .disabled(locked)
                LevelBar(level: model.micLevel)
            }
            GridRow {
                label("Resolution")
                Picker("Resolution", selection: $model.resolution) {
                    ForEach(AppModel.Resolution.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .disabled(locked)
                Color.clear.frame(width: 1, height: 1)
            }
            GridRow {
                label("Bit rate")
                HStack {
                    Picker("Bit rate", selection: $model.bitrateKbps) {
                        ForEach(bitrateChoices, id: \.self) { Text("\($0) kbps").tag($0) }
                    }
                    .labelsHidden()
                    .disabled(locked)
                    Picker("Frame rate", selection: $model.frameRate) {
                        ForEach(AppModel.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 90)
                    .disabled(locked)
                }
                Color.clear.frame(width: 1, height: 1)
            }
            GridRow {
                label("Pointer")
                Toggle("Capture mouse", isOn: $model.captureMouse)
                    .toggleStyle(.checkbox)
                    .help("Draw the mouse pointer into the preview and the recording (applies live)")
                Color.clear.frame(width: 1, height: 1)
            }
        }
    }

    private var bitrateChoices: [Int] {
        var values = AppModel.bitrates
        if !values.contains(model.bitrateKbps) { values.append(model.bitrateKbps); values.sort() }
        return values
    }

    private var locked: Bool { model.isRecording || model.isFinalizing }

    private func label(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
    }

    // MARK: Record bar

    private var recordBar: some View {
        HStack(spacing: 14) {
            Button {
                model.toggleRecording()
            } label: {
                Label(model.isRecording ? "Stop" : "Record",
                      systemImage: model.isRecording ? "stop.fill" : "record.circle")
                    .font(.title3.bold())
                    .frame(minWidth: 120)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.isFinalizing || (!model.isRecording && !model.captureRunning))

            // An AppKit label: the SwiftUI Text here stayed at its old position (over the preview) when the window
            // was resized during a recording.
            StatusLabel(text: statusText, monospaced: model.isRecording,
                        dimmed: !model.isRecording && !model.isFinalizing && model.lastRecording == nil)
                .frame(height: 20)
                .frame(maxWidth: .infinity)
            Button {
                model.revealLastRecording()
            } label: {
                Image(systemName: "folder")
                    .font(.title3)
                    .padding(.vertical, 4)
            }
            .help("Show the latest recording in Finder")
            .accessibilityLabel("Show the latest recording in Finder")
        }
    }

    private var statusText: String {
        if model.isRecording {
            return "\(ContentView.clock(model.elapsed))  ·  \(ContentView.bytes(model.fileSize))"
        }
        if model.isFinalizing { return "Finishing file…" }
        if let url = model.lastRecording {
            return "Saved \(url.lastPathComponent) · \(ContentView.bytes(model.fileSize))"
        }
        return "Saves to your Movies folder as AppCapture_<date>.mkv"
    }

    // MARK: Formatting

    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
}

/// One line of text that AppKit lays out, so it always moves and resizes with the record bar.
struct StatusLabel: NSViewRepresentable {
    let text: String
    let monospaced: Bool
    let dimmed: Bool

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingMiddle
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.stringValue = text
        field.font = monospaced ? .monospacedSystemFont(ofSize: 13, weight: .regular) : .systemFont(ofSize: 12)
        field.textColor = dimmed ? .secondaryLabelColor : .labelColor
    }
}

/// Thin horizontal level meter.
struct LevelBar: View {
    let level: Float

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.25))
                Capsule()
                    .fill(level > 0.92 ? Color.red : (level > 0.75 ? Color.yellow : Color.green))
                    .frame(width: max(0, proxy.size.width * CGFloat(level)))
            }
        }
        .frame(width: 110, height: 8)
    }
}

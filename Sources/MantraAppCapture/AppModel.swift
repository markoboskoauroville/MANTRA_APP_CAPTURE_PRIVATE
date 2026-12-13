import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    struct Option: Identifiable, Hashable {
        let id: String
        let name: String
    }

    enum Resolution: Int, CaseIterable, Identifiable {
        case native = 0, p2160 = 2160, p1440 = 1440, p1080 = 1080, p720 = 720, p480 = 480
        var id: Int { rawValue }
        var label: String { self == .native ? "Native (display size)" : "\(rawValue)p" }
    }

    static let bitrates = [1_000, 2_500, 4_000, 6_000, 8_000, 12_000, 16_000, 20_000, 30_000, 50_000]
    static let frameRates = [24, 30, 60]

    let hub = CaptureHub()

    // MARK: Choices

    @Published private(set) var displays: [Option] = []
    @Published private(set) var applications: [Option] = []
    @Published private(set) var microphones: [Option] = [Option(id: "", name: "None (no microphone track)")]

    @Published var selectedDisplay: String = "" {
        didSet { if oldValue != selectedDisplay { selectionChanged() } }
    }
    @Published var selectedApplication: String = "" {
        didSet { if oldValue != selectedApplication { selectionChanged() } }
    }
    @Published var selectedMicrophone: String = "" {
        didSet {
            if oldValue != selectedMicrophone {
                UserDefaults.standard.set(selectedMicrophone, forKey: "microphone")
                Task { await startMicrophone() }
            }
        }
    }
    @Published var resolution: Resolution = .p1080 {
        didSet {
            if oldValue != resolution {
                UserDefaults.standard.set(resolution.rawValue, forKey: "resolution")
                selectionChanged()
            }
        }
    }
    @Published var frameRate: Int = 30 {
        didSet {
            if oldValue != frameRate {
                UserDefaults.standard.set(frameRate, forKey: "frameRate")
                selectionChanged()
            }
        }
    }
    @Published var bitrateKbps: Int = 8_000 {
        didSet { UserDefaults.standard.set(bitrateKbps, forKey: "bitrateKbps") }
    }

    @Published var captureMouse: Bool = (UserDefaults.standard.object(forKey: "captureMouse") as? Bool) ?? true {
        didSet {
            if oldValue != captureMouse {
                UserDefaults.standard.set(captureMouse, forKey: "captureMouse")
                let on = captureMouse
                Task { await hub.engine.setShowsCursor(on) }
            }
        }
    }

    // MARK: State

    @Published private(set) var isRecording = false
    @Published private(set) var isFinalizing = false
    @Published private(set) var captureRunning = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var fileSize: UInt64 = 0
    @Published private(set) var appLevel: Float = 0
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var needsScreenPermission = false
    @Published private(set) var captureSize: (width: Int, height: Int)?
    @Published private(set) var lastRecording: URL?
    @Published var errorMessage: String?

    var previewAspect: CGFloat {
        if let size = captureSize, size.height > 0 { return CGFloat(size.width) / CGFloat(size.height) }
        return 16.0 / 9.0
    }

    // MARK: Private

    private var displayObjects: [String: SCDisplay] = [:]
    private var applicationObjects: [String: [SCRunningApplication]] = [:]
    private var ownApplications: [SCRunningApplication] = []
    private var suppressRestart = false
    private var restartToken = 0
    private var didBootstrap = false
    private var microphoneRunning = false
    private var recorder: Recorder?
    private var recordingStart = Date()
    private var tickTimer: Timer?
    private var activity: NSObjectProtocol?

    private init() {
        let defaults = UserDefaults.standard
        if let raw = defaults.object(forKey: "resolution") as? Int, let value = Resolution(rawValue: raw) {
            resolution = value
        }
        if let value = defaults.object(forKey: "frameRate") as? Int, AppModel.frameRates.contains(value) {
            frameRate = value
        }
        if let value = defaults.object(forKey: "bitrateKbps") as? Int, value > 0 { bitrateKbps = value }
        selectedMicrophone = defaults.string(forKey: "microphone") ?? ""
        selectedApplication = defaults.string(forKey: "application") ?? ""

        hub.engine.onStopped = { [weak self] message in
            Task { @MainActor in self?.captureStopped(message) }
        }
        hub.microphone.onError = { [weak self] message in
            Task { @MainActor in
                self?.microphoneRunning = false
                self?.errorMessage = message
            }
        }
    }

    // MARK: Start-up

    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        Task {
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
            await refreshSources()
            await startCapture()
            await startMicrophone()
        }
    }

    /// Re-read the monitors, applications and microphones.
    func refresh() {
        Task {
            await refreshSources()
            restartCapture()
        }
    }

    private func refreshSources() async {
        refreshMicrophones()
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            needsScreenPermission = false

            suppressRestart = true
            defer { suppressRestart = false }

            // Monitors
            var displayList: [Option] = []
            displayObjects = [:]
            for (index, display) in content.displays.enumerated() {
                let id = String(display.displayID)
                displayObjects[id] = display
                let size = pixelSize(of: display)
                let name = screenName(for: display.displayID) ?? "Display \(index + 1)"
                displayList.append(Option(id: id, name: "\(name) — \(size.width)×\(size.height)"))
            }
            displays = displayList
            if displayObjects[selectedDisplay] == nil {
                let main = String(CGMainDisplayID())
                selectedDisplay = displayObjects[main] != nil ? main : (displayList.first?.id ?? "")
            }

            // Applications: everything with a window, plus regular (Dock) apps.
            let ownBundle = Bundle.main.bundleIdentifier
            let withWindows = Set(content.windows.compactMap { $0.owningApplication?.processID })
            var grouped: [String: [SCRunningApplication]] = [:]
            var names: [String: String] = [:]
            ownApplications = content.applications.filter { $0.bundleIdentifier == ownBundle }
            for app in content.applications {
                guard !app.applicationName.isEmpty, app.bundleIdentifier != ownBundle else { continue }
                let regular = NSRunningApplication(processIdentifier: app.processID)?.activationPolicy == .regular
                guard withWindows.contains(app.processID) || regular else { continue }
                let id = app.bundleIdentifier.isEmpty ? "pid:\(app.processID)" : app.bundleIdentifier
                grouped[id, default: []].append(app)
                names[id] = names[id] ?? app.applicationName
            }
            applicationObjects = grouped
            var appList = grouped.keys.map { Option(id: $0, name: names[$0] ?? $0) }
            appList.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            applications = [Option(id: "", name: "Entire monitor (all sound)")] + appList
            if !selectedApplication.isEmpty, applicationObjects[selectedApplication] == nil {
                // The remembered application is not running right now; fall back to the whole monitor.
                selectedApplication = ""
            }
        } catch {
            needsScreenPermission = true
            captureRunning = false
            errorMessage = "Screen recording is not allowed yet. Turn on “Mantra App Capture” (or your terminal, if you used `swift run`) under System Settings → Privacy & Security → Screen & System Audio Recording, then reopen the app."
        }
    }

    private func refreshMicrophones() {
        let devices = MicCapture.availableDevices()
        var list = [Option(id: "", name: "None (no microphone track)")]
        list += devices.map { Option(id: $0.uniqueID, name: $0.localizedName) }
        microphones = list
        if selectedMicrophone.isEmpty, UserDefaults.standard.string(forKey: "microphone") == nil,
           let defaultDevice = AVCaptureDevice.default(for: .audio) {
            selectedMicrophone = defaultDevice.uniqueID
        } else if !selectedMicrophone.isEmpty, !devices.contains(where: { $0.uniqueID == selectedMicrophone }) {
            selectedMicrophone = ""
        }
    }

    // MARK: Capture (live preview)

    private func selectionChanged() {
        UserDefaults.standard.set(selectedApplication, forKey: "application")
        guard !suppressRestart else { return }
        restartCapture()
    }

    func restartCapture() {
        guard !isRecording, !isFinalizing else { return }
        restartToken += 1
        let token = restartToken
        Task {
            await hub.engine.stop()
            guard token == restartToken else { return }
            await startCapture()
        }
    }

    private func startCapture() async {
        guard let display = displayObjects[selectedDisplay] else { return }
        let size = outputSize(for: display)
        hub.engine.showsCursor = captureMouse
        let target = CaptureEngine.Target(
            display: display,
            applications: selectedApplication.isEmpty ? [] : (applicationObjects[selectedApplication] ?? []),
            excludedApplications: ownApplications,
            width: size.width, height: size.height, fps: frameRate)
        if !selectedApplication.isEmpty && target.applications.isEmpty { return }
        do {
            hub.clearLatestFrame()
            try await hub.engine.start(target)
            captureSize = size
            captureRunning = true
            if !isRecording { errorMessage = nil }
        } catch {
            captureRunning = false
            errorMessage = "Could not start capture: \(error.localizedDescription)"
            if CGPreflightScreenCaptureAccess() == false { needsScreenPermission = true }
        }
    }

    private func captureStopped(_ message: String) {
        captureRunning = false
        if isRecording { stopRecording() }
        errorMessage = "Capture stopped: \(message)"
    }

    private func startMicrophone() async {
        hub.microphone.stop()
        microphoneRunning = false
        micLevel = 0
        guard !selectedMicrophone.isEmpty else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                errorMessage = "Microphone access was declined. Allow it under System Settings → Privacy & Security → Microphone."
                return
            }
        default:
            errorMessage = "Microphone access is off. Allow “Mantra App Capture” under System Settings → Privacy & Security → Microphone."
            return
        }
        hub.microphone.start(deviceID: selectedMicrophone)
        microphoneRunning = true
    }

    // MARK: Recording

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        guard !isFinalizing, captureRunning, let size = captureSize else {
            errorMessage = "Nothing to record yet — wait for the preview to appear."
            return
        }
        let url = nextFileURL()
        let settings = Recorder.Settings(url: url, width: size.width, height: size.height, fps: frameRate,
                                         bitrateKbps: bitrateKbps, includeMicrophone: microphoneRunning)
        do {
            let newRecorder = try Recorder(settings: settings)
            recorder = newRecorder
            newRecorder.start(initialFrame: hub.latestFrame)
            hub.recorder = newRecorder
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Recording")
            recordingStart = Date()
            elapsed = 0
            fileSize = 0
            lastRecording = url
            errorMessage = nil
            isRecording = true
        } catch {
            errorMessage = "Could not start recording: \(error)"
        }
    }

    func stopRecording(completion: (() -> Void)? = nil) {
        guard isRecording, let finishing = recorder else {
            completion?()
            return
        }
        hub.recorder = nil
        isRecording = false
        isFinalizing = true
        finishing.stop { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.fileSize = finishing.bytesWritten
                if let message = finishing.errorMessage { self.errorMessage = message }
                self.recorder = nil
                self.isFinalizing = false
                if let activity = self.activity {
                    ProcessInfo.processInfo.endActivity(activity)
                    self.activity = nil
                }
                completion?()
            }
        }
    }

    /// Finder with the newest recording selected (also one from an earlier run); with none yet, the Movies folder.
    func revealLastRecording() {
        let folder = recordingsFolder()
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        // The names carry the date and time (AppCapture_yyyy-MM-dd_HH-mm-ss), so the last name is the newest.
        let newest = files
            .filter { $0.lastPathComponent.hasPrefix("AppCapture_") && $0.pathExtension == "mkv" }
            .max { $0.lastPathComponent < $1.lastPathComponent }
        if let url = newest {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(folder)
        }
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Periodic UI update (10 Hz)

    private func tick() {
        let peaks = hub.takePeaks()
        appLevel = max(AppModel.meterValue(peaks.app), appLevel * 0.85)
        micLevel = microphoneRunning ? max(AppModel.meterValue(peaks.mic), micLevel * 0.85) : 0

        if isRecording, let active = recorder {
            elapsed = Date().timeIntervalSince(recordingStart)
            fileSize = active.bytesWritten
            if let message = active.errorMessage {
                errorMessage = "Recording problem: \(message)"
                stopRecording()
            }
        }
    }

    private static func meterValue(_ peak: Float) -> Float {
        guard peak > 0.000_01 else { return 0 }
        let decibels = 20 * log10(peak)
        return min(max((decibels + 60) / 60, 0), 1)
    }

    // MARK: Helpers

    private func recordingsFolder() -> URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
    }

    private func nextFileURL() -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return recordingsFolder().appendingPathComponent("AppCapture_\(formatter.string(from: Date())).mkv")
    }

    private func pixelSize(of display: SCDisplay) -> (width: Int, height: Int) {
        if let mode = CGDisplayCopyDisplayMode(display.displayID) {
            return (mode.pixelWidth, mode.pixelHeight)
        }
        return (display.width, display.height)
    }

    private func screenName(for displayID: CGDirectDisplayID) -> String? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[key] as? NSNumber, number.uint32Value == displayID {
                return screen.localizedName
            }
        }
        return nil
    }

    /// Output size for the chosen resolution: the display's aspect ratio, never upscaled, even numbers.
    private func outputSize(for display: SCDisplay) -> (width: Int, height: Int) {
        var size = pixelSize(of: display)
        if resolution != .native, size.height > resolution.rawValue {
            let scale = Double(resolution.rawValue) / Double(size.height)
            size = (Int((Double(size.width) * scale).rounded()), resolution.rawValue)
        }
        if size.width > 4096 {
            let scale = 4096.0 / Double(size.width)
            size = (4096, Int((Double(size.height) * scale).rounded()))
        }
        return (max(size.width & ~1, 2), max(size.height & ~1, 2))
    }
}

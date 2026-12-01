import AppKit
import SwiftUI

/// Whole numbers only; the release tag is vN and must match Info.plist (the workflow reads it there).
let VERSION = 4
let APP_NAME = "Mantra App Capture"

@main
struct MantraAppCaptureApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup("Mantra App Capture") {
            ContentView(model: AppModel.shared)
                .frame(minWidth: 640, minHeight: 640)
                .onAppear { AppModel.shared.bootstrap() }
        }
        .windowResizability(.contentMinSize)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Also makes `swift run` (no .app bundle) behave like a normal windowed app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        Updater.checkAtStart()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quitting while recording finishes the file first (the MKV is playable either way).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        guard model.isRecording else { return .terminateNow }
        model.stopRecording {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

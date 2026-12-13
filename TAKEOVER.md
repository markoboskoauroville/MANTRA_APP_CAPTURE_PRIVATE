# TAKEOVER: Mantra App Capture

Native Swift recorder (ScreenCaptureKit) of one application or a monitor, with its sound and a microphone track, to MKV. Built only by GitHub Actions on push to main; release vN marked Latest (N = CFBundleVersion and `let VERSION`). Install: gh release download, codesign -s "Mantra Apps" --identifier app.mantra.appcapture, copy to /Applications. The app asks to update at start.

## State 13.12.2026: v5 installed (Run 49057816185 green, release v5 Latest)
- v5: check box "Capture mouse" (row Pointer; default on; kept in UserDefaults `captureMouse`; applies live via SCStream.updateConfiguration, also during a recording, so it is never disabled). Seen: the box in the window. Not verified: pointer absent/present in preview and recorded frames (needs clicks).

## State 1.12.2026: v4 installed, the only release, only branch main
- v2 fixed the launch crash and added the updater; v3 the folder button and the counter that stayed behind on resize; v4 the NSAppleEventsUsageDescription so the file manager (Path Finder) may select the file.
- Seen: live preview, recording (Marko), counter beside Stop after resize.
- Not verified: the folder button selecting the file in v4 (macOS asks once to control Path Finder).
- Open: the repository is PUBLIC although named _PRIVATE (Marko not yet answered); the monitor choice is not remembered between starts; no input gain control.

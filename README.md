# Mantra App Capture

A small native macOS app that records **one application** — its video *and* its sound — plus your
**microphone**, into a crash-safe **MKV** file. Record a Zoom call, a Meet call, a browser tab, anything.

It is a stripped-down, one-window distillation of what OBS Studio does for this job: the capture
approach comes from OBS's `plugins/mac-capture` (ScreenCaptureKit *Application* capture +
*Application Audio* capture), without the rest of OBS.

## What it does

1. Pick the **Monitor**, then the **Application** (or "Entire monitor").
2. Pick your **Microphone**.
3. Pick **Resolution**, **Bit rate** (kbps) and frame rate.
4. Watch the live **preview**, press **Record** (⌘R). Press again to stop.

Files go to your **Movies** folder as `AppCapture_YYYY-MM-DD_HH-mm-ss.mkv`
(date *and* time, so several recordings a day never overwrite each other).

### The MKV

| Track | Content |
|---|---|
| 1 | Video, H.264 (VideoToolbox hardware encoder) at the bit rate you chose |
| 2 | **Application Audio** — stereo AAC 160 kbps, the app's own sound |
| 3 | **Microphone** — stereo AAC 160 kbps (only if a microphone is selected) |

The two audio tracks are kept **separate** (two stereo pairs), so you can balance or mute either one
afterwards. In VLC use *Audio → Audio Track* to switch; in editors (DaVinci Resolve, Premiere, ffmpeg)
they show up as two tracks.

### Crash safety

The file is written **continuously** and synced to disk about once a second. If the app crashes, the
Mac freezes or the power goes, you keep everything up to the last second or so: the file is still a
valid, playable MKV (Matroska is designed for this; it is why OBS recommends it). A clean stop
additionally writes the duration and a seek index.

## Requirements

* macOS 13 Ventura or later (ScreenCaptureKit audio capture needs 13+)
* Xcode 15+ / Swift 5.9+ command-line tools to build

## Build and run

```bash
./scripts/build_app.sh
open "dist/Mantra App Capture.app"
```

Or, for development: `swift run MantraAppCapture` (or `open Package.swift` in Xcode).

The first launch asks for two permissions — grant both:

* **Screen & System Audio Recording** (System Settings → Privacy & Security). After enabling it, quit and
  reopen the app once; macOS only applies it to a fresh launch.
* **Microphone**.

Ad-hoc signed builds (the default) may ask for Screen Recording again after you rebuild, because macOS
ties the permission to the code signature. Sign with a stable certificate to avoid that:
`CODESIGN_IDENTITY="Apple Development: …" ./scripts/build_app.sh`.

## How it maps to OBS

| OBS (`plugins/mac-capture`) | Here |
|---|---|
| `mac-sck-video-capture.m`, application mode: `SCContentFilter initWithDisplay:includingApplications:` | `CaptureEngine.swift` |
| `mac-sck-audio-capture.m`, application audio: `capturesAudio`, `excludesCurrentProcessAudio`, 2 channels | `CaptureEngine.swift` |
| `build_display_list` / `build_application_list` (monitor and app pickers) | `AppModel.refreshSources()` |
| OBS mic input (CoreAudio device source) | `MicCapture.swift` (AVCaptureSession) |
| OBS x264/VideoToolbox encoder + AAC encoder | `H264Encoder.swift`, `AudioPipeline.swift` |
| OBS ffmpeg MKV muxer | `Sources/MatroskaKit` (own streaming Matroska writer) |

## App icon

`scripts/make_icon.py` draws the icon (an app window with a record dot and sound waves) and writes
`Resources/AppIcon.iconset`; `build_app.sh` turns that into `AppIcon.icns`. The PNGs are committed, so
Pillow is only needed if you want to change the design.

## Tests

The muxer is plain Foundation code and is tested on Linux against real ffmpeg/ffprobe (track layout,
decoding, seeking, and files cut off mid-write):

```bash
./scripts/test_muxer.sh      # needs ffmpeg with libx264 and a Swift toolchain
```

CI (`.github/workflows/build.yml`) runs that test and builds the universal macOS app on every push; the
built `.app` is attached to the run as an artifact.

## Status

* **MKV writer** (`MatroskaKit`): built and tested on Linux with real ffmpeg — three tracks, clean decode,
  seeking, and recovery of files cut off mid-write (`scripts/test_muxer.sh`).
* **macOS app** (capture, preview, encoders, UI): written against the Apple SDKs but, so far, **not yet
  compiled or run on a Mac** — it was authored in a Linux container. If `./scripts/build_app.sh` reports a
  compile error, that is the first thing to fix; please open an issue or paste the error.
* **CI** needs GitHub Actions minutes: private repositories use a paid quota, public ones are free.

## Notes

* Application capture records that application's windows on the chosen monitor (like OBS). Windows of
  other apps that overlap it are not included. Move the app's window onto the monitor you selected.
* Whole-monitor mode records all desktop sound (except this app's own).
* Static screens produce no new frames from macOS; the recorder repeats the last frame once a second so
  the video track never goes silent.

## Lessons

- v2 (1.12.2026): launch crash. `SCStreamConfiguration.backgroundColor` is an unretained `assign` CGColorRef; never pass a temporary colour (use `CGColor.black`).
- Releases are `vN` (Info.plist CFBundleVersion and `let VERSION` must match). Install re-signed "Mantra Apps" so permissions survive updates.
- v4: selecting a file in the default file manager needs NSAppleEventsUsageDescription (Path Finder here); macOS asks once.
- The microphone is opened shared (AVCaptureSession), never exclusively.

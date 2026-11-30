// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MantraAppCapture",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MantraAppCapture", targets: ["MantraAppCapture"]),
    ],
    targets: [
        // Pure-Foundation Matroska (MKV) muxer. No Apple-only frameworks, so it is
        // built and tested on Linux CI against ffmpeg as well.
        .target(name: "MatroskaKit"),

        // The macOS app: ScreenCaptureKit + AVFoundation + VideoToolbox + SwiftUI.
        .executableTarget(
            name: "MantraAppCapture",
            dependencies: ["MatroskaKit"],
            linkerSettings: [
                // Embed Info.plist so the microphone prompt also works with `swift run`.
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Resources/Info.plist",
                ]),
            ]
        ),

        // Muxer self-test: wraps an H.264 + 2x AAC elementary stream into MKV.
        .executableTarget(name: "MatroskaSelfTest", dependencies: ["MatroskaKit"]),
    ]
)

// swift-tools-version: 5.9
// Swift Package Manager route for the stt_tts_audio_device plugin (macOS).
// The CocoaPods podspec compiles the same sources.

import PackageDescription

let package = Package(
    name: "stt_tts_audio_device",
    platforms: [
        .macOS("12.0")
    ],
    products: [
        .library(name: "stt-tts-audio-device", targets: ["stt_tts_audio_device"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "stt_tts_audio_device",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            linkerSettings: [
                .linkedFramework("AVFoundation")
            ]
        )
    ]
)

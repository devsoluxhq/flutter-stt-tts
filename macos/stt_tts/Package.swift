// swift-tools-version: 5.9
// Swift Package Manager route for the stt_tts FFI plugin (macOS).
//
// The CocoaPods podspec in the parent directory is the alternative route. Both
// compile the single shared implementation in native/src and link the audited
// static XCFrameworks under stt_tts/Frameworks, and both fail closed through
// the same verifier (cmake/apple_pod_support.rb): it rejects missing, unlisted
// or changed artifacts and requires the native text/audio audit selected by
// STT_TTS_NATIVE_AUDIT_ROOT and STT_TTS_NATIVE_AUDIT_MANIFEST.
//
// - Package resolution runs the verifier below, as `pod install` does. Xcode
//   caches the evaluated manifest across builds and build directories.
// - The SttTtsVerifyNativeInputs build-tool plugin runs it again before every
//   build of the target, as the podspec's before_compile script phase does.
// See docs/BUILDING.md.

import Foundation
import PackageDescription

let applePlatform = "macos"

// Xcode may load the package through a symlink or a copy of the plugin;
// resolve it to the physical directory that holds the podspec.
let packageDirectory = URL(fileURLWithPath: Context.packageDirectory).resolvingSymlinksInPath()
let platformDirectory = packageDirectory.deletingLastPathComponent()
let pluginRoot = platformDirectory.deletingLastPathComponent()

func verifyNativeInputs() {
    let verifier = pluginRoot.appendingPathComponent("cmake/apple_pod_support.rb").path
    let environment = ProcessInfo.processInfo.environment
    let process = Process()
    // STT_TTS_RUBY selects an interpreter explicitly. The verifier needs only
    // the Ruby standard library, so the system Ruby avoids version-manager
    // shims, which cannot write temporary files in the manifest sandbox.
    if let ruby = environment["STT_TTS_RUBY"], !ruby.isEmpty {
        process.executableURL = URL(fileURLWithPath: ruby)
        process.arguments = []
    } else if FileManager.default.isExecutableFile(atPath: "/usr/bin/ruby") {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ruby")
        process.arguments = []
    } else {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ruby"]
    }
    process.arguments! += [
        "-r", verifier,
        "-e", "SttTtsPodSupport.configure(nil, ARGV.fetch(0), ARGV.fetch(1))",
        platformDirectory.path, applePlatform,
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    do {
        try process.run()
    } catch {
        fatalError("stt_tts: cannot run the Apple native-input verifier (\(verifier)): \(error)")
    }
    let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        fatalError("stt_tts: audited Apple native inputs were rejected:\n\(message)")
    }
}

// Dart resolves the bridge through process symbols. Retain exactly the C
// functions declared by the shared header, as the podspec does.
func retainedBridgeSymbols() -> [String] {
    let header = pluginRoot.appendingPathComponent("native/include/stt_tts_audio.h")
    guard let text = try? String(contentsOf: header, encoding: .utf8),
          let pattern = try? NSRegularExpression(pattern: #"\b(stt_tts_[a-z0-9_]+)\s*\("#)
    else {
        fatalError("stt_tts: cannot read \(header.path)")
    }
    var names: [String] = []
    for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        if let range = Range(match.range(at: 1), in: text) {
            let name = String(text[range])
            if !names.contains(name) { names.append(name) }
        }
    }
    guard !names.isEmpty else { fatalError("stt_tts: no exported bridge functions in \(header.path)") }
    return names
}

verifyNativeInputs()

let package = Package(
    name: "stt_tts",
    platforms: [
        .macOS("13.0")
    ],
    products: [
        .library(name: "stt-tts", targets: ["stt_tts"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "stt_tts",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                "SherpaOnnxC",
                "OnnxRuntime",
            ],
            cxxSettings: [
                .headerSearchPath("../../Frameworks/include"),
                .unsafeFlags(["-fvisibility=hidden", "-fexceptions"]),
            ],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("Foundation"),
                .linkedFramework("Accelerate"),
                .unsafeFlags(retainedBridgeSymbols().flatMap { ["-Xlinker", "-u", "-Xlinker", "_\($0)"] }),
            ],
            plugins: ["SttTtsVerifyNativeInputs"]
        ),
        .plugin(name: "SttTtsVerifyNativeInputs", capability: .buildTool()),
        .binaryTarget(name: "SherpaOnnxC", path: "Frameworks/SherpaOnnxC.xcframework"),
        .binaryTarget(name: "OnnxRuntime", path: "Frameworks/OnnxRuntime.xcframework"),
    ],
    cxxLanguageStandard: .cxx17
)

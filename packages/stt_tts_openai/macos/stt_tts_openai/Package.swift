// swift-tools-version: 5.9
// Swift Package Manager route for the optional stt_tts_openai adapter (macOS).
//
// The CocoaPods podspec in the parent directory is the alternative route. Both
// link the reviewed static XCFramework under stt_tts_openai/Frameworks, and
// both fail closed through the same verifier (cmake/apple_support.rb): it
// rejects missing, unlisted or changed framework files, validates the
// sibling .link.json, and requires the native audit selected by
// STT_TTS_NATIVE_AUDIT_TOOL, STT_TTS_NATIVE_AUDIT_ROOT and
// STT_TTS_NATIVE_AUDIT_MANIFEST.
//
// - Package resolution runs the verifier below, as `pod install` does, and
//   links exactly the libraries and frameworks it verified. Xcode caches the
//   evaluated manifest across builds and build directories.
// - The SttTtsOpenAiVerifyNativeInputs build-tool plugin runs it again before
//   every build of the target, as the podspec's before_compile script phase
//   does, and rejects a cached evaluation whose link settings are stale.
// See docs/BUILDING.md in the core package.

import Foundation
import PackageDescription

let applePlatform = "macos"

// Xcode may load the package through a symlink or a copy of the plugin;
// resolve it to the physical directory that holds the podspec.
let packageDirectory = URL(fileURLWithPath: Context.packageDirectory).resolvingSymlinksInPath()
let platformDirectory = packageDirectory.deletingLastPathComponent()
let pluginRoot = platformDirectory.deletingLastPathComponent()

struct VerifiedLinkSettings: Decodable {
    let libraries: [String]
    let frameworks: [String]
    // Dart resolves the bridge through process symbols. Retain exactly the
    // C functions declared by the adapter header, as the podspec does.
    let retainedSymbols: [String]

    enum CodingKeys: String, CodingKey {
        case libraries, frameworks
        case retainedSymbols = "retained_symbols"
    }
}

func verifiedLinkSettings() -> VerifiedLinkSettings {
    let verifier = pluginRoot.appendingPathComponent("cmake/apple_support.rb").path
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
        "-e", "SttTtsOpenAiPod.swift_package_manifest(ARGV.fetch(0), ARGV.fetch(1))",
        platformDirectory.path, applePlatform,
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    do {
        try process.run()
    } catch {
        fatalError("stt_tts_openai: cannot run the Apple native-input verifier (\(verifier)): \(error)")
    }
    let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        fatalError("stt_tts_openai: audited Apple native inputs were rejected:\n\(message)")
    }
    let lastLine = message.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
    guard let settings = try? JSONDecoder().decode(VerifiedLinkSettings.self, from: Data(lastLine.utf8)),
          !settings.retainedSymbols.isEmpty
    else {
        fatalError("stt_tts_openai: the Apple native-input verifier returned no link settings:\n\(message)")
    }
    return settings
}

let link = verifiedLinkSettings()

let package = Package(
    name: "stt_tts_openai",
    platforms: [
        .macOS("13.0")
    ],
    products: [
        .library(name: "stt-tts-openai", targets: ["stt_tts_openai"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "stt_tts_openai",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                "SttTtsOpenAiNative",
            ],
            cSettings: [
                // Not used by the source. The build-tool plugin reads it back to
                // detect a cached manifest whose retained symbols are stale.
                .define("STT_TTS_OPENAI_RETAINED_SYMBOLS", to: link.retainedSymbols.joined(separator: ","))
            ],
            linkerSettings: link.libraries.map { .linkedLibrary($0) } +
                link.frameworks.map { .linkedFramework($0) } + [
                    // Runtime symbol lookup cannot pull static archive members
                    // into the app. These flags reach the final application link.
                    .unsafeFlags(link.retainedSymbols.flatMap { ["-Xlinker", "-u", "-Xlinker", "_\($0)"] })
                ],
            plugins: ["SttTtsOpenAiVerifyNativeInputs"]
        ),
        .plugin(name: "SttTtsOpenAiVerifyNativeInputs", capability: .buildTool()),
        .binaryTarget(name: "SttTtsOpenAiNative", path: "Frameworks/stt_tts_openai.xcframework"),
    ]
)

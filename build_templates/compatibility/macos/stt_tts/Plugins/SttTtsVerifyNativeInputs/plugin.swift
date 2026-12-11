import Foundation
import PackagePlugin

/// Repeats the audited native-input verification before every build of the
/// stt_tts target, as the podspec's `before_compile` script phase does for
/// CocoaPods. Package.swift runs the same check when Xcode loads the package,
/// but Xcode caches evaluated manifests across builds, so this command keeps
/// changed, missing or unlisted artifacts from being linked by a later build.
@main
struct SttTtsVerifyNativeInputs: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // Xcode may load the package through a symlink or a copy of the plugin.
        let packageDirectory = URL(fileURLWithPath: context.package.directory.string)
            .resolvingSymlinksInPath()
        let platformDirectory = packageDirectory.deletingLastPathComponent()
        let platform = platformDirectory.lastPathComponent
        guard platform == "ios" || platform == "macos" else {
            throw VerificationSetupError("stt_tts: unexpected Apple package location \(packageDirectory.path)")
        }
        let verifier = platformDirectory.deletingLastPathComponent()
            .appendingPathComponent("cmake/apple_pod_support.rb").path

        let environment = ProcessInfo.processInfo.environment
        var forwarded: [String: String] = [:]
        for key in ["STT_TTS_NATIVE_AUDIT_ROOT", "STT_TTS_NATIVE_AUDIT_MANIFEST", "STT_TTS_AUDIT_PYTHON", "PATH"] {
            if let value = environment[key] { forwarded[key] = value }
        }
        // Same interpreter choice as Package.swift.
        let executable: String
        var arguments: [String] = []
        if let ruby = environment["STT_TTS_RUBY"], !ruby.isEmpty {
            executable = ruby
        } else if FileManager.default.isExecutableFile(atPath: "/usr/bin/ruby") {
            executable = "/usr/bin/ruby"
        } else {
            executable = "/usr/bin/env"
            arguments = ["ruby"]
        }
        arguments += [
            "-r", verifier,
            "-e", "SttTtsPodSupport.configure(nil, ARGV.fetch(0), ARGV.fetch(1))",
            platformDirectory.path, platform,
        ]
        return [
            .prebuildCommand(
                displayName: "Verify stt_tts native inputs",
                executable: Path(executable),
                arguments: arguments,
                environment: forwarded,
                outputFilesDirectory: context.pluginWorkDirectory.appending("verified")
            )
        ]
    }
}

struct VerificationSetupError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

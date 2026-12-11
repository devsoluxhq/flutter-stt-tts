import Foundation
import PackagePlugin

/// Repeats the audited native-input verification before every build of the
/// stt_tts_openai target, as the podspec's `before_compile` script phase does
/// for CocoaPods. Package.swift runs the same check when Xcode loads the
/// package, but Xcode caches evaluated manifests across builds, so this command
/// keeps changed, missing or unlisted artifacts from being linked by a later
/// build. It also passes the link settings of that cached evaluation, which
/// the verifier compares with the current `.link.json` and bridge header.
@main
struct SttTtsOpenAiVerifyNativeInputs: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // Xcode may load the package through a symlink or a copy of the plugin.
        let packageDirectory = URL(fileURLWithPath: context.package.directory.string)
            .resolvingSymlinksInPath()
        let platformDirectory = packageDirectory.deletingLastPathComponent()
        let platform = platformDirectory.lastPathComponent
        guard platform == "ios" || platform == "macos" else {
            throw VerificationSetupError("stt_tts_openai: unexpected Apple package location \(packageDirectory.path)")
        }
        guard let module = target as? ClangSourceModuleTarget else {
            throw VerificationSetupError("stt_tts_openai: unexpected target kind for \(target.name)")
        }
        let marker = "STT_TTS_OPENAI_RETAINED_SYMBOLS="
        let retained = module.preprocessorDefinitions.filter { $0.hasPrefix(marker) }
        guard retained.count == 1 else {
            throw VerificationSetupError("stt_tts_openai: the cached manifest declares no retained bridge symbols")
        }
        let applied: [String: [String]] = [
            "libraries": module.linkedLibraries,
            "frameworks": module.linkedFrameworks,
            "retained_symbols": retained[0].dropFirst(marker.count)
                .split(separator: ",").map(String.init),
        ]
        let appliedJSON = String(decoding: try JSONSerialization.data(withJSONObject: applied), as: UTF8.self)
        let verifier = platformDirectory.deletingLastPathComponent()
            .appendingPathComponent("cmake/apple_support.rb").path

        let environment = ProcessInfo.processInfo.environment
        var forwarded: [String: String] = [:]
        for key in [
            "STT_TTS_NATIVE_AUDIT_TOOL", "STT_TTS_NATIVE_AUDIT_ROOT", "STT_TTS_NATIVE_AUDIT_MANIFEST",
            "STT_TTS_AUDIT_PYTHON", "PATH",
        ] {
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
            "-e", "SttTtsOpenAiPod.swift_package_build(ARGV.fetch(0), ARGV.fetch(1), ARGV.fetch(2))",
            platformDirectory.path, platform, appliedJSON,
        ]
        // The verifier writes nothing; Xcode still reads this directory.
        let outputDirectory = context.pluginWorkDirectory.appending("verified")
        try FileManager.default.createDirectory(
            atPath: outputDirectory.string, withIntermediateDirectories: true)
        return [
            .prebuildCommand(
                displayName: "Verify stt_tts_openai native inputs",
                executable: Path(executable),
                arguments: arguments,
                environment: forwarded,
                outputFilesDirectory: outputDirectory
            )
        ]
    }
}

struct VerificationSetupError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

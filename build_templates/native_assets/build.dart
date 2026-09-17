import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';

// Alternative to the compatibility platform builds. It registers a previously
// audited, self-contained audio binary. The release pipeline builds the binary;
// this hook verifies and stages it. LiteRT assets remain owned by the LLM engine.
Future<void> main(List<String> arguments) async {
  await build(arguments, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    final config = input.config.code;
    final os = config.targetOS;
    final arch = config.targetArchitecture;
    final String target;
    final String fileName;

    if (os == OS.android && arch == Architecture.arm64) {
      target = 'android-arm64';
      fileName = 'libstt_tts_audio.so';
    } else if (os == OS.iOS && arch == Architecture.arm64) {
      target = config.iOS.targetSdk == IOSSdk.iPhoneSimulator
          ? 'ios-simulator-arm64'
          : 'ios-arm64';
      fileName = 'libstt_tts_audio.dylib';
    } else if (os == OS.macOS && arch == Architecture.arm64) {
      target = 'macos-arm64';
      fileName = 'libstt_tts_audio.dylib';
    } else if (os == OS.windows && arch == Architecture.x64) {
      target = 'windows-x64';
      fileName = 'stt_tts_audio.dll';
    } else if (os == OS.linux &&
        (arch == Architecture.x64 || arch == Architecture.arm64)) {
      target = arch == Architecture.x64 ? 'linux-x64' : 'linux-arm64';
      fileName = 'libstt_tts_audio.so';
    } else {
      throw UnsupportedError('stt_tts 1.0.0 does not supply $os / $arch.');
    }

    final directory = input.packageRoot.resolve('native/artifacts/$target/');
    // Input inventories use one identity across the compatibility route and
    // optional native cloud adapters. The artifact itself remains slice-specific.
    final auditTarget = switch (os) {
      OS.android => 'android-arm64-v8a',
      OS.iOS => 'ios',
      OS.macOS => 'macos',
      _ => target,
    };
    final manifestFile = File.fromUri(directory.resolve('artifact.json'));
    if (!await manifestFile.exists()) {
      throw StateError(
        'Missing audited native artifact manifest: '
        '${manifestFile.path}. Build the matching audio release artifact.',
      );
    }
    output.dependencies.add(manifestFile.uri);
    final decoded = jsonDecode(await manifestFile.readAsString());
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Audio artifact manifest must be an object.');
    }
    final version = decoded['onnxruntime_version'];
    final digest = decoded['sha256'];
    if (decoded['schema'] != 1 ||
        decoded['project_version'] != '1.0.0' ||
        decoded['sherpa_version'] != '1.13.8' ||
        decoded['target'] != target ||
        decoded['link_profile'] != 'self_contained_audio' ||
        decoded['file'] != fileName ||
        version is! String ||
        version.isEmpty ||
        digest is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
      throw const FormatException(
        'Audio artifact identity or checksum is invalid.',
      );
    }
    final source = File.fromUri(directory.resolve(fileName));
    if (!await source.exists()) {
      throw StateError('Missing audio binary: ${source.path}');
    }
    output.dependencies.add(source.uri);
    final actual = await sha256.bind(source.openRead()).first;
    if (actual.toString() != digest) {
      throw StateError('Audio binary SHA-256 mismatch: ${source.path}');
    }

    // A prebuilt artifact requires source/build evidence. CPU selection and
    // disabled image input do not remove compiled visual code from LiteRT.
    final auditRoot = Platform.environment['STT_TTS_NATIVE_AUDIT_ROOT'];
    final auditManifest = Platform.environment['STT_TTS_NATIVE_AUDIT_MANIFEST'];
    if (auditRoot == null ||
        auditRoot.isEmpty ||
        auditManifest == null ||
        auditManifest.isEmpty) {
      throw StateError(
        'Set STT_TTS_NATIVE_AUDIT_ROOT and '
        'STT_TTS_NATIVE_AUDIT_MANIFEST to reviewed native-inputs evidence.',
      );
    }
    final auditTool = input.packageRoot.resolve(
      'tool/audit_native_artifacts.py',
    );
    output.dependencies.add(auditTool);
    final audit = await Process.run(
      Platform.environment['STT_TTS_AUDIT_PYTHON'] ?? 'python3',
      [
        File.fromUri(auditTool).path,
        '--root',
        auditRoot,
        '--manifest',
        auditManifest,
        '--stage',
        'native-inputs',
        '--target',
        auditTarget,
        '--require-file',
        source.path,
      ],
    );
    if (audit.exitCode != 0) {
      throw StateError(
        'Native text/audio audit rejected this build: ${audit.stderr}',
      );
    }
    final auditResult =
        jsonDecode(audit.stdout as String) as Map<String, dynamic>;
    final nativePackages =
        auditResult['native_packages'] as Map<String, dynamic>;
    if (nativePackages['onnxruntime'] != version) {
      throw StateError(
        'Audio artifact and native audit disagree on the ORT version.',
      );
    }
    for (final path in auditResult['verified_files'] as List<dynamic>) {
      output.dependencies.add(File(path as String).uri);
    }

    // Stage a private copy because Apple's bundler may rewrite load commands.
    // An unchanged filename is required across Apple SDKs/architectures.
    final staged = File.fromUri(input.outputDirectory.resolve(fileName));
    await staged.parent.create(recursive: true);
    await source.copy(staged.path);
    final stagedDigest = await sha256.bind(staged.openRead()).first;
    if (stagedDigest.toString() != digest) {
      await staged.delete();
      throw StateError(
        'Audio artifact changed while staging its reviewed bytes.',
      );
    }
    output.assets.code.add(
      CodeAsset(
        package: input.packageName,
        name: 'src/native/audio_bindings.g.dart',
        linkMode: DynamicLoadingBundled(),
        file: staged.uri,
      ),
    );
  });
}

/// Flutter-dependent conversion is separate from the pure-Dart installer.
library;

import 'package:flutter_gemma/flutter_gemma.dart'
    show ModelType, PreferredBackend;

import 'models.dart';
import 'src/local_voice_brain.dart';

export 'models.dart';

export 'package:flutter_gemma/flutter_gemma.dart'
    show ModelType, PreferredBackend;

/// Resolve verified, leased bundle roles to the actual native facade settings.
/// Keep all three leases until LocalVoiceBrain.dispose has acknowledged cleanup.
/// This validates declared compatibility; activation still requires real model
/// load/inference smoke tests and qualification of the native runtime artifacts.
VoiceBrainConfig voiceBrainConfigFromBundles({
  required ModelBundleLease asr,
  required ModelBundleLease tts,
  required ModelBundleLease brain,
  String? nativeLibraryPath,
  bool allowCloud = false,
  String language = 'en',
  int numThreads = 2,
  int contextTokens = 2048,
  int maxOutputTokens = 256,
  PreferredBackend preferredBackend = PreferredBackend.cpu,
  ModelType? modelType,
  int speakerId = 0,
  double speed = 1,
  int? availableMemoryBytes,
}) {
  void incompatible() =>
      throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
  if (asr.isReleased || tts.isReleased || brain.isReleased) {
    throw const ModelStoreException(ModelStoreErrorCode.closed);
  }
  if (!asr.manifest.family.isAsr ||
      !tts.manifest.family.isTts ||
      !brain.manifest.family.isText ||
      !asr.manifest.backends.contains('cpu') ||
      !tts.manifest.backends.contains('cpu') ||
      !brain.manifest.backends.contains('cpu') ||
      !brain.manifest.backends.contains(preferredBackend.name) ||
      preferredBackend == PreferredBackend.npu ||
      numThreads < 1 ||
      numThreads > 32 ||
      contextTokens < 1024 ||
      maxOutputTokens < 1 ||
      maxOutputTokens + 128 >= contextTokens ||
      (brain.manifest.contextTokens != null &&
          contextTokens > brain.manifest.contextTokens!) ||
      speakerId < 0 ||
      speakerId >= (tts.manifest.speakerCount ?? 1) ||
      !speed.isFinite ||
      speed < .25 ||
      speed > 4) {
    incompatible();
  }
  if (availableMemoryBytes != null) {
    final required = [asr, tts, brain].fold<int>(
      0,
      (sum, lease) => sum + (lease.manifest.minimumAvailableMemoryBytes ?? 0),
    );
    if (availableMemoryBytes < required) incompatible();
  }
  final expectedType = switch (brain.manifest.family) {
    ModelFamily.qwen3 => ModelType.qwen3,
    ModelFamily.gemma4 => ModelType.gemma4,
    _ => null,
  };
  if (expectedType != null && modelType != null && modelType != expectedType) {
    incompatible();
  }
  final selectedType = expectedType ?? modelType;
  if (selectedType == null) incompatible();
  String? optional(ModelBundleLease lease, String role) =>
      lease.manifest.filesForRole(role).isEmpty
      ? null
      : lease.pathForRole(role);
  String? rules(String role) {
    final files = tts.pathsForRole(role);
    if (files.any((file) => file.contains(','))) incompatible();
    return files.isEmpty ? null : files.join(',');
  }

  final asrConfig = AsrConfig(
    kind: switch (asr.manifest.family) {
      ModelFamily.whisper => AsrModelKind.whisper,
      ModelFamily.zipformerTransducer => AsrModelKind.offlineZipformer,
      ModelFamily.zipformerCtc => AsrModelKind.offlineZipformerCtc,
      _ => throw const ModelStoreException(ModelStoreErrorCode.invalidManifest),
    },
    tokensPath: asr.pathForRole('tokens'),
    encoderPath: optional(asr, 'encoder'),
    decoderPath: optional(asr, 'decoder'),
    joinerPath: optional(asr, 'joiner'),
    modelPath: optional(asr, 'model'),
    language: language,
    numThreads: numThreads,
    featureDim: asr.manifest.featureDim,
  );
  final ttsConfig = TtsConfig(
    modelPath: tts.pathForRole('model'),
    tokensPath: tts.pathForRole('tokens'),
    dataDir: tts.phonemizerDataDirectory,
    lexiconPath: optional(tts, 'lexicon'),
    ruleFsts: rules('rule-fst'),
    ruleFars: rules('rule-far'),
    numThreads: numThreads,
    speakerId: speakerId,
    speed: speed,
  );
  return VoiceBrainConfig(
    audio: AudioModelConfig(asr: asrConfig, tts: ttsConfig),
    brain: GemmaBrainConfig(
      modelPath: brain.pathForRole('model'),
      modelType: selectedType!,
      preferredBackend: preferredBackend,
      contextTokens: contextTokens,
      maxOutputTokens: maxOutputTokens,
    ),
    nativeLibraryPath: nativeLibraryPath,
    allowCloud: allowCloud,
  );
}

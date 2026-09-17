import 'dart:async';

import 'package:stt_tts/stt_tts.dart';
import 'package:stt_tts_openai/stt_tts_openai.dart';

/// config.allowCloud must be true, and each cloud turn uses preferCloud: true.
/// Credentials come from runtime secure storage in an explicit BYOK feature.
Future<LocalVoiceBrain> createVoiceFeature({
  required VoiceBrainConfig config,
  required PcmPlayback playback,
  required FutureOr<String?> Function() apiKeyProvider,
  required String cloudModel,
  String? cloudNativeLibraryPath,
}) => LocalVoiceBrain.initialize(
  config: config,
  playback: playback,
  cloud: OpenAiCloudBrain(
    apiKeyProvider: apiKeyProvider,
    model: cloudModel,
    nativeLibraryPath: cloudNativeLibraryPath,
  ),
);

import 'dart:typed_data';

import 'package:stt_tts/stt_tts.dart';

/// Integration entry point for an application's real capture/playback adapters.
/// The caller provisions the model files and implements device audio ownership.
Future<void> runVoiceTurn({
  required AudioModelConfig audioModels,
  required String localTextModelPath,
  required Float32List captured16kMono,
  required PcmPlayback playback,
  required void Function(VoiceEvent) onEvent,
  CloudBrain? cloud,
  bool allowCloud = false,
  bool preferCloud = false,
}) async {
  final brain = await LocalVoiceBrain.initialize(
    config: VoiceBrainConfig(
      audio: audioModels,
      brain: GemmaBrainConfig(modelPath: localTextModelPath),
      allowCloud: allowCloud,
    ),
    playback: playback,
    cloud: cloud,
  );
  try {
    await for (final event in brain.respond(
      captured16kMono,
      preferCloud: preferCloud,
    )) {
      // On AnswerResetEvent, the UI clears the previous answer before
      // appending TextDeltaEvents from the new responseEpoch. The coordinator
      // already flushes obsolete PCM while preserving the audio device session.
      onEvent(event);
    }
  } finally {
    await brain.dispose();
  }
}

/// Decode PCM16 little-endian mono bytes already sampled at 16,000 Hz.
/// This conversion does not downmix or resample another capture format.
Float32List decodePcm16le16kMono(Uint8List bytes) {
  if (bytes.isEmpty || bytes.length.isOdd || bytes.length > 960000) {
    throw ArgumentError('Require 1..480000 complete PCM16 mono samples.');
  }
  final data = ByteData.sublistView(bytes);
  final samples = Float32List(bytes.length ~/ 2);
  for (var i = 0; i < samples.length; i++) {
    samples[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
  }
  return samples;
}

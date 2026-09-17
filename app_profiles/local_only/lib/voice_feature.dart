import 'package:stt_tts/stt_tts.dart';

/// No cloud import is reachable from this separately resolved profile.
Future<LocalVoiceBrain> createVoiceFeature({
  required VoiceBrainConfig config,
  required PcmPlayback playback,
}) => LocalVoiceBrain.initialize(config: config, playback: playback);

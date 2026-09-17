import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:stt_tts/stt_tts.dart';
import 'package:stt_tts_firebase_vertexai/stt_tts_firebase_vertexai.dart';

/// The host initializes these SDK objects for the SAME configured Firebase app.
/// config.allowCloud and respond(preferCloud: true) are both required.
Future<LocalVoiceBrain> createVoiceFeature({
  required VoiceBrainConfig config,
  required PcmPlayback playback,
  required FirebaseApp app,
  required FirebaseAuth auth,
  required FirebaseAppCheck appCheck,
  required String cloudModel,
}) => LocalVoiceBrain.initialize(
  config: config,
  playback: playback,
  cloud: FirebaseVertexAiBrain(
    app: app,
    auth: auth,
    appCheck: appCheck,
    requireSignedInUser: true,
    modelName: cloudModel,
  ),
);

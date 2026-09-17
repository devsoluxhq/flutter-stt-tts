import 'dart:async';

import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:stt_tts/stt_tts.dart';
import 'package:stt_tts_firebase_vertexai/stt_tts_firebase_vertexai.dart';
import 'package:stt_tts_openai/stt_tts_openai.dart';

/// The selected provider carries only its own required configuration. Choosing
/// OpenAI or local execution does not require initialized Firebase SDK objects.
sealed class SelectedCloud {
  const SelectedCloud();
}

final class OpenAiSelection extends SelectedCloud {
  const OpenAiSelection({
    required this.apiKeyProvider,
    required this.model,
    this.nativeLibraryPath,
  });

  final FutureOr<String?> Function() apiKeyProvider;
  final String model;
  final String? nativeLibraryPath;
}

final class FirebaseSelection extends SelectedCloud {
  const FirebaseSelection({
    required this.app,
    required this.auth,
    required this.appCheck,
    required this.model,
  });

  final FirebaseApp app;
  final FirebaseAuth auth;
  final FirebaseAppCheck appCheck;
  final String model;
}

/// This profile packages both adapters, but uses at most one for a session.
/// Null selects local execution without touching either cloud SDK. Runtime
/// cloud use still needs config.allowCloud and respond(preferCloud: true).
Future<LocalVoiceBrain> createVoiceFeature({
  required VoiceBrainConfig config,
  required PcmPlayback playback,
  SelectedCloud? selectedCloud,
}) => LocalVoiceBrain.initialize(
  config: config,
  playback: playback,
  cloud: switch (selectedCloud) {
    null => null,
    OpenAiSelection(
      :final apiKeyProvider,
      :final model,
      :final nativeLibraryPath,
    ) =>
      OpenAiCloudBrain(
        apiKeyProvider: apiKeyProvider,
        model: model,
        nativeLibraryPath: nativeLibraryPath,
      ),
    FirebaseSelection(:final app, :final auth, :final appCheck, :final model) =>
      FirebaseVertexAiBrain(
        app: app,
        auth: auth,
        appCheck: appCheck,
        requireSignedInUser: true,
        modelName: model,
      ),
  },
);

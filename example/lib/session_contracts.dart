import 'dart:typed_data';

import 'package:stt_tts/voice.dart';

final class ModelImportPaths {
  const ModelImportPaths({
    required this.recognizer,
    required this.voice,
    required this.reasoning,
  });

  final String recognizer;
  final String voice;
  final String reasoning;
}

enum ExampleFailureCode {
  invalidPaths,
  importFailed,
  initializationFailed,
  permissionDenied,
  deviceUnavailable,
  recordingFailed,
  turnFailed,
  cancelled,
  cleanupFailed,
}

final class ExampleFailure implements Exception {
  const ExampleFailure(this.code, {this.requiresRestart = false});

  final ExampleFailureCode code;
  final bool requiresRestart;

  String get message {
    if (requiresRestart) {
      return 'Initialization or cleanup could not finish safely. '
          'Restart the app before loading models again.';
    }
    return switch (code) {
      ExampleFailureCode.invalidPaths =>
        'Enter three accessible absolute model folder paths. '
            'Each folder must include its manifest.json.',
      ExampleFailureCode.importFailed =>
        'The model files could not be verified or copied. '
            'Check the manifests, file permissions, and available storage.',
      ExampleFailureCode.initializationFailed =>
        'The models could not be loaded. Check that the model families and '
            'native runtime match the setup instructions.',
      ExampleFailureCode.permissionDenied =>
        'Microphone access is needed to speak. Allow it in the app settings '
            'and try again.',
      ExampleFailureCode.deviceUnavailable =>
        'An audio input and output device could not be opened.',
      ExampleFailureCode.recordingFailed =>
        'Recording could not finish. Check the microphone and try again.',
      ExampleFailureCode.turnFailed =>
        'This voice turn could not finish. You can try another recording.',
      ExampleFailureCode.cancelled => 'The operation was cancelled.',
      ExampleFailureCode.cleanupFailed =>
        'The session could not be closed safely. Restart the app.',
    };
  }

  @override
  String toString() => 'ExampleFailure(${code.name})';
}

/// Cancels provisioning cooperatively. Native initialization is drained, never
/// forcibly killed. Hooks only request cancellation and cannot release owners.
final class SessionLoadCancellation {
  bool _cancelled = false;
  final Set<void Function()> _listeners = {};

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

  void Function() onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
    return () => _listeners.remove(listener);
  }

  void check() {
    if (_cancelled) {
      throw const ExampleFailure(ExampleFailureCode.cancelled);
    }
  }
}

abstract interface class ExampleSession {
  bool get isReady;
  Future<void> startRecording({required Duration maxDuration});
  Future<Float32List> stopRecording();
  Stream<VoiceEvent> respond(Float32List pcm);
  Future<void> cancel();
  Future<void> close();
}

abstract interface class ExampleSessionFactory {
  Future<ExampleSession> load({
    required ModelImportPaths paths,
    required SessionLoadCancellation cancellation,
    required void Function(String message) onProgress,
  });
}

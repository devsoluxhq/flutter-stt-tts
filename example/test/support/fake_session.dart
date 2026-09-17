import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stt_tts/voice.dart';
import 'package:stt_tts_example/session_contracts.dart';

final class FakeFactory implements ExampleSessionFactory {
  FakeFactory(this.session);
  final FakeSession session;
  int loads = 0;
  Object? failure;
  Completer<ExampleSession>? loading;

  @override
  Future<ExampleSession> load({
    required ModelImportPaths paths,
    required SessionLoadCancellation cancellation,
    required void Function(String message) onProgress,
  }) async {
    loads++;
    onProgress('Checking models…');
    if (failure case final failure?) throw failure;
    return loading == null ? session : await loading!.future;
  }
}

final class FakeSession implements ExampleSession {
  FakeSession() {
    addTearDown(() async => events.close());
  }

  final StreamController<VoiceEvent> events =
      StreamController<VoiceEvent>.broadcast();
  int starts = 0;
  int stops = 0;
  int cancels = 0;
  int responses = 0;
  int closes = 0;
  bool closeFailure = false;
  bool healthy = true;
  Duration? limit;
  Completer<void>? starting;

  @override
  bool get isReady => healthy;

  @override
  Future<void> startRecording({required Duration maxDuration}) async {
    starts++;
    limit = maxDuration;
    await starting?.future;
  }

  @override
  Future<Float32List> stopRecording() async {
    stops++;
    return Float32List(160);
  }

  @override
  Stream<VoiceEvent> respond(Float32List pcm) {
    responses++;
    return events.stream;
  }

  @override
  Future<void> cancel() async {
    cancels++;
  }

  @override
  Future<void> close() async {
    closes++;
    if (closeFailure) {
      throw const ExampleFailure(
        ExampleFailureCode.cleanupFailed,
        requiresRestart: true,
      );
    }
    await events.close();
  }
}

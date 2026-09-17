import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:stt_tts/voice.dart';
import 'package:stt_tts_example/session_contracts.dart';
import 'package:stt_tts_example/voice_example_controller.dart';

import 'support/fake_session.dart';

const paths = ModelImportPaths(
  recognizer: '/models/asr',
  voice: '/models/tts',
  reasoning: '/models/brain',
);

void main() {
  test('load and record requests cannot start duplicate owners', () async {
    final session = FakeSession();
    final factory = FakeFactory(session)..loading = Completer<ExampleSession>();
    final controller = VoiceExampleController(factory: factory);
    final first = controller.load(paths);
    await controller.load(paths);
    expect(factory.loads, 1);
    factory.loading!.complete(session);
    await first;
    session.starting = Completer<void>();
    final recording = controller.startRecording();
    await controller.startRecording();
    expect(session.starts, 1);
    session.starting!.complete();
    await recording;
    expect(controller.phase, ExamplePhase.recording);
    await controller.close();
    controller.dispose();
  });

  test('cancel during pending capture start drains before stopping', () async {
    final session = FakeSession()..starting = Completer<void>();
    final controller = VoiceExampleController(factory: FakeFactory(session));
    await controller.load(paths);
    final recording = controller.startRecording();
    final cancellation = controller.cancel();
    expect(controller.phase, ExamplePhase.cancelling);
    expect(session.cancels, 0);
    session.starting!.complete();
    await recording;
    await cancellation;
    expect(session.cancels, 1);
    expect(controller.phase, ExamplePhase.ready);
    await controller.close();
    controller.dispose();
  });

  test(
    'response replacement clears answer and rejects stale epoch deltas',
    () async {
      final session = FakeSession();
      final controller = VoiceExampleController(factory: FakeFactory(session));
      await controller.load(paths);
      await controller.startRecording();
      await controller.finishRecording();
      session.events.add(const TranscriptEvent(1, 'A test transcript'));
      session.events.add(
        const BrainRouteEvent(
          1,
          BrainRouteStarted(
            source: BrainSource.cloud,
            providerId: 'test',
            epoch: 1,
            startedAtMicroseconds: 0,
          ),
        ),
      );
      session.events.add(
        const TextDeltaEvent(1, 'Old reply.', responseEpoch: 1),
      );
      session.events.add(
        const AnswerResetEvent(
          1,
          BrainFallback(
            reason: BrainFailureCode.network,
            providerId: 'test',
            fromEpoch: 1,
            toEpoch: 2,
            observedAtMicroseconds: 1,
          ),
        ),
      );
      session.events.add(
        const TextDeltaEvent(1, 'Late old reply.', responseEpoch: 1),
      );
      session.events.add(
        const TextDeltaEvent(1, 'New reply.', responseEpoch: 2),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.transcript, 'A test transcript');
      expect(controller.answer, 'New reply.');
      expect(controller.route, 'On this device');
      expect(controller.resetNotice, isNotNull);
      await controller.close();
      controller.dispose();
    },
  );

  test(
    'backgrounding cancels microphone and requires resume before recording',
    () async {
      final session = FakeSession();
      final controller = VoiceExampleController(factory: FakeFactory(session));
      await controller.load(paths);
      await controller.startRecording();
      await controller.suspend();
      expect(session.cancels, 1);
      expect(controller.canRecord, isFalse);
      expect(controller.phase, ExamplePhase.ready);
      controller.resume();
      expect(controller.canRecord, isTrue);
      await controller.close();
      controller.dispose();
    },
  );

  test(
    'native capture limit is passed through and timer finishes one turn',
    () async {
      final session = FakeSession();
      final controller = VoiceExampleController(
        factory: FakeFactory(session),
        recordingLimit: const Duration(milliseconds: 100),
      );
      await controller.load(paths);
      await controller.startRecording();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(session.limit, const Duration(milliseconds: 100));
      expect(session.stops, 1);
      expect(session.responses, 1);
      expect(controller.phase, ExamplePhase.answering);
      await controller.close();
      controller.dispose();
    },
  );

  test(
    'cancelled turns suppress late stream events and stop all owners',
    () async {
      final session = FakeSession();
      final controller = VoiceExampleController(factory: FakeFactory(session));
      await controller.load(paths);
      await controller.startRecording();
      await controller.finishRecording();
      await controller.cancel();
      session.events.add(
        const TextDeltaEvent(1, 'Late output', responseEpoch: 1),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.answer, isEmpty);
      expect(controller.phase, ExamplePhase.ready);
      expect(session.cancels, 1);
      await controller.close();
      controller.dispose();
    },
  );

  test(
    'ordinary load errors can be corrected without exposing their payload',
    () async {
      final factory = FakeFactory(FakeSession())
        ..failure = StateError('/private/path secret text');
      final controller = VoiceExampleController(factory: factory);
      await controller.load(paths);
      expect(controller.canLoad, isTrue);
      expect(controller.errorMessage, isNot(contains('/private/path')));
      expect(controller.errorMessage, isNot(contains('secret')));
      await controller.close();
      controller.dispose();
    },
  );

  test(
    'unproved initialization cleanup disables reinitialization until restart',
    () async {
      final factory = FakeFactory(FakeSession())
        ..failure = const ExampleFailure(
          ExampleFailureCode.initializationFailed,
          requiresRestart: true,
        );
      final controller = VoiceExampleController(factory: factory);
      await controller.load(paths);
      expect(controller.restartRequired, isTrue);
      expect(controller.canLoad, isFalse);
      expect(controller.errorMessage, contains('Restart'));
      await controller.load(paths);
      expect(factory.loads, 1);
      await controller.close();
      controller.dispose();
    },
  );

  test('disposing during load drains the newly returned session', () async {
    final session = FakeSession();
    final factory = FakeFactory(session)..loading = Completer<ExampleSession>();
    final controller = VoiceExampleController(factory: factory);
    final loading = controller.load(paths);
    final closing = controller.close();
    factory.loading!.complete(session);
    await loading;
    await closing;
    expect(session.closes, 1);
    expect(controller.hasSession, isFalse);
    controller.dispose();
  });

  test(
    'close from synchronous load progress waits for the eventual owner',
    () async {
      final session = FakeSession();
      final factory = FakeFactory(session)
        ..loading = Completer<ExampleSession>();
      final controller = VoiceExampleController(factory: factory);
      Future<void>? closing;
      controller.addListener(() {
        if (controller.status == 'Checking models…') {
          closing ??= controller.close();
        }
      });
      final loading = controller.load(paths);
      expect(closing, isNotNull);
      var closed = false;
      unawaited(closing!.then<void>((_) => closed = true));
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      factory.loading!.complete(session);
      await loading;
      await closing;
      expect(closed, isTrue);
      expect(session.closes, 1);
      controller.dispose();
    },
  );

  test(
    'cleanup failure preserves session and blocks destructive reload',
    () async {
      final session = FakeSession()..closeFailure = true;
      final controller = VoiceExampleController(factory: FakeFactory(session));
      await controller.load(paths);
      await controller.unload();
      expect(controller.restartRequired, isTrue);
      expect(controller.hasSession, isTrue);
      expect(controller.canLoad, isFalse);
      expect(controller.canUnload, isFalse);
      await expectLater(controller.close(), throwsA(isA<ExampleFailure>()));
      controller.dispose();
    },
  );

  test('unload closes once and allows a later fresh session', () async {
    final session = FakeSession();
    final controller = VoiceExampleController(factory: FakeFactory(session));
    await controller.load(paths);
    await controller.unload();
    expect(session.closes, 1);
    expect(controller.phase, ExamplePhase.unloaded);
    expect(controller.canLoad, isTrue);
    await controller.close();
    controller.dispose();
  });

  test(
    'an unhealthy session requires unload before another recording',
    () async {
      final session = FakeSession();
      final controller = VoiceExampleController(factory: FakeFactory(session));
      await controller.load(paths);
      await controller.startRecording();
      await controller.finishRecording();
      session.healthy = false;
      session.events.addError(
        const BrainException(BrainFailureCode.localUnavailable),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.phase, ExamplePhase.failed);
      expect(controller.canRecord, isFalse);
      expect(controller.canUnload, isTrue);
      expect(controller.status, contains('Unload'));
      await controller.close();
      controller.dispose();
    },
  );
}

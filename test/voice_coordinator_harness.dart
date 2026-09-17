// Pure-Dart integration probes against the actual coordinator/router source.
// Uses fake owner workers and a fake playback device, never Flutter/SDK stubs.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:stt_tts/brain.dart';
import 'package:stt_tts/src/voice_turn_coordinator.dart';

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

Future<void> pump([int cycles = 12]) async {
  for (var i = 0; i < cycles; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

final class FakeLocal implements LocalTextBrain {
  StreamController<String>? output;
  final List<String> prompts = [];
  int cancellations = 0;
  int disposals = 0;
  bool ready = true;
  @override
  bool get isReady => ready;
  @override
  Stream<String> generate(String prompt) {
    prompts.add(prompt);
    output = StreamController<String>();
    return output!.stream;
  }

  void add(String value) => output!.add(value);
  void fail() =>
      output!.addError(const BrainException(BrainFailureCode.internal));
  void finish() => unawaited(output!.close());
  @override
  Future<void> cancel() async {
    cancellations++;
    if (output != null && !output!.isClosed) unawaited(output!.close());
  }

  @override
  Future<void> dispose() async {
    disposals++;
    ready = false;
    await cancel();
  }
}

final class FakeCloud implements CloudBrain {
  final StreamController<String> output = StreamController<String>();
  Completer<void>? cancellationGate;
  int calls = 0;
  int validationCalls = 0;
  int disposals = 0;
  CloudReadiness readiness = const CloudReadiness.ready();
  @override
  String get id => 'fake_cloud';
  @override
  Future<CloudReadiness> validateCredentials() async {
    validationCalls++;
    return readiness;
  }

  @override
  Stream<String> generate(String prompt) {
    calls++;
    return output.stream;
  }

  @override
  Future<void> cancel() async {
    await cancellationGate?.future;
  }

  @override
  Future<void> dispose() async {
    disposals++;
    await cancel();
    if (!output.isClosed) unawaited(output.close());
  }
}

final class FakeSpeech implements SpeechEngine {
  final List<String> texts = [];
  Completer<String>? transcription;
  Completer<Float32List>? firstSynthesis;
  int callsInFlight = 0;
  int maximumConcurrent = 0;
  int disposals = 0;
  bool failDispose = false;
  @override
  int get ttsSampleRate => 16000;
  @override
  int get maxAudioSamples => 480000;
  @override
  Future<String> transcribe(Float32List pcmData) async => transcription == null
      ? 'original transcript'
      : await transcription!.future;
  @override
  Future<Float32List> synthesize(String text) async {
    texts.add(text);
    callsInFlight++;
    if (callsInFlight > maximumConcurrent) maximumConcurrent = callsInFlight;
    try {
      if (texts.length == 1 && firstSynthesis != null) {
        return await firstSynthesis!.future;
      }
      return Float32List.fromList(
        List<double>.filled(16000, text.startsWith('Cloud') ? 0.1 : 0.2),
      );
    } finally {
      callsInFlight--;
    }
  }

  @override
  Future<void> dispose() async {
    check(callsInFlight == 0, 'Native owner was disposed during synthesis.');
    disposals++;
    if (failDispose) throw StateError('Injected native disposal failure.');
  }
}

final class FakePlayback implements PcmPlayback {
  final List<PcmChunk> played = [];
  Completer<void>? stopGate;
  Completer<void>? firstPlay;
  int stops = 0;
  int activePlays = 0;
  bool failActivePlayOnStop = false;
  @override
  Future<void> play(PcmChunk chunk) async {
    check(activePlays == 0, 'Concurrent device play calls.');
    activePlays++;
    played.add(chunk);
    try {
      if (played.length == 1) await firstPlay?.future;
    } finally {
      activePlays--;
    }
  }

  @override
  Future<void> stop() async {
    stops++;
    if (firstPlay != null && !firstPlay!.isCompleted) {
      if (failActivePlayOnStop) {
        firstPlay!.completeError(
          StateError('Playback owner failed during stop.'),
        );
      } else {
        firstPlay!.complete();
      }
    }
    await stopGate?.future;
  }
}

Future<VoiceTurnCoordinator> create(
  FakeSpeech speech,
  FakeLocal local,
  FakePlayback playback, {
  FakeCloud? cloud,
  bool allowCloud = true,
}) async {
  final coordinator = VoiceTurnCoordinator(
    speech: speech,
    playback: playback,
    router: BrainRouter(local: local, cloud: cloud, allowCloud: allowCloud),
    config: const VoiceCoordinatorConfig(minimumPartialCharacters: 1),
  );
  check(
    coordinator.state == VoiceLifecycleState.initializing,
    'Initialization state missing.',
  );
  await coordinator.initialize();
  check(coordinator.state == VoiceLifecycleState.ready, 'Expected ready.');
  return coordinator;
}

Future<void> fallbackDuringNativeTts() async {
  final speech = FakeSpeech()..firstSynthesis = Completer<Float32List>();
  final local = FakeLocal();
  final cloud = FakeCloud()..cancellationGate = Completer<void>();
  final playback = FakePlayback()..stopGate = Completer<void>();
  final voice = await create(speech, local, playback, cloud: cloud);
  final events = <VoiceEvent>[];
  final done = voice
      .respond(Float32List(160), preferCloud: true)
      .forEach(events.add);
  await pump();
  cloud.output.add('Cloud answer must be discarded!');
  await pump();
  check(speech.callsInFlight == 1, 'Cloud TTS did not start.');
  cloud.output.addError(const BrainException(BrainFailureCode.network));
  await pump();
  check(
    local.prompts.single == 'original transcript',
    'Fallback must dispatch original prompt before TTS/HTTP/stop cleanup.',
  );
  check(
    !speech.firstSynthesis!.isCompleted &&
        !playback.stopGate!.isCompleted &&
        !cloud.cancellationGate!.isCompleted,
    'Probe did not retain blockers.',
  );
  check(
    events.whereType<AnswerResetEvent>().length == 1,
    'A partial cloud response must produce one explicit answer reset.',
  );
  final route = events.whereType<BrainRouteEvent>().last.route;
  check(
    route.fallbackDispatchLatency != null &&
        route.fallbackDispatchLatency! < const Duration(milliseconds: 150),
    'Unblocked synthetic fallback dispatch exceeded 150 ms.',
  );
  local.add('Fresh local answer.');
  local.finish();
  speech.firstSynthesis!.complete(Float32List.fromList([0.1, 0.1]));
  await pump();
  check(speech.texts.last == 'Fresh local answer.', 'Local TTS did not run.');
  check(
    playback.played.isEmpty,
    'New audio bypassed the stop acknowledgement.',
  );
  playback.stopGate!.complete();
  await done.timeout(const Duration(seconds: 2));
  check(
    playback.played.isNotEmpty &&
        playback.played.every(
          (chunk) =>
              chunk.responseEpoch == route.epoch && chunk.samples.first > 0.15,
        ),
    'Obsolete cloud PCM reached the playback device.',
  );
  check(speech.maximumConcurrent == 1, 'Fallback raced the native TTS owner.');
  check(
    speech.disposals == 0 && local.disposals == 0,
    'Fallback disposed reusable model handles.',
  );
  var displayed = '';
  for (final event in events) {
    if (event is AnswerResetEvent) displayed = '';
    if (event is TextDeltaEvent) displayed += event.delta;
  }
  check(displayed == 'Fresh local answer.', 'Cloud/local text was mixed.');
  cloud.cancellationGate!.complete();
  await voice.dispose();
}

Future<void> fallbackFlushesActivePlayback() async {
  final speech = FakeSpeech();
  final local = FakeLocal();
  final cloud = FakeCloud();
  final playback = FakePlayback()
    ..firstPlay = Completer<void>()
    ..stopGate = Completer<void>();
  final voice = await create(speech, local, playback, cloud: cloud);
  final done = voice.respond(Float32List(1), preferCloud: true).drain<void>();
  await pump();
  cloud.output.add('Cloud audio is already playing!');
  await pump();
  check(playback.played.length == 1, 'Expected one held cloud device block.');
  cloud.output.addError(const BrainException(BrainFailureCode.authentication));
  await pump();
  local.add('Local replacement.');
  local.finish();
  await pump();
  check(playback.played.length == 1, 'Queued/new audio raced a pending flush.');
  playback.stopGate!.complete();
  await done.timeout(const Duration(seconds: 2));
  check(
    playback.played.skip(1).every((chunk) => chunk.samples.first > 0.15),
    'Pending cloud PCM survived the answer reset.',
  );
  await voice.dispose();
}

Future<void> cancellationDrainsWithoutPausedConsumer() async {
  final speech = FakeSpeech()..firstSynthesis = Completer<Float32List>();
  final local = FakeLocal();
  final playback = FakePlayback();
  final voice = await create(speech, local, playback);
  final states = <VoiceLifecycleState>[];
  final statesSubscription = voice.stateChanges.listen(states.add);
  final subscription = voice.respond(Float32List(1)).listen((_) {});
  await pump();
  local.add('Local synthesis is in flight!');
  await pump();
  subscription.pause();
  var cancellationFinished = false;
  final cancellation = voice.cancel().then((_) => cancellationFinished = true);
  await pump();
  check(
    voice.state == VoiceLifecycleState.cancelling &&
        !cancellationFinished &&
        playback.stops > 0,
    'Cancel must stop audio but await native ownership drain.',
  );
  speech.firstSynthesis!.complete(Float32List(1));
  await cancellation.timeout(const Duration(seconds: 2));
  check(
    subscription.isPaused && voice.state == VoiceLifecycleState.ready,
    'A paused event consumer blocked cancellation cleanup.',
  );
  check(playback.played.isEmpty, 'Cancelled native output was played.');
  await subscription.cancel();
  await voice.dispose();
  await pump(1); // Lifecycle notifications are deliberately asynchronous.
  check(
    states.contains(VoiceLifecycleState.cancelling) &&
        states.last == VoiceLifecycleState.disposed,
    'Lifecycle events missing.',
  );
  await statesSubscription.cancel();
}

Future<void> failuresRequireExplicitRecovery() async {
  final speech = FakeSpeech();
  final local = FakeLocal();
  final voice = await create(speech, local, FakePlayback());
  final error = Completer<Object>();
  final done = Completer<void>();
  voice
      .respond(Float32List(1))
      .listen(
        (_) {},
        onError: (Object failure) {
          error.complete(failure);
        },
        onDone: done.complete,
      );
  await pump();
  local.fail();
  await done.future.timeout(const Duration(seconds: 2));
  check(
    await error.future is VoiceBrainException &&
        voice.state == VoiceLifecycleState.failed,
    'Local failure was hidden.',
  );
  var rejected = false;
  try {
    voice.respond(Float32List(1));
  } on VoiceBrainException catch (failure) {
    rejected = failure.code == VoiceErrorCode.failed;
  }
  check(rejected, 'A failed worker was silently reused.');
  await voice.dispose();
  check(
    speech.disposals == 1 && local.disposals == 1,
    'Failure recovery did not release both owner resources exactly once.',
  );
}

Future<void> localDefaultAndMissingCredentials() async {
  for (final allow in [false, true]) {
    final speech = FakeSpeech();
    final local = FakeLocal();
    final cloud = FakeCloud()
      ..readiness = const CloudReadiness.unavailable(
        BrainFailureCode.missingCredentials,
      );
    final voice = await create(
      speech,
      local,
      FakePlayback(),
      cloud: cloud,
      allowCloud: allow,
    );
    final events = <VoiceEvent>[];
    final done = voice
        .respond(Float32List(1), preferCloud: true)
        .forEach(events.add);
    await pump();
    check(
      local.prompts.length == 1 && cloud.calls == 0,
      'Cloud disabled or missing credentials did not route locally.',
    );
    check(
      cloud.validationCalls == (allow ? 1 : 0),
      'Cloud credential access occurred without opt-in.',
    );
    local.add('Local answer.');
    local.finish();
    await done.timeout(const Duration(seconds: 2));
    await voice.dispose();
  }
}

Future<void> segmentationRegressions() async {
  final decimal = await const SentenceSegmenter()
      .bind(Stream.fromIterable(['The measured value is 3.', '14 metres.']))
      .toList();
  check(
    decimal.length == 1 && decimal.single.endsWith('3.14 metres.'),
    'Split decimal regression.',
  );
  const pair = 'e\u0301👨‍👩‍👧‍👦';
  final unicode = await const SentenceSegmenter(
    maxCharacters: 2,
    minimumPartialCharacters: 1,
  ).bind(Stream.value('$pair$pair$pair')).toList();
  check(
    unicode.length == 3 && unicode.every((text) => text == pair),
    'Grapheme boundary regression.',
  );
  final punctuation = await const SentenceSegmenter(minimumPartialCharacters: 1)
      .bind(Stream.fromIterable(['!', '...', '?']))
      .toList();
  check(punctuation.isEmpty, 'Punctuation became a synthesis request.');
}

Future<void> stateListenerCanCancel() async {
  final speech = FakeSpeech();
  final local = FakeLocal();
  final voice = await create(speech, local, FakePlayback());
  Future<void>? cancellation;
  final states = <VoiceLifecycleState>[];
  final subscription = voice.stateChanges.listen((state) {
    states.add(state);
    if (state == VoiceLifecycleState.running) cancellation = voice.cancel();
  });
  final events = await voice
      .respond(Float32List(1))
      .toList()
      .timeout(const Duration(seconds: 2));
  await cancellation;
  check(
    events.whereType<TurnCompletedEvent>().single.cancelled &&
        voice.state == VoiceLifecycleState.ready &&
        states.contains(VoiceLifecycleState.cancelling),
    'A state-listener cancellation failed or reentered synchronous delivery.',
  );
  await voice.dispose();
  check(voice.cleanupComplete, 'Successful cleanup was not acknowledged.');
  await subscription.cancel();
}

Future<void> disposalFailureIsExplicit() async {
  final speech = FakeSpeech()..failDispose = true;
  final voice = await create(speech, FakeLocal(), FakePlayback());
  var rejected = false;
  try {
    await voice.dispose();
  } on VoiceBrainException catch (error) {
    rejected = error.code == VoiceErrorCode.cleanup;
  }
  check(
    rejected &&
        voice.state == VoiceLifecycleState.disposed &&
        !voice.cleanupComplete,
    'A throwing cleanup incorrectly claimed all owners were released.',
  );
}

Future<void> refusalDoesNotFallbackOrReload() async {
  final speech = FakeSpeech();
  final local = FakeLocal();
  final cloud = FakeCloud();
  final voice = await create(speech, local, FakePlayback(), cloud: cloud);
  final failure = Completer<Object>();
  final completed = Completer<void>();
  voice
      .respond(Float32List(1), preferCloud: true)
      .listen(
        (_) {},
        onError: (Object error) => failure.complete(error),
        onDone: completed.complete,
      );
  await pump();
  cloud.output.addError(const BrainException(BrainFailureCode.contentRefused));
  await completed.future.timeout(const Duration(seconds: 2));
  check(
    await failure.future is VoiceBrainException &&
        local.prompts.isEmpty &&
        voice.state == VoiceLifecycleState.ready,
    'Refusal incorrectly fell back or marked healthy native models failed.',
  );
  var invalidPromptRejected = false;
  try {
    await voice.generate('').drain<void>();
  } on VoiceBrainException {
    invalidPromptRejected = true;
  }
  check(
    invalidPromptRejected && voice.state == VoiceLifecycleState.ready,
    'An invalid prompt required reloading healthy models.',
  );
  final next = voice.respond(Float32List(1)).drain<void>();
  await pump();
  local.add('A separate allowed request.');
  local.finish();
  await next.timeout(const Duration(seconds: 2));
  check(
    speech.disposals == 0 && local.disposals == 0,
    'A per-turn refusal reloaded reusable native models.',
  );
  await voice.dispose();
}

Future<void> cancellationDoesNotHideFailedOwners() async {
  for (final stage in ['transcription', 'synthesis', 'playback']) {
    final speech = FakeSpeech();
    final local = FakeLocal();
    final playback = FakePlayback();
    if (stage == 'transcription') speech.transcription = Completer<String>();
    if (stage == 'synthesis') speech.firstSynthesis = Completer<Float32List>();
    if (stage == 'playback') {
      playback.firstPlay = Completer<void>();
      playback.failActivePlayOnStop = true;
    }
    final voice = await create(speech, local, playback);
    final turn = voice.respond(Float32List(1)).toList();
    await pump();
    if (stage != 'transcription') {
      local.add('The current owner must finish before cancellation returns!');
      await pump();
    }
    Object? cancellationFailure;
    final cancellation = voice.cancel().then<void>(
      (_) {},
      onError: (Object error) => cancellationFailure = error,
    );
    if (stage == 'transcription') {
      speech.transcription!.completeError(StateError('The ASR worker exited.'));
    } else if (stage == 'synthesis') {
      speech.firstSynthesis!.completeError(
        StateError('The TTS worker exited.'),
      );
    }
    await cancellation.timeout(const Duration(seconds: 2));
    final events = await turn.timeout(const Duration(seconds: 2));
    try {
      check(
        events.whereType<TurnCompletedEvent>().single.cancelled,
        'The cancelled $stage turn did not terminate.',
      );
      check(
        cancellationFailure is VoiceBrainException &&
            voice.state == VoiceLifecycleState.failed,
        'Cancellation concealed a failed $stage owner and allowed unsafe reuse.',
      );
    } finally {
      await voice.dispose();
    }
  }
}

Future<void> fallbackMustAcknowledgeSilenceBeforeCompletion() async {
  final speech = FakeSpeech();
  final local = FakeLocal();
  final cloud = FakeCloud();
  final playback = FakePlayback()
    ..firstPlay = Completer<void>()
    ..stopGate = Completer<void>();
  final voice = await create(speech, local, playback, cloud: cloud);
  var completed = false;
  Object? turnFailure;
  final turn = voice
      .respond(Float32List(1), preferCloud: true)
      .drain<void>()
      .then(
        (_) => completed = true,
        onError: (Object error) {
          completed = true;
          turnFailure = error;
        },
      );
  try {
    await pump();
    cloud.output.add('Cloud audio was active!');
    await pump();
    check(playback.played.length == 1, 'Old cloud audio was not active.');
    cloud.output.addError(const BrainException(BrainFailureCode.network));
    await pump();
    // Meaningful text is required before TTS, so this replacement queues no
    // new PCM whose playback would otherwise happen to await the stop gate.
    local.add('...');
    local.finish();
    await pump();
    check(
      !completed && voice.state == VoiceLifecycleState.running,
      'The turn returned ready before the old response acknowledged silence.',
    );
    playback.stopGate!.complete();
    await turn.timeout(const Duration(seconds: 2));
    check(
      turnFailure == null,
      'A successful stop failed the replacement turn.',
    );
    check(
      voice.state == VoiceLifecycleState.ready,
      'Stop did not release readiness.',
    );
  } finally {
    if (!playback.stopGate!.isCompleted) playback.stopGate!.complete();
    await turn;
    await voice.dispose();
  }
}

Future<void> unsupportedResponseDoesNotReloadHealthyWorkers() async {
  final speech = FakeSpeech();
  final local = FakeLocal();
  final cloud = FakeCloud();
  final voice = await create(speech, local, FakePlayback(), cloud: cloud);
  Object? failure;
  final turn = voice
      .respond(Float32List(1), preferCloud: true)
      .drain<void>()
      .then<void>((_) {}, onError: (Object error) => failure = error);
  await pump();
  cloud.output.addError(
    const BrainException(BrainFailureCode.unsupportedResponse),
  );
  await turn.timeout(const Duration(seconds: 2));
  check(
    failure is VoiceBrainException &&
        local.prompts.isEmpty &&
        voice.state == VoiceLifecycleState.ready,
    'An unsupported cloud response retried locally or invalidated healthy workers.',
  );
  await voice.dispose();
}

Future<void> invalidNativeInputPreservesReadiness() async {
  for (final synthesis in [false, true]) {
    for (final cancelTurn in [false, true]) {
      final speech = FakeSpeech();
      final local = FakeLocal();
      if (synthesis) {
        speech.firstSynthesis = Completer<Float32List>();
      } else {
        speech.transcription = Completer<String>();
      }
      final voice = await create(speech, local, FakePlayback());
      Object? turnFailure;
      final turn = voice
          .respond(Float32List(1))
          .drain<void>()
          .then<void>((_) {}, onError: (Object error) => turnFailure = error);
      await pump();
      if (synthesis) {
        local.add('A text chunk rejected by the native input contract!');
        await pump();
      }
      final cancellation = cancelTurn ? voice.cancel() : Future<void>.value();
      const rejection = VoiceBrainException(
        VoiceErrorCode.invalidInput,
        'The audio or text exceeds the configured input contract.',
      );
      if (synthesis) {
        speech.firstSynthesis!.completeError(rejection);
      } else {
        speech.transcription!.completeError(rejection);
      }
      await Future.wait<void>([turn, cancellation])
          .timeout(const Duration(seconds: 2));
      check(
        voice.state == VoiceLifecycleState.ready &&
            (cancelTurn || identical(turnFailure, rejection)),
        'A clean native input rejection made healthy workers unusable.',
      );
      await voice.dispose();
    }
  }
}

Future<void> main() async {
  final probes = <String, Future<void> Function()>{
    'fallback dispatch during old TTS, cloud cancellation and audio flush':
        fallbackDuringNativeTts,
    'fallback flush fences an active playback block and queued PCM':
        fallbackFlushesActivePlayback,
    'paused consumer cancellation drains native work':
        cancellationDrainsWithoutPausedConsumer,
    'local failure enters failed and releases owners on disposal':
        failuresRequireExplicitRecovery,
    'cloud opt-in and missing credentials': localDefaultAndMissingCredentials,
    'decimal, grapheme and punctuation segmentation': segmentationRegressions,
    'lifecycle listener can cancel without synchronous reentrancy':
        stateListenerCanCancel,
    'failed disposal remains terminal and reports incomplete ownership cleanup':
        disposalFailureIsExplicit,
    'provider refusal does not fallback and preserves readiness for next turn':
        refusalDoesNotFallbackOrReload,
    'cancellation reports concurrent ASR, TTS and playback owner failures':
        cancellationDoesNotHideFailedOwners,
    'replacement with no spoken text still awaits the old audio flush':
        fallbackMustAcknowledgeSilenceBeforeCompletion,
    'unsupported cloud response terminates only its turn without fallback':
        unsupportedResponseDoesNotReloadHealthyWorkers,
    'native input rejection stays recoverable before or during cancellation':
        invalidNativeInputPreservesReadiness,
  };
  for (final entry in probes.entries) {
    await entry.value().timeout(const Duration(seconds: 10));
    stdout.writeln('PASS ${entry.key}');
  }
  stdout.writeln('PASS ${probes.length} coordinator integration probes');
}

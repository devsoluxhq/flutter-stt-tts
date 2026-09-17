// Standalone regression harness: dart run test/brain_router_harness.dart.
// Imports the actual implementation and requires no Flutter SDK or test package.
import 'dart:async';
import 'dart:io';

import 'package:stt_tts/brain.dart';

typedef _Generator = Stream<String> Function(String prompt);

final class _Local implements LocalTextBrain {
  _Local({this.generator});
  _Generator? generator;
  Future<void> Function()? cancelAction;
  Future<void> Function()? disposeAction;
  int generations = 0;
  int cancellations = 0;
  int disposals = 0;
  @override
  bool isReady = true;
  @override
  Stream<String> generate(String prompt) {
    generations++;
    return generator?.call(prompt) ??
        Stream.fromIterable(['Local ', 'answer.']);
  }

  @override
  Future<void> cancel() async {
    cancellations++;
    await cancelAction?.call();
  }

  @override
  Future<void> dispose() async {
    disposals++;
    await disposeAction?.call();
    isReady = false;
  }
}

final class _Cloud implements CloudBrain {
  _Cloud({this.generator, this.readiness});
  _Generator? generator;
  Future<CloudReadiness> Function()? readiness;
  Future<void> Function()? cancelAction;
  int validations = 0;
  int generations = 0;
  int cancellations = 0;
  int disposals = 0;
  @override
  String get id => 'fake-cloud';
  @override
  Future<CloudReadiness> validateCredentials() async {
    validations++;
    return readiness?.call() ?? const CloudReadiness.ready();
  }

  @override
  Stream<String> generate(String prompt) {
    generations++;
    return generator?.call(prompt) ?? Stream.fromIterable(['Cloud answer.']);
  }

  @override
  Future<void> cancel() async {
    cancellations++;
    await cancelAction?.call();
  }

  @override
  Future<void> dispose() async {
    disposals++;
  }
}

void _check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

const _quick = BrainRouterConfig(
  credentialTimeout: Duration(milliseconds: 20),
  firstTokenTimeout: Duration(milliseconds: 25),
  inactivityTimeout: Duration(milliseconds: 25),
  cloudTurnTimeout: Duration(milliseconds: 80),
  cleanupTimeout: Duration(milliseconds: 100),
  maxConsumerPause: Duration(milliseconds: 40),
);

Future<void> _defaultAndOptIn() async {
  final local = _Local();
  final cloud = _Cloud();
  final router = BrainRouter(local: local, cloud: cloud);
  final first = await router.generate('Hello', preferCloud: true).toList();
  _check(
    cloud.validations == 0,
    'Privacy gate allowed credential/network work.',
  );
  _check(local.generations == 1, 'Default route must be local.');
  _check(
    first.whereType<BrainRouteStarted>().single.source == BrainSource.local,
    'Local route event missing.',
  );
  await router.dispose();
  _check(
    local.disposals == 1 && cloud.disposals == 1,
    'Providers not disposed.',
  );
}

Future<void> _validCloudAndMissingKey() async {
  final local = _Local();
  final cloud = _Cloud();
  final router = BrainRouter(local: local, cloud: cloud, allowCloud: true);
  final cloudEvents = await router
      .generate('Hello', preferCloud: true)
      .toList();
  _check(local.generations == 0, 'Local called for healthy cloud route.');
  _check(cloudEvents.whereType<BrainFallback>().isEmpty, 'Spurious fallback.');
  cloud.readiness = () async =>
      const CloudReadiness.unavailable(BrainFailureCode.missingCredentials);
  final fallback = await router.generate('Hello', preferCloud: true).toList();
  _check(
    cloud.validations == 2,
    'Credentials must be checked each cloud turn.',
  );
  _check(
    cloud.generations == 1,
    'Missing credentials reached cloud generation.',
  );
  _check(local.generations == 1, 'Missing credentials did not reach local.');
  _check(
    fallback.whereType<BrainFallback>().single.reason ==
        BrainFailureCode.missingCredentials,
    'Wrong fallback reason.',
  );
  final started = fallback.whereType<BrainRouteStarted>().single;
  _check(
    started.fallbackDispatchLatency != null &&
        started.fallbackDispatchLatency! < const Duration(milliseconds: 150),
    'Observed dispatch exceeded the harness target.',
  );
  await router.dispose();
}

Future<void> _fallbackDoesNotAwaitRemoteCancellation() async {
  final cancellation = Completer<void>();
  final local = _Local();
  final cloud = _Cloud(
    generator: (_) =>
        Stream<String>.error(const BrainException(BrainFailureCode.network)),
  )..cancelAction = () => cancellation.future;
  final router = BrainRouter(
    local: local,
    cloud: cloud,
    allowCloud: true,
    config: _quick,
  );
  final events = await router
      .generate('Hello', preferCloud: true)
      .toList()
      .timeout(const Duration(milliseconds: 100));
  _check(
    !cancellation.isCompleted,
    'Test cancellation unexpectedly completed.',
  );
  _check(local.generations == 1, 'Local dispatch waited for remote abort.');
  _check(events.whereType<BrainFallback>().length == 1, 'Duplicate fallback.');
  await router.generate('Second', preferCloud: true).drain<void>();
  _check(cloud.generations == 1, 'Pending remote cleanup allowed cloud reuse.');
  cancellation.complete();
  await router.cancel();
  await router.dispose();
}

Future<void> _fallbackOrderingAndCancellationFence() async {
  final local = _Local();
  final cloud = _Cloud(
    generator: (_) => Stream<String>.error(
      const BrainException(BrainFailureCode.authentication),
    ),
  );
  final router = BrainRouter(local: local, cloud: cloud, allowCloud: true);
  final done = Completer<void>();
  Future<void>? cancellation;
  router
      .generate('Hello', preferCloud: true)
      .listen(
        (event) {
          if (event is BrainFallback) {
            _check(
              local.generations == 0,
              'Local began before the switch event.',
            );
            cancellation = router.cancel();
          }
        },
        onError: done.completeError,
        onDone: done.complete,
      );
  await done.future;
  await cancellation;
  _check(local.generations == 0, 'Cancelled fallback resurrected local work.');
  await router.dispose();
}

Future<void> _credentialTimeoutAndLateCompletion() async {
  final validation = Completer<CloudReadiness>();
  final local = _Local();
  final cloud = _Cloud(readiness: () => validation.future);
  final router = BrainRouter(
    local: local,
    cloud: cloud,
    allowCloud: true,
    config: _quick,
  );
  final events = await router.generate('Hello', preferCloud: true).toList();
  _check(
    events.whereType<BrainFallback>().single.reason == BrainFailureCode.timeout,
    'Credential timeout was not classified.',
  );
  validation.complete(const CloudReadiness.ready());
  await router.cancel();
  _check(
    cloud.generations == 0,
    'Late validation resurrected cloud inference.',
  );
  await router.dispose();
}

Future<void> _refusalAndUnknownFailureDoNotFallback() async {
  for (final error in <Object>[
    const BrainException(BrainFailureCode.contentRefused),
    const BrainException(BrainFailureCode.cancelled),
    StateError('sensitive upstream message'),
  ]) {
    final local = _Local();
    final cloud = _Cloud(generator: (_) => Stream<String>.error(error));
    final router = BrainRouter(local: local, cloud: cloud, allowCloud: true);
    BrainException? caught;
    try {
      await router.generate('Hello', preferCloud: true).drain<void>();
    } on BrainException catch (failure) {
      caught = failure;
    }
    _check(caught != null, 'Expected a typed terminal error.');
    _check(
      local.generations == 0,
      'Refusal/cancel/unclassified failure retried.',
    );
    _check(!caught.toString().contains('sensitive'), 'Raw message leaked.');
    await router.dispose();
  }
}

Future<void> _firstTokenAndInactivityDeadlines() async {
  for (final sendInitial in [false, true]) {
    final upstream = StreamController<String>();
    final local = _Local();
    final cloud = _Cloud(generator: (_) => upstream.stream);
    final router = BrainRouter(
      local: local,
      cloud: cloud,
      allowCloud: true,
      config: _quick,
    );
    final future = router.generate('Hello', preferCloud: true).toList();
    if (sendInitial) upstream.add('Partial cloud response.');
    final events = await future;
    _check(local.generations == 1, 'Cloud watchdog did not invoke local.');
    _check(
      events.whereType<BrainFallback>().length == 1,
      'Watchdog retried twice.',
    );
    // A provider with a late callback cannot change the completed result.
    upstream.add('Stale cloud response.');
    _check(
      !events.whereType<BrainTextDelta>().any((e) => e.text.contains('Stale')),
      'Stale remote token escaped its epoch.',
    );
    await upstream.close();
    await router.dispose();
  }
}

Future<void> _pausedConsumerHasBoundedFailure() async {
  final local = _Local(
    generator: (_) => Stream.fromIterable(List.filled(200, 'Token')),
  );
  final router = BrainRouter(local: local, config: _quick);
  final done = Completer<void>();
  BrainException? failure;
  late StreamSubscription<BrainEvent> subscription;
  subscription = router
      .generate('Hello')
      .listen(
        (event) {
          if (event is BrainRouteStarted) subscription.pause();
        },
        onError: (Object error) => failure = error as BrainException,
        onDone: done.complete,
      );
  await Future<void>.delayed(const Duration(milliseconds: 60));
  _check(
    local.cancellations == 1,
    'Slow consumer did not abort native producer.',
  );
  subscription.resume();
  await done.future;
  await subscription.cancel();
  _check(
    failure?.code == BrainFailureCode.consumerTooSlow,
    'Paused overflow did not return the bounded-consumer error.',
  );
  await router.dispose();
}

Future<void> _cancelWhilePausedAndReuse() async {
  final controller = StreamController<String>();
  final local = _Local(generator: (_) => controller.stream);
  final router = BrainRouter(local: local, config: _quick);
  final subscribed = Completer<void>();
  late StreamSubscription<BrainEvent> subscription;
  subscription = router.generate('Hello').listen((event) {
    if (event is BrainRouteStarted) {
      subscription.pause();
      subscribed.complete();
    }
  });
  await subscribed.future;
  await router.cancel();
  _check(!router.isRunning, 'Paused output blocked cancellation.');
  await subscription.cancel();
  await controller.close();
  local.generator = (_) => Stream.value('Reusable.');
  await router.generate('Hello again').drain<void>();
  await router.dispose();
}

Future<void> _budgetsAndSurrogateSplitting() async {
  final text = 'A🙂B🙂C🙂D';
  final local = _Local(generator: (_) => Stream.value(text));
  final router = BrainRouter(
    local: local,
    config: const BrainRouterConfig(maxOutputDeltaCodeUnits: 2),
  );
  final deltas = (await router.generate('Hello').toList())
      .whereType<BrainTextDelta>()
      .map((event) => event.text)
      .toList();
  _check(deltas.join() == text, 'Delta splitting changed text.');
  _check(
    deltas.every((part) => part.runes.every((rune) => rune != 0xfffd)),
    'Delta splitting cut a surrogate pair.',
  );
  await router.dispose();
  final limited = BrainRouter(
    local: _Local(generator: (_) => Stream.value('Too much output.')),
    config: const BrainRouterConfig(maxResponseCodeUnits: 3),
  );
  try {
    await limited.generate('Hello').drain<void>();
    throw StateError('Response budget was ignored.');
  } on BrainException catch (failure) {
    _check(
      failure.code == BrainFailureCode.resourceLimit,
      'Wrong budget error.',
    );
  }
  await limited.dispose();
}

Future<void> _unreadyLocalAndBusyAreRejected() async {
  try {
    BrainRouter(local: _Local()..isReady = false);
    throw StateError('Unready local worker was accepted.');
  } on BrainException catch (failure) {
    _check(
      failure.code == BrainFailureCode.localUnavailable,
      'Wrong ready error.',
    );
  }
  final router = BrainRouter(local: _Local());
  final reserved = router.generate('First');
  try {
    router.generate('Second');
    throw StateError('Concurrent turn was accepted.');
  } on BrainException catch (failure) {
    _check(failure.code == BrainFailureCode.busy, 'Wrong busy error.');
  }
  await reserved.drain<void>();
  await router.dispose();
  await router.dispose();
}

Future<void> _disposalFailureDoesNotClaimClosure() async {
  final acknowledged = Completer<void>();
  final local = _Local()..disposeAction = () => acknowledged.future;
  final router = BrainRouter(
    local: local,
    config: const BrainRouterConfig(cleanupTimeout: Duration(milliseconds: 20)),
  );
  BrainException? failure;
  try {
    await router.dispose();
  } on BrainException catch (error) {
    failure = error;
  }
  _check(
    failure?.code == BrainFailureCode.cleanupTimeout,
    'Missing disposal error.',
  );
  _check(!router.isReady, 'Timed-out disposal allowed reuse.');
  _check(!router.isFullyDisposed, 'Unacknowledged disposal claimed closure.');
  _check(router.hasPendingCleanup, 'Pending owner was discarded.');
  acknowledged.complete();
  await Future<void>.delayed(Duration.zero);
  _check(
    router.isFullyDisposed,
    'Later disposal acknowledgment was not recorded.',
  );
}

Future<void> _cloudCleanupTimeoutPreservesLocalUsability() async {
  final cancellation = Completer<void>();
  final cloud = _Cloud(
    generator: (_) =>
        Stream.error(const BrainException(BrainFailureCode.network)),
  )..cancelAction = () => cancellation.future;
  final local = _Local();
  final router = BrainRouter(
    local: local,
    cloud: cloud,
    allowCloud: true,
    config: const BrainRouterConfig(cleanupTimeout: Duration(milliseconds: 20)),
  );
  await router.generate('Hello', preferCloud: true).drain<void>();
  try {
    await router.cancel();
    throw StateError('Stalled cloud cleanup was reported complete.');
  } on BrainException catch (failure) {
    _check(
      failure.code == BrainFailureCode.cleanupTimeout,
      'Wrong cleanup error.',
    );
  }
  _check(router.isCloudQuarantined, 'Stalled cloud was not quarantined.');
  _check(
    router.isReady,
    'Stalled cloud incorrectly disabled the local worker.',
  );
  await router.generate('Continue offline', preferCloud: true).drain<void>();
  _check(cloud.generations == 1, 'Quarantined cloud was reused.');
  cancellation.complete();
  await router.cancel();
  await router.dispose();
  _check(
    router.isFullyDisposed,
    'Recovered cleanup prevented verified disposal.',
  );
}

Future<void> main() async {
  final tests = <String, Future<void> Function()>{
    'local default and explicit privacy opt-in': _defaultAndOptIn,
    'per-turn validation and missing key fallback': _validCloudAndMissingKey,
    'fallback dispatch independent of remote cancellation':
        _fallbackDoesNotAwaitRemoteCancellation,
    'switch ordering and synchronous cancellation fence':
        _fallbackOrderingAndCancellationFence,
    'credential timeout and late completion':
        _credentialTimeoutAndLateCompletion,
    'refusal cancellation and unknown failures stay terminal':
        _refusalAndUnknownFailureDoNotFallback,
    'first-token/inactivity deadlines and stale suppression':
        _firstTokenAndInactivityDeadlines,
    'paused consumer bounded failure': _pausedConsumerHasBoundedFailure,
    'cancellation while paused and local reuse': _cancelWhilePausedAndReuse,
    'response budgets and UTF-16 safe chunks': _budgetsAndSurrogateSplitting,
    'eager local readiness and one active turn':
        _unreadyLocalAndBusyAreRejected,
    'failed disposal retains ownership until acknowledgment':
        _disposalFailureDoesNotClaimClosure,
    'cloud cleanup timeout preserves local usability':
        _cloudCleanupTimeoutPreservesLocalUsability,
  };
  for (final entry in tests.entries) {
    await entry.value().timeout(const Duration(seconds: 3));
    stdout.writeln('PASS ${entry.key}');
  }
  stdout.writeln('${tests.length} brain-router regression groups passed.');
}

// Independent adversarial checks of the actual BrainRouter implementation.
import 'dart:async';
import 'dart:io';

import 'package:stt_tts/brain.dart';

void check(bool condition, String reason) {
  if (!condition) throw StateError(reason);
}

final class Local implements LocalTextBrain {
  Stream<String> Function(String)? output;
  int generations = 0;
  int cancellations = 0;
  int disposals = 0;
  @override
  bool isReady = true;
  @override
  Stream<String> generate(String prompt) {
    generations++;
    return output?.call(prompt) ?? Stream.value('Local answer.');
  }

  @override
  Future<void> cancel() async {
    cancellations++;
  }

  @override
  Future<void> dispose() async {
    disposals++;
    isReady = false;
  }
}

final class Cloud implements CloudBrain {
  Future<CloudReadiness> Function()? readiness;
  Stream<String> Function(String)? output;
  int generations = 0;
  int cancellations = 0;
  int disposals = 0;
  @override
  String get id => 'race-cloud';
  @override
  Future<CloudReadiness> validateCredentials() async =>
      readiness == null ? const CloudReadiness.ready() : await readiness!();
  @override
  Stream<String> generate(String prompt) {
    generations++;
    return output?.call(prompt) ?? Stream.value('Cloud answer.');
  }

  @override
  Future<void> cancel() async {
    cancellations++;
  }

  @override
  Future<void> dispose() async {
    disposals++;
  }
}

const config = BrainRouterConfig(
  credentialTimeout: Duration(milliseconds: 100),
  firstTokenTimeout: Duration(milliseconds: 60),
  inactivityTimeout: Duration(milliseconds: 35),
  cloudTurnTimeout: Duration(milliseconds: 75),
  cleanupTimeout: Duration(milliseconds: 100),
  maxConsumerPause: Duration(milliseconds: 150),
);

// Deliberately violates Stream's cancellation contract to simulate a native
// adapter delivering an already-scheduled callback after its cancellation fence.
final class RogueStream extends Stream<String> {
  void Function(String)? data;
  Function? error;
  void Function()? done;
  @override
  StreamSubscription<String> listen(
    void Function(String)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    data = onData;
    error = onError;
    done = onDone;
    return RogueSubscription();
  }
}

final class RogueSubscription implements StreamSubscription<String> {
  @override
  Future<void> cancel() async {}
  @override
  void pause([Future<void>? resumeSignal]) {}
  @override
  void resume() {}
  @override
  bool get isPaused => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> main() async {
  var passed = 0;
  Future<void> run(String name, Future<void> Function() body) async {
    await body().timeout(const Duration(seconds: 3));
    stdout.writeln('PASS $name');
    passed++;
  }

  await run(
    'cancel pending credentials prevents late cloud/local generation',
    () async {
      final entered = Completer<void>();
      final credentials = Completer<CloudReadiness>();
      final local = Local();
      final cloud = Cloud()
        ..readiness = () {
          entered.complete();
          return credentials.future;
        };
      final router = BrainRouter(
        local: local,
        cloud: cloud,
        allowCloud: true,
        config: config,
      );
      final output = router.generate('Prompt', preferCloud: true).toList();
      await entered.future;
      final cancellation = router.cancel();
      credentials.complete(const CloudReadiness.ready());
      await cancellation;
      await output;
      check(
        cloud.generations == 0 && local.generations == 0,
        'Credential completion resurrected cancelled inference',
      );
      check(cloud.cancellations == 1, 'Pending provider not cancelled');
      await router.dispose();
    },
  );

  await run(
    'dispose finishes while output subscription remains paused',
    () async {
      final upstream = StreamController<String>();
      final local = Local()..output = (_) => upstream.stream;
      final router = BrainRouter(local: local, config: config);
      final paused = Completer<void>();
      late StreamSubscription<BrainEvent> subscription;
      subscription = router.generate('Prompt').listen((event) {
        if (event is BrainRouteStarted) {
          subscription.pause();
          paused.complete();
        }
      });
      await paused.future;
      await router.dispose().timeout(const Duration(milliseconds: 100));
      check(local.disposals == 1, 'Local owner not disposed once');
      check(!router.isReady && !router.isRunning, 'Disposed router reusable');
      await subscription.cancel();
      await upstream.close();
    },
  );

  await run('total cloud deadline survives continuous active tokens', () async {
    final local = Local();
    final cloud = Cloud()
      ..output = (_) => Stream.periodic(
        const Duration(milliseconds: 5),
        (index) => '$index ',
      );
    final router = BrainRouter(
      local: local,
      cloud: cloud,
      allowCloud: true,
      config: config,
    );
    final events = await router.generate('Prompt', preferCloud: true).toList();
    check(
      events.whereType<BrainTextDelta>().length > 2,
      'Test did not exercise continuous cloud traffic',
    );
    check(
      events.whereType<BrainFallback>().single.reason ==
          BrainFailureCode.timeout,
      'Continuous tokens disabled total deadline',
    );
    check(local.generations == 1, 'Deadline did not dispatch local');
    await router.dispose();
  });

  await run(
    'throwing source cancellation quarantines cloud and preserves fallback',
    () async {
      final cloudStarted = Completer<void>();
      final upstream = StreamController<String>(
        onCancel: () async {
          throw StateError('transport teardown failed');
        },
      );
      final local = Local();
      final cloud = Cloud()
        ..output = (_) {
          cloudStarted.complete();
          return upstream.stream;
        };
      final router = BrainRouter(
        local: local,
        cloud: cloud,
        allowCloud: true,
        config: config,
      );
      final result = router.generate('Prompt', preferCloud: true).toList();
      await cloudStarted.future;
      upstream.addError(const BrainException(BrainFailureCode.network));
      final events = await result;
      await Future<void>.delayed(Duration.zero);
      check(
        local.generations == 1,
        'Transport cleanup failure blocked fallback',
      );
      check(
        events.whereType<BrainCompleted>().length == 1,
        'Local turn dropped',
      );
      check(router.isCloudQuarantined, 'Failed transport was not quarantined');
      check(
        router.lastCleanupFailure?.code == BrainFailureCode.cleanupFailed,
        'Failed cancellation was not retained as diagnostic evidence',
      );
      await router.dispose();
      check(
        router.isFullyDisposed,
        'Provider disposal acknowledgements did not prove full disposal',
      );
      await upstream.close();
    },
  );

  await run('late rogue callbacks cannot enter new fallback epoch', () async {
    final rogue = RogueStream();
    final started = Completer<void>();
    final local = Local();
    final cloud = Cloud()..output = (_) => rogue;
    final router = BrainRouter(
      local: local,
      cloud: cloud,
      allowCloud: true,
      config: config,
    );
    final events = <BrainEvent>[];
    final done = Completer<void>();
    router
        .generate('Prompt', preferCloud: true)
        .listen(
          (event) {
            events.add(event);
            if (event is BrainRouteStarted &&
                event.source == BrainSource.cloud) {
              scheduleMicrotask(started.complete);
            }
            if (event is BrainFallback) {
              scheduleMicrotask(() {
                rogue.data?.call('STALE-NATIVE-CALLBACK');
                rogue.error?.call(
                  const BrainException(BrainFailureCode.network),
                  StackTrace.empty,
                );
                rogue.done?.call();
              });
            }
          },
          onError: done.completeError,
          onDone: done.complete,
        );
    await started.future;
    rogue.data?.call('Partial cloud text.');
    rogue.error?.call(
      const BrainException(BrainFailureCode.network),
      StackTrace.empty,
    );
    await done.future;
    check(
      events.whereType<BrainFallback>().length == 1,
      'Late error retried fallback',
    );
    check(
      !events.whereType<BrainTextDelta>().any((e) => e.text.contains('STALE')),
      'Stale native callback escaped epoch fence',
    );
    check(local.generations == 1, 'Local fallback duplicated');
    await router.dispose();
  });
  stdout.writeln(
    '$passed independent router race groups passed against actual source.',
  );
}

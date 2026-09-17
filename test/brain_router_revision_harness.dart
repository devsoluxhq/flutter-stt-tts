// Executes the actual pure-Dart router; no cloud request or model is needed.
import 'dart:async';
import 'dart:io';

import 'package:stt_tts/brain.dart';

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

final class Local implements LocalTextBrain {
  Stream<String> Function(String)? output;
  int generations = 0;
  int cancellations = 0;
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
    isReady = false;
  }
}

final class Cloud implements CloudBrain {
  Future<CloudReadiness> Function()? readiness;
  Stream<String> Function(String)? output;
  int generations = 0;
  int cancellations = 0;
  @override
  String get id => 'revision-cloud';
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
  Future<void> dispose() async {}
}

Future<void> main() async {
  var passed = 0;
  Future<void> run(String name, Future<void> Function() body) async {
    await body().timeout(const Duration(seconds: 3));
    passed++;
    stdout.writeln('PASS $name');
  }

  await run('whitespace-only cloud completion starts local fallback', () async {
    final local = Local();
    final cloud = Cloud()
      ..output = (_) => Stream.fromIterable([' ', '\n', '\t']);
    final router = BrainRouter(local: local, cloud: cloud, allowCloud: true);
    final events = await router
        .generate('Question', preferCloud: true)
        .toList();
    check(
      local.generations == 1,
      'Empty cloud answer was accepted as success.',
    );
    check(
      events.whereType<BrainFallback>().single.reason ==
          BrainFailureCode.protocol,
      'Whitespace completion was not classified as an empty response.',
    );
    check(
      events.whereType<BrainCompleted>().length == 1,
      'Missing local result.',
    );
    await router.dispose();
  });

  await run('whitespace-only local completion fails without retry', () async {
    final local = Local()..output = (_) => Stream.fromIterable([' ', '\n']);
    final router = BrainRouter(local: local);
    BrainException? failure;
    try {
      await router.generate('Question').drain<void>();
    } on BrainException catch (error) {
      failure = error;
    }
    check(
      failure?.code == BrainFailureCode.protocol,
      'Empty local answer passed.',
    );
    check(local.generations == 1, 'Local protocol error retried inference.');
    await router.dispose();
  });

  await run('whitespace chunks around content remain valid', () async {
    final local = Local();
    final cloud = Cloud()
      ..output = (_) => Stream.fromIterable([' ', 'Cloud answer.', '\n']);
    final router = BrainRouter(local: local, cloud: cloud, allowCloud: true);
    final events = await router
        .generate('Question', preferCloud: true)
        .toList();
    check(
      events.whereType<BrainFallback>().isEmpty,
      'Valid answer was replaced.',
    );
    check(local.generations == 0, 'Valid cloud response started a local turn.');
    await router.dispose();
  });

  await run(
    'local worker failure during preflight prevents cloud start',
    () async {
      final local = Local();
      final cloud = Cloud()
        ..readiness = () async {
          local.isReady = false;
          return const CloudReadiness.ready();
        };
      final router = BrainRouter(local: local, cloud: cloud, allowCloud: true);
      BrainException? failure;
      try {
        await router.generate('Question', preferCloud: true).drain<void>();
      } on BrainException catch (error) {
        failure = error;
      }
      check(
        failure?.code == BrainFailureCode.localUnavailable,
        'Loss of required fallback owner did not fail the turn.',
      );
      check(
        cloud.generations == 0,
        'Cloud ran with no resident fallback owner.',
      );
      check(
        !router.isReady,
        'Router advertised a failed local worker as ready.',
      );
      await router.dispose();
    },
  );

  await run('unrecognized provider semantics never trigger fallback', () async {
    final local = Local();
    final cloud = Cloud()
      ..output = (_) => Stream<String>.error(
        const BrainException(BrainFailureCode.unsupportedResponse),
      );
    final router = BrainRouter(local: local, cloud: cloud, allowCloud: true);
    BrainException? failure;
    try {
      await router.generate('Question', preferCloud: true).drain<void>();
    } on BrainException catch (error) {
      failure = error;
    }
    check(
      failure?.code == BrainFailureCode.unsupportedResponse,
      'Provider semantic error category was lost.',
    );
    check(local.generations == 0, 'Unknown semantics were retried locally.');
    await router.dispose();
  });

  stdout.writeln(
    '$passed router revision regression groups passed against actual source.',
  );
}

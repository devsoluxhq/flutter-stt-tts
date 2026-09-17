// Standalone Dart probe, also runnable after the optional Flutter pubspec resolves.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:stt_tts/brain.dart';

import 'package:stt_tts_openai/stt_tts_openai.dart';

void check(bool value, String message) {
  if (!value) throw StateError(message);
}

Future<void> expectFailure(
  OpenAiCloudBrain brain,
  String prompt,
  BrainFailureCode expected,
) async {
  check((await brain.validateCredentials()).isReady, 'test adapter ready');
  try {
    await brain.generate(prompt).drain<void>();
    throw StateError('Expected typed failure');
  } on BrainException catch (error) {
    check(error.code == expected, 'Unexpected typed failure');
    check(!error.toString().contains('opaque-test-key'), 'Secret in error');
  }
}

Future<void> main(List<String> arguments) async {
  if (arguments.length != 1) {
    throw ArgumentError('Pass the absolute fake ABI library path');
  }
  final path = File(arguments.single).absolute.path;
  final fake = DynamicLibrary.open(path);
  final live = fake.lookupFunction<Int32 Function(), int Function()>(
    'stt_openai_test_live_contexts',
  );
  final empty = OpenAiCloudBrain(
    apiKeyProvider: () => null,
    model: 'test-model',
  );
  check(
    (await empty.validateCredentials()).failure ==
        BrainFailureCode.missingCredentials,
    'missing key',
  );
  await empty.dispose();
  final malformed = OpenAiCloudBrain(
    apiKeyProvider: () => 'bad key',
    model: 'test-model',
  );
  check(
    (await malformed.validateCredentials()).failure ==
        BrainFailureCode.malformedCredentials,
    'opaque key shape',
  );
  await malformed.dispose();
  final absent = OpenAiCloudBrain(
    apiKeyProvider: () => 'opaque-test-key',
    model: 'test-model',
    nativeLibraryPath: '/nonexistent/stt_openai_library.so',
  );
  check(
    (await absent.validateCredentials()).failure ==
        BrainFailureCode.unavailable,
    'absent native artifact must fallback',
  );
  await absent.dispose();
  final brain = OpenAiCloudBrain(
    apiKeyProvider: () => 'opaque-test-key',
    model: 'test-model',
    nativeLibraryPath: path,
  );
  check(
    (await brain.validateCredentials()).isReady,
    'valid opaque key without prescribed prefix',
  );
  check(live() == 1, 'worker owns one native context');
  check(
    await brain.generate('test text').join() == 'Hello. Grüße.',
    'UTF-8 deltas ordered exactly once',
  );
  await expectFailure(brain, 'test-refusal', BrainFailureCode.contentRefused);
  await expectFailure(brain, 'test-network', BrainFailureCode.network);
  await expectFailure(
    brain,
    String.fromCharCode(0xd800),
    BrainFailureCode.invalidPrompt,
  );
  await expectFailure(
    brain,
    List.filled(65537, 'a').join(),
    BrainFailureCode.invalidPrompt,
  );
  check(
    (await brain.validateCredentials()).isReady,
    'ready for escaped prompt',
  );
  check(
    await brain.generate(List.filled(65536, '\u0001').join()).join() ==
        'Hello. Grüße.',
    'maximum escaped prompt remains within the native JSON budget',
  );
  check(
    (await brain.validateCredentials()).isReady,
    'ready for pending stream',
  );
  final pending = brain.generate('test-pending').drain<void>();
  await Future<void>.delayed(const Duration(milliseconds: 25));
  await brain.cancel().timeout(const Duration(seconds: 1));
  await pending.timeout(const Duration(seconds: 1));
  check(
    (await brain.validateCredentials()).isReady,
    'ready after cancellation',
  );
  final done = Completer<void>();
  final subscription = brain
      .generate('test text')
      .listen((_) {}, onDone: done.complete);
  subscription.pause();
  await brain.cancel();
  await subscription.cancel().timeout(const Duration(seconds: 1));
  final disposing = brain.dispose();
  check(
    identical(disposing, brain.dispose()),
    'concurrent disposal joins cleanup',
  );
  await disposing;
  check(live() == 0, 'explicit disposal releases worker-owned native context');
  await brain.dispose();
  check(
    (await brain.validateCredentials()).failure == BrainFailureCode.disposed,
    'disposed readiness',
  );
  stdout.writeln(
    'PASS: 14 OpenAI adapter credential/worker/UTF-8/error/cancellation/disposal cases; fake C ABI only.',
  );
}

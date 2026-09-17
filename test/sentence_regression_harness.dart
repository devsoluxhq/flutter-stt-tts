// Standalone replay of baseline segmenter regressions against actual source,
// plus deadline, pause, and cancellation behavior. No Flutter stubs are used.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:characters/characters.dart';
import 'package:stt_tts/src/sentence_segmenter.dart';
import 'package:stt_tts/src/voice_contracts.dart';

void check(bool condition, String description) {
  if (!condition) throw StateError(description);
}

void sameList(List<String> actual, List<String> expected, String description) {
  check(
    actual.length == expected.length &&
        List.generate(
          actual.length,
          (index) => actual[index] == expected[index],
        ).every((same) => same),
    '$description: $actual',
  );
}

Future<void> main() async {
  var passed = 0;
  Future<void> run(String name, FutureOr<void> Function() body) async {
    await body();
    stdout.writeln('PASS $name');
    passed++;
  }

  await run('invalid configuration rejected before listening', () {
    const invalid = [
      SentenceSegmenter(maxCharacters: 0),
      SentenceSegmenter(maxCharacters: 513),
      SentenceSegmenter(maxCodeUnits: 0),
      SentenceSegmenter(maxCodeUnits: 4097),
      SentenceSegmenter(maxUtf8Bytes: 0),
      SentenceSegmenter(maxUtf8Bytes: 4097),
      SentenceSegmenter(minimumPartialCharacters: 0),
      SentenceSegmenter(maxCharacters: 10, minimumPartialCharacters: 11),
      SentenceSegmenter(partialDeadline: Duration.zero),
    ];
    for (final segmenter in invalid) {
      VoiceBrainException? caught;
      try {
        segmenter.bind(const Stream<String>.empty());
      } on VoiceBrainException catch (error) {
        caught = error;
      }
      check(
        caught?.code == VoiceErrorCode.invalidInput,
        'Invalid configuration did not fail synchronously',
      );
    }
  });
  await run('decimal split after period retained', () async {
    final segments = await const SentenceSegmenter()
        .bind(Stream.fromIterable(['The measured value is 3.', '14 metres.']))
        .toList();
    sameList(segments, ['The measured value is 3.14 metres.'], 'Decimal split');
  });
  await run('EOF flushes final period', () async {
    final segments = await const SentenceSegmenter()
        .bind(Stream.value('A complete spoken sentence.'))
        .toList();
    sameList(segments, ['A complete spoken sentence.'], 'EOF flush');
  });
  await run(
    'multi-period abbreviations survive arbitrary token splits',
    () async {
      for (final abbreviation in ['e.g.', 'i.e.', 'U.S.']) {
        final text = 'Consider $abbreviation common spoken examples.';
        for (var split = 1; split < text.length; split++) {
          final segments =
              await const SentenceSegmenter(minimumPartialCharacters: 1)
                  .bind(
                    Stream.fromIterable([
                      text.substring(0, split),
                      text.substring(split),
                    ]),
                  )
                  .toList();
          sameList(segments, [text], '$abbreviation at split $split');
        }
      }
    },
  );
  await run('lookahead separates subsequent sentence', () async {
    final segments = await const SentenceSegmenter()
        .bind(
          Stream.fromIterable([
            'This is the first complete sentence.',
            ' This is the second complete sentence.',
          ]),
        )
        .toList();
    sameList(segments, [
      'This is the first complete sentence.',
      'This is the second complete sentence.',
    ], 'Lookahead');
  });
  await run('length boundaries preserve grapheme clusters', () async {
    const pair = 'e\u0301👨‍👩‍👧‍👦';
    const text = '$pair$pair$pair';
    final segments = await const SentenceSegmenter(
      maxCharacters: 2,
      minimumPartialCharacters: 1,
    ).bind(Stream.value(text)).toList();
    sameList(segments, [pair, pair, pair], 'Grapheme split');
    check(segments.join() == text, 'Grapheme data lost');
    check(
      segments.every((value) => value.characters.length <= 2),
      'Grapheme budget exceeded',
    );
  });
  await run('punctuation-only text suppressed', () async {
    final segments = await const SentenceSegmenter(minimumPartialCharacters: 1)
        .bind(Stream.fromIterable(['!', '...', '?']))
        .toList();
    check(segments.isEmpty, 'Punctuation requested speech');
  });
  await run('UTF-16 and UTF-8 budgets preserve whole graphemes', () async {
    const pair = 'e\u0301😀';
    final text = List<String>.filled(12, pair).join();
    for (final budgets in [(8, 4096), (2048, 7)]) {
      final segmenter = SentenceSegmenter(
        maxCodeUnits: budgets.$1,
        maxUtf8Bytes: budgets.$2,
        minimumPartialCharacters: 1,
      );
      final segments = await segmenter.bind(Stream.value(text)).toList();
      check(segments.join() == text, 'The encoded budget lost text.');
      check(
        segments.every(
          (segment) =>
              segment.length <= budgets.$1 &&
              utf8.encode(segment).length <= budgets.$2 &&
              segment.characters.every(
                (cluster) => cluster == 'e\u0301' || cluster == '😀',
              ),
        ),
        'A code-unit/byte cap or grapheme boundary was exceeded.',
      );
    }
  });
  await run(
    'indivisible oversized grapheme returns a typed stream error',
    () async {
      final cluster = 'a${List<String>.filled(16, '\u0301').join()}';
      VoiceBrainException? caught;
      try {
        await const SentenceSegmenter(maxCodeUnits: 8)
            .bind(Stream.value(cluster))
            .drain<void>();
      } on VoiceBrainException catch (error) {
        caught = error;
      }
      check(
        caught?.code == VoiceErrorCode.invalidInput,
        'Oversized grapheme was split or silently omitted.',
      );
    },
  );
  await run('source failure discards residual text', () async {
    final source = StreamController<String>();
    final received = <String>[];
    final original = StateError('source failure');
    Object? caught;
    final done = Completer<void>();
    const SentenceSegmenter()
        .bind(source.stream)
        .listen(
          received.add,
          onError: (Object error) => caught = error,
          onDone: done.complete,
        );
    source.add('Residual text without a sentence boundary');
    source.addError(original);
    await source.close();
    await done.future;
    check(identical(caught, original), 'Source error not preserved');
    check(received.isEmpty, 'Uncommitted residual escaped after failure');
  });
  await run(
    'partial deadline emits without waiting for source completion',
    () async {
      final source = StreamController<String>();
      final first = Completer<String>();
      final subscription =
          const SentenceSegmenter(partialDeadline: Duration(milliseconds: 15))
              .bind(source.stream)
              .listen((value) {
                if (!first.isCompleted) first.complete(value);
              });
      source.add('Enough meaningful words to speak without punctuation');
      final value = await first.future.timeout(const Duration(seconds: 1));
      check(
        value == 'Enough meaningful words to speak without punctuation',
        'Partial deadline emitted altered text',
      );
      await subscription.cancel();
      await source.close();
    },
  );
  await run('paused buffer stops and resumes deadline timer', () async {
    final received = <String>[];
    final buffer = const SentenceSegmenter(
      partialDeadline: Duration(milliseconds: 15),
    ).createBuffer(received.add);
    buffer.add('Enough words to emit after a deadline');
    buffer.pause();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    check(received.isEmpty, 'Paused timer emitted');
    buffer.resume();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    check(received.length == 1, 'Resumed timer failed');
    buffer.dispose();
  });
  await run(
    'explicit buffer disposal cancels pending deadline and residual',
    () async {
      final received = <String>[];
      final buffer = const SentenceSegmenter(
        partialDeadline: Duration(milliseconds: 15),
      ).createBuffer(received.add);
      buffer.add('Enough words to emit after a deadline');
      buffer.dispose();
      buffer.add('Must be ignored after disposal.');
      buffer.finish();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      check(received.isEmpty, 'Disposed buffer emitted');
    },
  );
  stdout.writeln(
    '$passed sentence regression groups passed against actual source.',
  );
}

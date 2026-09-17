import 'dart:async';

import 'package:characters/characters.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stt_tts/voice.dart';

void main() {
  test('invalid segment budgets are rejected before subscribing', () {
    const invalid = [
      SentenceSegmenter(maxCharacters: 0),
      SentenceSegmenter(maxCharacters: 513),
      SentenceSegmenter(minimumPartialCharacters: 0),
      SentenceSegmenter(maxCharacters: 10, minimumPartialCharacters: 11),
      SentenceSegmenter(partialDeadline: Duration.zero),
    ];
    for (final segmenter in invalid) {
      expect(
        () => segmenter.bind(const Stream<String>.empty()),
        throwsA(
          isA<VoiceBrainException>().having(
            (error) => error.code,
            'code',
            VoiceErrorCode.invalidInput,
          ),
        ),
      );
    }
  });

  test('a decimal split after its period remains one spoken segment', () async {
    final segments = await const SentenceSegmenter()
        .bind(
          Stream<String>.fromIterable([
            'The measured value is 3.',
            '14 metres.',
          ]),
        )
        .toList();
    expect(segments, ['The measured value is 3.14 metres.']);
  });

  test('EOF flushes a sentence whose final period awaited lookahead', () async {
    final segments = await const SentenceSegmenter()
        .bind(Stream<String>.fromIterable(['A complete spoken sentence.']))
        .toList();
    expect(segments, ['A complete spoken sentence.']);
  });

  test('a following sentence is separated once lookahead arrives', () async {
    final segments = await const SentenceSegmenter()
        .bind(
          Stream<String>.fromIterable([
            'This is the first complete sentence.',
            ' This is the second complete sentence.',
          ]),
        )
        .toList();
    expect(segments, [
      'This is the first complete sentence.',
      'This is the second complete sentence.',
    ]);
  });

  test('hard length boundaries preserve extended grapheme clusters', () async {
    const pair = 'e\u0301👨‍👩‍👧‍👦';
    const text = '$pair$pair$pair';
    final segments = await const SentenceSegmenter(
      maxCharacters: 2,
      minimumPartialCharacters: 1,
    ).bind(Stream<String>.value(text)).toList();
    expect(segments, [pair, pair, pair]);
    expect(segments.join(), text);
    expect(segments.every((segment) => segment.characters.length <= 2), isTrue);
  });

  test('punctuation-only output never becomes a synthesis request', () async {
    final segments = await const SentenceSegmenter(minimumPartialCharacters: 1)
        .bind(Stream<String>.fromIterable(['!', '...', '?']))
        .toList();
    expect(segments, isEmpty);
  });

  test('source failure discards its unsent residual text', () async {
    final source = StreamController<String>();
    final error = StateError('generation failed');
    final expectation = expectLater(
      const SentenceSegmenter().bind(source.stream),
      emitsInOrder([emitsError(same(error)), emitsDone]),
    );
    source.add('Residual text without a sentence boundary');
    source.addError(error);
    await source.close();
    await expectation;
  });
}

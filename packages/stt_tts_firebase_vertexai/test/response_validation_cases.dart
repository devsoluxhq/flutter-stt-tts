// Tests the real pinned 3.2.0 parser; no substitute Firebase API is involved.
// ignore_for_file: implementation_imports

import 'dart:convert';

import 'package:firebase_ai/src/api.dart';
import 'package:firebase_ai/src/error.dart';
import 'package:stt_tts/brain.dart';
import 'package:stt_tts_firebase_vertexai/src/response_validation.dart';

void runResponseValidationChecks(
  void Function(String name, void Function() body) test,
) {
  final parser = VertexSerialization();
  Map<String, Object?> candidate({
    List<Map<String, Object?>> parts = const [
      {'text': 'Visible answer.'},
    ],
    String? reason,
    bool? blocked,
  }) => {
    'content': {'role': 'model', 'parts': parts},
    'finishReason': ?reason,
    if (blocked != null)
      'safetyRatings': [
        {
          'category': 'HARM_CATEGORY_HARASSMENT',
          'probability': 'LOW',
          'blocked': blocked,
        },
      ],
  };

  GenerateContentResponse response(Map<String, Object?> value) => parser
      .parseGenerateContentResponse(jsonDecode(jsonEncode(value)) as Object);
  GenerateContentResponse one(Map<String, Object?> value) => response({
    'candidates': [value],
  });
  FirebaseResponseGuard guard({int limit = 1000}) =>
      FirebaseResponseGuard(maxOutputCharacters: limit);

  test('candidate blocked flag rejects text without a finish reason', () {
    expectFailure(
      () => guard().accept(one(candidate(blocked: true))),
      BrainFailureCode.contentRefused,
    );
  });
  test('prompt blocked rating is inspected independently of blockReason', () {
    expectFailure(
      () => guard().accept(
        response({
          'promptFeedback': {
            'safetyRatings': [
              {
                'category': 'HARM_CATEGORY_HARASSMENT',
                'probability': 'LOW',
                'blocked': true,
              },
            ],
          },
        }),
      ),
      BrainFailureCode.contentRefused,
    );
  });
  test('known safety and recitation do not permit local retry', () {
    for (final reason in ['SAFETY', 'RECITATION']) {
      expectFailure(
        () => guard().accept(one(candidate(reason: reason))),
        BrainFailureCode.contentRefused,
      );
    }
    check(!BrainFailureCode.contentRefused.permitsLocalFallback);
  });
  test('unknown modern finish reasons fail closed at the actual parser', () {
    for (final reason in ['BLOCKLIST', 'PROHIBITED_CONTENT', 'SPII']) {
      expectUnsupportedParserFailure(() => one(candidate(reason: reason)));
    }
    check(!BrainFailureCode.unsupportedResponse.permitsLocalFallback);
  });
  test('unknown prompt block and harm category fail closed', () {
    expectUnsupportedParserFailure(
      () => response({
        'promptFeedback': {
          'blockReason': 'BLOCKLIST',
          'safetyRatings': <Object?>[],
        },
      }),
    );
    expectUnsupportedParserFailure(
      () => response({
        'promptFeedback': {
          'safetyRatings': [
            {
              'category': 'HARM_CATEGORY_NEW_PROVIDER_POLICY',
              'probability': 'LOW',
            },
          ],
        },
      }),
    );
  });
  test('known but ambiguous terminal reasons fail closed', () {
    for (final reason in ['OTHER', 'UNSPECIFIED']) {
      expectFailure(
        () => guard().accept(one(candidate(reason: reason))),
        BrainFailureCode.unsupportedResponse,
      );
    }
  });
  test('unblocked metadata-only prompt feedback does not imply refusal', () {
    final stream = guard();
    check(
      stream.accept(
            response({
              'promptFeedback': {'safetyRatings': <Object?>[]},
            }),
          ) ==
          null,
    );
    check(stream.accept(one(candidate(reason: 'STOP'))) == 'Visible answer.');
    stream.finish();
  });
  test('thought text is excluded while visible text stays incremental', () {
    final stream = guard();
    check(
      stream.accept(
            one(
              candidate(
                parts: [
                  {'text': 'Private thought.', 'thought': true},
                  {'text': 'Visible '},
                ],
              ),
            ),
          ) ==
          'Visible ',
    );
    check(
      stream.accept(
            one(
              candidate(
                parts: [
                  {'text': 'answer.'},
                ],
                reason: 'STOP',
              ),
            ),
          ) ==
          'answer.',
    );
    stream.finish();
  });
  test('tool and inline data parts are rejected even beside valid text', () {
    for (final nonTextPart in [
      <String, Object?>{
        'functionCall': {'name': 'unrequested', 'args': <String, Object?>{}},
      },
      <String, Object?>{
        'inlineData': {'mimeType': 'image/png', 'data': 'AQI='},
      },
    ]) {
      expectFailure(
        () => guard().accept(
          one(
            candidate(
              parts: [
                {'text': 'Text.'},
                nonTextPart,
              ],
            ),
          ),
        ),
        BrainFailureCode.unsupportedResponse,
      );
    }
  });
  test(
    'a blocked extra candidate cannot become retryable protocol failure',
    () {
      expectFailure(
        () => guard().accept(
          response({
            'candidates': [candidate(), candidate(blocked: true)],
          }),
        ),
        BrainFailureCode.contentRefused,
      );
      expectFailure(
        () => guard().accept(
          response({
            'candidates': [candidate(), candidate()],
          }),
        ),
        BrainFailureCode.unsupportedResponse,
      );
    },
  );
  test('text limit bounds concatenation and cumulative output', () {
    final stream = guard(limit: 10);
    check(
      stream.accept(
            one(
              candidate(
                parts: [
                  {'text': '12345'},
                ],
              ),
            ),
          ) ==
          '12345',
    );
    expectFailure(
      () => stream.accept(
        one(
          candidate(
            parts: [
              {'text': '123'},
              {'text': '456'},
            ],
          ),
        ),
      ),
      BrainFailureCode.resourceLimit,
    );
  });
  test(
    'whitespace-only or abruptly ended streams are retryable protocol failures',
    () {
      final empty = guard();
      empty.accept(
        one(
          candidate(
            parts: [
              {'text': '  '},
            ],
            reason: 'STOP',
          ),
        ),
      );
      expectFailure(empty.finish, BrainFailureCode.protocol);
      final interrupted = guard();
      interrupted.accept(one(candidate()));
      expectFailure(interrupted.finish, BrainFailureCode.protocol);
    },
  );
  test(
    'metadata after terminal is accepted, later candidates are rejected',
    () {
      final stream = guard();
      stream.accept(one(candidate(reason: 'STOP')));
      check(
        stream.accept(
              response({
                'usageMetadata': {'totalTokenCount': 5},
              }),
            ) ==
            null,
      );
      stream.finish();
      expectFailure(
        () => stream.accept(one(candidate())),
        BrainFailureCode.unsupportedResponse,
      );
    },
  );
  test('excessive part counts and invalid configuration are bounded', () {
    expectFailure(
      () =>
          guard().accept(one(candidate(parts: List.filled(257, {'text': ''})))),
      BrainFailureCode.resourceLimit,
    );
    expectFailure(() => guard(limit: 0), BrainFailureCode.configuration);
  });
  test(
    'SDK format failures are sanitized and arbitrary exceptions stay unknown',
    () {
      check(
        classifyFirebaseResponseParseError(
              FirebaseAISdkException('Provider payload must stay private'),
            ) ==
            BrainFailureCode.unsupportedResponse,
      );
      check(classifyFirebaseResponseParseError(StateError('private')) == null);
      check(
        !const BrainException(BrainFailureCode.unsupportedResponse)
            .toString()
            .contains('payload'),
      );
    },
  );
}

void check(bool condition) {
  if (!condition) {
    throw StateError('Firebase response contract assertion failed.');
  }
}

void expectFailure(void Function() action, BrainFailureCode expected) {
  try {
    action();
  } on BrainException catch (error) {
    check(error.code == expected);
    return;
  }
  throw StateError('Expected a sanitized Firebase response failure.');
}

void expectUnsupportedParserFailure(void Function() parse) {
  try {
    parse();
  } catch (error) {
    check(
      classifyFirebaseResponseParseError(error) ==
          BrainFailureCode.unsupportedResponse,
    );
    return;
  }
  throw StateError('Expected the pinned parser to reject an unknown format.');
}

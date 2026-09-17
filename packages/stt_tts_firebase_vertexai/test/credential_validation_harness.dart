import 'dart:convert';
import 'dart:io';

import 'package:stt_tts_firebase_vertexai/src/credential_validation.dart';

void main() {
  final now = DateTime.utc(2026, 9, 17, 12);
  final nowSeconds = now.millisecondsSinceEpoch ~/ 1000;

  String token({
    String algorithm = 'RS256',
    String issuer = 'https://firebaseappcheck.googleapis.com/123456789',
    Object audience = const ['projects/123456789'],
    String subject = '1:123456789:android:example',
    int? expires,
    Object? notBefore,
  }) {
    String encode(Object object) =>
        base64Url.encode(utf8.encode(jsonEncode(object))).replaceAll('=', '');
    return '${encode({'alg': algorithm, 'typ': 'JWT'})}.'
        '${encode({'iss': issuer, 'aud': audience, 'sub': subject, 'iat': nowSeconds - 60, 'exp': expires ?? nowSeconds + 300, 'nbf': ?notBefore})}.'
        '${base64Url.encode(List<int>.filled(64, 7)).replaceAll('=', '')}';
  }

  bool valid(String candidate) => structurallyValidFirebaseJwt(
    token: candidate,
    issuer: 'https://firebaseappcheck.googleapis.com/123456789',
    audience: 'projects/123456789',
    subject: '1:123456789:android:example',
    audienceIsList: true,
    now: now,
  );

  test(
    'structural check accepts plausible claims without claiming authenticity',
    () {
      // This signature is intentionally fabricated. The provider, not this local
      // readiness check, must establish whether a token is authentic.
      expect(valid(token()), isTrue);
    },
  );
  test('rejects expired or immediately expiring credentials', () {
    expect(valid(token(expires: nowSeconds - 1)), isFalse);
    expect(valid(token(expires: nowSeconds + 3)), isFalse);
  });
  test('rejects another project audience', () {
    expect(valid(token(audience: ['projects/987654321'])), isFalse);
  });
  test('rejects another app subject', () {
    expect(valid(token(subject: '1:123456789:android:other')), isFalse);
  });
  test('rejects another issuer', () {
    expect(valid(token(issuer: 'https://invalid.example')), isFalse);
  });
  test('rejects unsigned JWTs and malformed base64', () {
    expect(valid(token(algorithm: 'none')), isFalse);
    expect(valid('a.b.c'), isFalse);
    expect(valid('a.%bad.c'), isFalse);
  });
  test('bounds credential input before decoding', () {
    expect(valid(List<String>.filled(16385, 'x').join()), isFalse);
  });
  test('rejects future not-before claims and mixed audience types', () {
    expect(valid(token(notBefore: nowSeconds + 120)), isFalse);
    expect(valid(token(notBefore: 'tomorrow')), isFalse);
    expect(valid(token(audience: ['projects/123456789', 123])), isFalse);
    expect(valid(token(notBefore: nowSeconds - 60)), isTrue);
  });
  test('Firebase Auth identity uses a project ID string audience', () {
    final idToken = token(
      issuer: 'https://securetoken.google.com/example-project',
      audience: 'example-project',
      subject: 'signed-in-user',
    );
    expect(
      structurallyValidFirebaseJwt(
        token: idToken,
        issuer: 'https://securetoken.google.com/example-project',
        audience: 'example-project',
        subject: 'signed-in-user',
        now: now,
      ),
      isTrue,
    );
    expect(
      structurallyValidFirebaseJwt(
        token: idToken,
        issuer: 'https://securetoken.google.com/example-project',
        audience: 'example-project',
        subject: 'another-user',
        now: now,
      ),
      isFalse,
    );
  });
  test('public API key check rejects whitespace and empty values', () {
    expect(plausibleFirebaseApiKey(''), isFalse);
    expect(plausibleFirebaseApiKey('AIza not-a-valid-key-material'), isFalse);
    expect(
      plausibleFirebaseApiKey('AIzaExampleOnlyDoNotUseAsRealCredential'),
      isTrue,
    );
  });
}

int _checks = 0;
const bool isTrue = true;
const bool isFalse = false;
void expect(Object? actual, Object? expected) {
  if (actual != expected) throw StateError('Credential assertion failed.');
}

void test(String name, void Function() body) {
  body();
  _checks++;
  stdout.writeln('PASS $_checks: $name');
}

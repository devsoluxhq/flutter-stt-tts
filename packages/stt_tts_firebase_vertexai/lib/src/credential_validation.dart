import 'dart:convert';

/// Syntactic plausibility only. A key's permissions and revocation can only be
/// established by the provider. Firebase's project API key is public config.
bool plausibleFirebaseApiKey(String value) =>
    value.length >= 20 &&
    value.length <= 256 &&
    RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(value);

/// Validates bounded JWT syntax and declared claims without verifying its
/// signature. Never use this check as a server-side authentication decision.
bool structurallyValidFirebaseJwt({
  required String token,
  required String issuer,
  required String audience,
  required String subject,
  required DateTime now,
  bool audienceIsList = false,
}) {
  if (token.isEmpty ||
      token.length > 16384 ||
      subject.isEmpty ||
      subject.length > 256) {
    return false;
  }
  try {
    final parts = token.split('.');
    if (parts.length != 3 ||
        parts.any(
          (part) => part.isEmpty || !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(part),
        )) {
      return false;
    }
    final header = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[0]))),
    );
    final claims = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
    final signature = base64Url.decode(base64Url.normalize(parts[2]));
    if (header is! Map<String, dynamic> ||
        claims is! Map<String, dynamic> ||
        signature.isEmpty ||
        header['alg'] != 'RS256' ||
        header['typ'] != 'JWT') {
      return false;
    }
    final nowSeconds = now.millisecondsSinceEpoch ~/ 1000;
    final expires = claims['exp'];
    final issued = claims['iat'];
    final notBefore = claims['nbf'];
    final tokenAudience = claims['aud'];
    if (expires is! int ||
        expires <= nowSeconds + 5 ||
        issued is! int ||
        issued < 0 ||
        issued > nowSeconds + 60 ||
        issued >= expires ||
        (notBefore != null &&
            (notBefore is! int || notBefore > nowSeconds + 60)) ||
        claims['iss'] != issuer ||
        claims['sub'] != subject) {
      return false;
    }
    return audienceIsList
        ? tokenAudience is List &&
              tokenAudience.every((value) => value is String) &&
              tokenAudience.contains(audience)
        : tokenAudience == audience;
  } on FormatException {
    return false;
  }
}

import 'dart:async';
import 'dart:io';

import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_vertexai/firebase_vertexai.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:stt_tts/brain.dart';

import 'src/credential_validation.dart';
import 'src/response_validation.dart';

/// The exact SDK objects used by both preflight and request authentication.
final class FirebaseCredentialContext {
  const FirebaseCredentialContext({
    required this.app,
    required this.appCheck,
    this.auth,
  });
  final FirebaseApp app;
  final FirebaseAppCheck appCheck;
  final FirebaseAuth? auth;
}

/// Short-lived in-memory snapshot. Do not log or persist this object.
/// The snapshot is checked locally; the SDK obtains and attaches its own tokens
/// through the same appCheck/auth objects when it sends the request.
final class FirebaseCredentialSnapshot {
  const FirebaseCredentialSnapshot({required this.appCheckToken, this.idToken});
  final String? appCheckToken;
  final String? idToken;

  @override
  String toString() => 'FirebaseCredentialSnapshot(redacted)';
}

typedef FirebaseCredentialReader =
    Future<FirebaseCredentialSnapshot> Function(
      FirebaseCredentialContext context,
    );

/// Use SDK-cached credentials; SDKs may refresh asynchronously when necessary.
/// The adapter places a deadline around this operation at each turn. A late
/// refresh may help a later turn; it never reactivates a cancelled cloud turn.
Future<FirebaseCredentialSnapshot> readFirebaseSdkCredentials(
  FirebaseCredentialContext context,
) async {
  final tokens = await Future.wait<String?>([
    context.appCheck.getToken(false),
    context.auth?.currentUser?.getIdToken(false) ?? Future<String?>.value(),
  ]);
  return FirebaseCredentialSnapshot(
    appCheckToken: tokens[0],
    idToken: tokens[1],
  );
}

/// Optional compatibility adapter for firebase_vertexai 2.2.0 / firebase_ai
/// 3.2.0. Its asynchronous I/O is independent of audio callbacks and local
/// inference. FlutterFire SDK calls stay on the Flutter root isolate.
///
/// This legacy SDK does not expose HTTP abort/client disposal through its
/// public model API. Cancellation immediately closes this adapter's delivery
/// path and returns the SDK subscription cleanup Future. The router must detach
/// cleanup from fallback dispatch and place a deadline around final disposal.
final class FirebaseVertexAiBrain implements CloudBrain {
  FirebaseVertexAiBrain({
    required FirebaseApp app,
    required FirebaseAppCheck appCheck,
    required this.modelName,
    FirebaseAuth? auth,
    this.requireSignedInUser = false,
    this.location = 'us-central1',
    this.maxOutputTokens = 256,
    this.maxOutputCharacters = 8192,
    this.maxPromptCharacters = 16384,
    this.credentialDeadline = const Duration(milliseconds: 75),
    FirebaseCredentialReader readCredentials = readFirebaseSdkCredentials,
  }) : _context = FirebaseCredentialContext(
         app: app,
         appCheck: appCheck,
         auth: auth,
       ),
       // Keep the injectable public parameter name independent of its field.
       // ignore: prefer_initializing_formals
       _readCredentials = readCredentials;

  final String modelName;
  final String location;
  final bool requireSignedInUser;
  final int maxOutputTokens;
  final int maxOutputCharacters;
  final int maxPromptCharacters;
  final Duration credentialDeadline;
  final FirebaseCredentialContext _context;
  final FirebaseCredentialReader _readCredentials;
  // Both owners are detached, cancelled and drained together in cancel().
  // ignore: cancel_subscriptions
  StreamSubscription<GenerateContentResponse>? _subscription;
  // ignore: cancel_subscriptions
  StreamSubscription<User?>? _authSubscription;
  StreamController<String>? _output;
  Future<void>? _cleanup;
  Future<void>? _disposeWork;
  BrainException? _cleanupFailure;
  Future<FirebaseCredentialSnapshot>? _credentialWork;
  Stopwatch? _readinessAge;
  String? _validatedUserId;
  int _epoch = 0;
  bool _disposed = false;

  @override
  String get id => 'firebase_vertexai';

  bool get _supported {
    if (kIsWeb) return false;
    return switch (defaultTargetPlatform) {
      TargetPlatform.android ||
      TargetPlatform.iOS ||
      TargetPlatform.macOS => true,
      _ => false,
    };
  }

  BrainException _failure(BrainFailureCode code) =>
      BrainException(code, providerId: id);

  bool _sameApp(FirebaseApp candidate) {
    final expected = _context.app;
    return candidate.name == expected.name &&
        candidate.options.projectId == expected.options.projectId &&
        candidate.options.appId == expected.options.appId &&
        candidate.options.messagingSenderId ==
            expected.options.messagingSenderId &&
        candidate.options.apiKey == expected.options.apiKey;
  }

  BrainFailureCode? _configurationFailure() {
    final options = _context.app.options;
    if (modelName.isEmpty ||
        modelName.length > 256 ||
        !RegExp(
          r'^(?:models/)?[A-Za-z0-9][A-Za-z0-9._-]*$',
        ).hasMatch(modelName) ||
        location.isEmpty ||
        location.length > 64 ||
        !RegExp(r'^[a-z0-9-]+$').hasMatch(location) ||
        maxOutputTokens < 1 ||
        maxOutputTokens > 4096 ||
        maxOutputCharacters < 1 ||
        maxOutputCharacters > 65536 ||
        maxPromptCharacters < 1 ||
        maxPromptCharacters > 65536 ||
        credentialDeadline <= Duration.zero ||
        credentialDeadline > const Duration(milliseconds: 150)) {
      return BrainFailureCode.configuration;
    }
    if (options.apiKey.isEmpty) return BrainFailureCode.missingCredentials;
    if (!plausibleFirebaseApiKey(options.apiKey)) {
      return BrainFailureCode.malformedCredentials;
    }
    if (options.projectId.isEmpty ||
        options.projectId.length > 256 ||
        options.appId.isEmpty ||
        options.appId.length > 256 ||
        !RegExp(r'^\d+$').hasMatch(options.messagingSenderId) ||
        !_sameApp(_context.appCheck.app) ||
        (_context.auth != null && !_sameApp(_context.auth!.app))) {
      return BrainFailureCode.configuration;
    }
    if (requireSignedInUser && _context.auth?.currentUser == null) {
      return BrainFailureCode.missingCredentials;
    }
    return null;
  }

  @override
  Future<CloudReadiness> validateCredentials() async {
    _readinessAge = null;
    if (_disposed) {
      return const CloudReadiness.unavailable(BrainFailureCode.disposed);
    }
    if (!_supported ||
        _cleanup != null ||
        _cleanupFailure != null ||
        _credentialWork != null) {
      return const CloudReadiness.unavailable(BrainFailureCode.unavailable);
    }
    if (_output != null) {
      return const CloudReadiness.unavailable(BrainFailureCode.busy);
    }
    final epoch = ++_epoch;
    try {
      final configuration = _configurationFailure();
      if (configuration != null) {
        return CloudReadiness.unavailable(configuration);
      }
      final userId = _context.auth?.currentUser?.uid;
      final credentialWork = Future<FirebaseCredentialSnapshot>.sync(
        () => _readCredentials(_context),
      );
      _credentialWork = credentialWork;
      void releaseCredentialWork() {
        if (identical(_credentialWork, credentialWork)) _credentialWork = null;
      }

      // A timed-out SDK refresh cannot be aborted by this legacy SDK. Retain
      // one tracked task, observe its completion and prevent refresh storms.
      unawaited(
        credentialWork.then<void>(
          (_) => releaseCredentialWork(),
          onError: (Object _, StackTrace _) => releaseCredentialWork(),
        ),
      );
      final snapshot = await credentialWork.timeout(credentialDeadline);
      if (_disposed || epoch != _epoch) {
        return const CloudReadiness.unavailable(BrainFailureCode.cancelled);
      }
      final appCheckToken = snapshot.appCheckToken;
      if (appCheckToken == null || appCheckToken.isEmpty) {
        return const CloudReadiness.unavailable(
          BrainFailureCode.missingCredentials,
        );
      }
      final now = DateTime.now().toUtc();
      final options = _context.app.options;
      if (!structurallyValidFirebaseJwt(
        token: appCheckToken,
        issuer:
            'https://firebaseappcheck.googleapis.com/${options.messagingSenderId}',
        audience: 'projects/${options.messagingSenderId}',
        subject: options.appId,
        audienceIsList: true,
        now: now,
      )) {
        return const CloudReadiness.unavailable(
          BrainFailureCode.malformedCredentials,
        );
      }
      if (userId != _context.auth?.currentUser?.uid) {
        return const CloudReadiness.unavailable(
          BrainFailureCode.authentication,
        );
      }
      // Validate an ID token whenever the SDK has a current user, even when
      // anonymous app access is permitted. Never accept a token for another app.
      if (userId != null || requireSignedInUser) {
        final idToken = snapshot.idToken;
        if (idToken == null || idToken.isEmpty || userId == null) {
          return const CloudReadiness.unavailable(
            BrainFailureCode.missingCredentials,
          );
        }
        if (!structurallyValidFirebaseJwt(
          token: idToken,
          issuer: 'https://securetoken.google.com/${options.projectId}',
          audience: options.projectId,
          subject: userId,
          now: now,
        )) {
          return const CloudReadiness.unavailable(
            BrainFailureCode.malformedCredentials,
          );
        }
      }
      _readinessAge = Stopwatch()..start();
      _validatedUserId = userId;
      return const CloudReadiness.ready();
    } catch (error) {
      if (_disposed || epoch != _epoch) {
        return const CloudReadiness.unavailable(BrainFailureCode.cancelled);
      }
      return CloudReadiness.unavailable(_classify(error));
    }
  }

  @override
  Stream<String> generate(String prompt) {
    late StreamController<String> output;
    output = StreamController<String>(
      onListen: () => _start(prompt, output),
      // A paused consumer would otherwise let SDK responses accumulate in an
      // unbounded controller queue. The router continuously drains this stream.
      onPause: () => _finish(output, BrainFailureCode.consumerTooSlow),
      onCancel: () {
        if (identical(_output, output)) return cancel();
        return Future<void>.value();
      },
    );
    return output.stream;
  }

  void _start(String prompt, StreamController<String> output) {
    void reject(BrainFailureCode code) {
      output.addError(_failure(code));
      unawaited(output.close());
    }

    if (_disposed) return reject(BrainFailureCode.disposed);
    if (_output != null || _cleanup != null) {
      return reject(BrainFailureCode.busy);
    }
    if (_cleanupFailure != null) return reject(BrainFailureCode.unavailable);
    if (prompt.trim().isEmpty || prompt.length > maxPromptCharacters) {
      return reject(BrainFailureCode.invalidPrompt);
    }
    final readinessAge = _readinessAge;
    _readinessAge = null; // One readiness ticket belongs to exactly one turn.
    try {
      final configuration = _configurationFailure();
      if (configuration != null) return reject(configuration);
      if (readinessAge == null ||
          readinessAge.elapsed > const Duration(seconds: 1) ||
          _validatedUserId != _context.auth?.currentUser?.uid) {
        return reject(BrainFailureCode.authentication);
      }
    } catch (_) {
      return reject(BrainFailureCode.configuration);
    }
    final epoch = ++_epoch;
    _output = output;
    final guard = FirebaseResponseGuard(
      maxOutputCharacters: maxOutputCharacters,
    );
    try {
      // ignore: deprecated_member_use
      final vertex = FirebaseVertexAI.instanceFor(
        app: _context.app,
        appCheck: _context.appCheck,
        auth: _context.auth,
        location: location,
      );
      // Version 2.2.0 caches by app name, ignoring subsequent object/location
      // arguments. Reject mismatches rather than silently using another identity.
      if (!identical(vertex.appCheck, _context.appCheck) ||
          !identical(vertex.auth, _context.auth) ||
          !_sameApp(vertex.app) ||
          vertex.location != location) {
        _finish(output, BrainFailureCode.configuration);
        return;
      }
      final model = vertex.generativeModel(
        model: modelName,
        generationConfig: GenerationConfig(
          maxOutputTokens: maxOutputTokens,
          candidateCount: 1,
          responseMimeType: 'text/plain',
          responseModalities: [ResponseModalities.text],
        ),
      );
      final validatedUserId = _validatedUserId;
      // Suppress delivery as soon as the SDK reports an identity transition.
      // The legacy HTTP client may still be awaiting headers; backend Auth/App
      // Check enforcement remains necessary and transport abort is a release gate.
      _authSubscription = _context.auth?.authStateChanges().listen(
        (User? user) {
          if (epoch == _epoch && user?.uid != validatedUserId) {
            _finish(output, BrainFailureCode.authentication);
          }
        },
        onError: (Object error, StackTrace _) {
          if (epoch == _epoch) _finish(output, _classify(error));
        },
      );
      if (epoch != _epoch || _disposed) {
        unawaited(cancel().catchError((Object _) {}));
        return;
      }
      _subscription = model
          .generateContentStream([Content.text(prompt)])
          .listen(
            (GenerateContentResponse response) {
              if (epoch != _epoch || _disposed) return;
              try {
                if (_context.auth?.currentUser?.uid != validatedUserId) {
                  _finish(output, BrainFailureCode.authentication);
                  return;
                }
                final delta = guard.accept(response);
                if (delta == null || delta.isEmpty) return;
                output.add(delta);
              } catch (error) {
                _finish(output, _classify(error, duringResponse: true));
              }
            },
            onError: (Object error, StackTrace _) {
              if (epoch == _epoch) {
                _finish(output, _classify(error, duringResponse: true));
              }
            },
            onDone: () {
              if (epoch != _epoch) return;
              try {
                guard.finish();
                _finish(output, null);
              } catch (error) {
                _finish(output, _classify(error, duringResponse: true));
              }
            },
            cancelOnError: false,
          );
      if (epoch != _epoch || _disposed) {
        unawaited(cancel().catchError((Object _) {}));
      }
    } catch (error) {
      _finish(output, _classify(error));
    }
  }

  void _finish(StreamController<String> output, BrainFailureCode? code) {
    if (!identical(_output, output)) return;
    if (code != null && !output.isClosed) output.addError(_failure(code));
    // Invalidates all later callbacks immediately. Neither controller closure
    // nor transport cleanup is awaited before the router can select local.
    unawaited(cancel().catchError((Object _) {}));
  }

  @override
  Future<void> cancel() {
    ++_epoch;
    _readinessAge = null;
    _validatedUserId = null;
    final output = _output;
    final subscription = _subscription;
    final authSubscription = _authSubscription;
    final previousCleanup = _cleanup;
    _output = null;
    _subscription = null;
    _authSubscription = null;
    if (output != null && !output.isClosed) unawaited(output.close());
    if (subscription == null && authSubscription == null) {
      return _cleanup ?? Future<void>.value();
    }
    late Future<void> cleanup;
    cleanup =
        Future.wait<void>([
              ?previousCleanup,
              if (subscription != null) Future<void>.sync(subscription.cancel),
              if (authSubscription != null)
                Future<void>.sync(authSubscription.cancel),
            ])
            .then<void>(
              (_) {},
              onError: (Object _, StackTrace _) {
                // Unknown cleanup completion is not permission to reuse this SDK.
                _cleanupFailure = _failure(BrainFailureCode.cleanupFailed);
                throw _cleanupFailure!;
              },
            )
            .whenComplete(() {
              if (identical(_cleanup, cleanup)) _cleanup = null;
            });
    _cleanup = cleanup;
    // Retain and expose cleanup but also install an observer when a caller
    // intentionally detaches it during fallback. No provider payload is logged.
    unawaited(cleanup.catchError((Object _) {}));
    return cleanup;
  }

  @override
  Future<void> dispose() => _disposeWork ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    final credentialWork = _credentialWork;
    await Future.wait<void>([
      cancel(),
      if (credentialWork != null)
        credentialWork.then<void>(
          (_) {},
          onError: (Object error, StackTrace _) {
            throw _failure(_classify(error));
          },
        ),
    ]);
    final cleanupFailure = _cleanupFailure;
    if (cleanupFailure != null) throw cleanupFailure;
  }

  BrainFailureCode _classify(Object error, {bool duringResponse = false}) {
    if (error is BrainException) return error.code;
    if (duringResponse) {
      final responseFailure = classifyFirebaseResponseParseError(error);
      if (responseFailure != null) return responseFailure;
    }
    if (error is TimeoutException) return BrainFailureCode.timeout;
    if (error is MissingPluginException) return BrainFailureCode.unavailable;
    if (error is InvalidApiKey) return BrainFailureCode.authentication;
    if (error is UnsupportedUserLocation) return BrainFailureCode.configuration;
    if (error is http.ClientException) return BrainFailureCode.network;
    if (error is IOException) return BrainFailureCode.network;
    if (error is FormatException) return BrainFailureCode.malformedCredentials;
    if (error is VertexAISdkException) {
      return BrainFailureCode.unsupportedResponse;
    }
    if (error is FirebaseException) {
      return switch (error.code) {
        'invalid-api-key' ||
        'invalid-user-token' ||
        'user-token-expired' ||
        'unauthenticated' ||
        'user-disabled' => BrainFailureCode.authentication,
        'permission-denied' ||
        'app-not-authorized' => BrainFailureCode.permissionDenied,
        'network-request-failed' => BrainFailureCode.network,
        'too-many-requests' ||
        'resource-exhausted' => BrainFailureCode.rateLimited,
        'unavailable' => BrainFailureCode.unavailable,
        'no-app' ||
        'invalid-app-credential' ||
        'app-not-verified' => BrainFailureCode.configuration,
        _ => BrainFailureCode.unavailable,
      };
    }
    // These legacy exception types do not preserve the HTTP status code.
    // Do not infer auth/quota from localized message text or expose that text.
    if (error is ServerException || error is VertexAIException) {
      return BrainFailureCode.unavailable;
    }
    return BrainFailureCode.internal;
  }
}

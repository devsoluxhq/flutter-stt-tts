/// Pure Dart contracts shared by the offline core and separately installed
/// cloud adapters. This library imports neither Flutter nor a cloud SDK.
library;

enum BrainSource { local, cloud }

/// Stable, safe error categories. Provider response bodies, credentials and
/// prompts must never be included in exceptions crossing this boundary.
enum BrainFailureCode {
  missingCredentials,
  malformedCredentials,
  authentication,
  permissionDenied,
  network,
  timeout,
  rateLimited,
  unavailable,
  configuration,
  contentRefused,
  unsupportedResponse,
  protocol,
  resourceLimit,
  cancelled,
  internal,
  localUnavailable,
  busy,
  disposed,
  invalidPrompt,
  consumerTooSlow,
  cleanupFailed,
  cleanupTimeout,
}

extension BrainFailurePolicy on BrainFailureCode {
  /// A provider refusal or explicit cancellation must not be retried locally.
  /// Unknown failures fail closed until their adapter classifies them.
  bool get permitsLocalFallback => switch (this) {
    BrainFailureCode.missingCredentials ||
    BrainFailureCode.malformedCredentials ||
    BrainFailureCode.authentication ||
    BrainFailureCode.permissionDenied ||
    BrainFailureCode.network ||
    BrainFailureCode.timeout ||
    BrainFailureCode.rateLimited ||
    BrainFailureCode.unavailable ||
    BrainFailureCode.configuration ||
    BrainFailureCode.protocol => true,
    _ => false,
  };

  String get safeMessage => switch (this) {
    BrainFailureCode.missingCredentials => 'Cloud credentials are missing.',
    BrainFailureCode.malformedCredentials =>
      'Cloud credentials have an invalid structure.',
    BrainFailureCode.authentication => 'Cloud authentication was rejected.',
    BrainFailureCode.permissionDenied => 'Cloud access was rejected.',
    BrainFailureCode.network => 'The cloud connection failed.',
    BrainFailureCode.timeout => 'The operation exceeded its deadline.',
    BrainFailureCode.rateLimited => 'The cloud service is rate limited.',
    BrainFailureCode.unavailable => 'The cloud service is unavailable.',
    BrainFailureCode.configuration => 'The brain configuration is invalid.',
    BrainFailureCode.contentRefused => 'The provider declined this request.',
    BrainFailureCode.unsupportedResponse =>
      'The provider response cannot be safely interpreted.',
    BrainFailureCode.protocol => 'The provider returned an invalid response.',
    BrainFailureCode.resourceLimit => 'The turn exceeded its resource budget.',
    BrainFailureCode.cancelled => 'The turn was cancelled.',
    BrainFailureCode.internal => 'The provider failed without a safe category.',
    BrainFailureCode.localUnavailable => 'The local worker is not ready.',
    BrainFailureCode.busy => 'A brain turn or its local cleanup is active.',
    BrainFailureCode.disposed => 'The brain router has been disposed.',
    BrainFailureCode.invalidPrompt => 'The prompt is empty or too large.',
    BrainFailureCode.consumerTooSlow =>
      'The output consumer exceeded its budget.',
    BrainFailureCode.cleanupFailed => 'Provider cleanup failed.',
    BrainFailureCode.cleanupTimeout =>
      'Provider cleanup exceeded its deadline.',
  };
}

final class BrainException implements Exception {
  const BrainException(this.code, {this.providerId});

  final BrainFailureCode code;
  final String? providerId;
  String get message => code.safeMessage;

  // Even an incorrectly supplied providerId cannot expose secrets through logs.
  @override
  String toString() => 'BrainException(${code.name}): $message';
}

final class CloudReadiness {
  const CloudReadiness.ready() : failure = null;
  const CloudReadiness.unavailable(BrainFailureCode code) : failure = code;

  final BrainFailureCode? failure;
  bool get isReady => failure == null;
}

/// An eagerly initialized worker. [generate] must return immediately; inference
/// and tokenization run in its isolate or a native worker. Output is text DELTAS.
/// [cancel] fences stale tokens and drains the active request before completion.
/// [dispose] drains inference before releasing native model ownership.
abstract interface class LocalTextBrain {
  bool get isReady;
  Stream<String> generate(String prompt);
  Future<void> cancel();
  Future<void> dispose();
}

/// Implemented in optional adapter packages. Structural preflight is not proof
/// of server-side credential acceptance. Implementations must classify errors,
/// cap transport/worker queues, and never return accumulated-response snapshots.
/// Cancellation must suppress late callbacks even when HTTP abort is unavailable.
abstract interface class CloudBrain {
  String get id;
  Future<CloudReadiness> validateCredentials();
  Stream<String> generate(String prompt);
  Future<void> cancel();
  Future<void> dispose();
}

final class BrainRouterConfig {
  const BrainRouterConfig({
    this.credentialTimeout = const Duration(milliseconds: 750),
    this.firstTokenTimeout = const Duration(seconds: 3),
    this.inactivityTimeout = const Duration(seconds: 2),
    this.cloudTurnTimeout = const Duration(seconds: 30),
    this.cleanupTimeout = const Duration(seconds: 2),
    this.maxConsumerPause = const Duration(seconds: 2),
    this.maxPromptCodeUnits = 16384,
    this.maxSourceDeltaCodeUnits = 65536,
    this.maxOutputDeltaCodeUnits = 1024,
    this.maxResponseCodeUnits = 65536,
    this.maxPendingEvents = 32,
    this.maxPendingCodeUnits = 8192,
  });

  final Duration credentialTimeout;
  final Duration firstTokenTimeout;
  final Duration inactivityTimeout;
  final Duration cloudTurnTimeout;
  final Duration cleanupTimeout;
  final Duration maxConsumerPause;
  final int maxPromptCodeUnits;
  final int maxSourceDeltaCodeUnits;
  final int maxOutputDeltaCodeUnits;
  final int maxResponseCodeUnits;
  final int maxPendingEvents;
  final int maxPendingCodeUnits;

  void validate() {
    final durations = [
      credentialTimeout,
      firstTokenTimeout,
      inactivityTimeout,
      cloudTurnTimeout,
      cleanupTimeout,
      maxConsumerPause,
    ];
    final limits = [
      maxPromptCodeUnits,
      maxSourceDeltaCodeUnits,
      maxResponseCodeUnits,
      maxPendingEvents,
      maxPendingCodeUnits,
    ];
    if (durations.any((value) => value <= Duration.zero) ||
        limits.any((value) => value < 1) ||
        maxOutputDeltaCodeUnits < 2 ||
        maxOutputDeltaCodeUnits > maxSourceDeltaCodeUnits) {
      throw const BrainException(BrainFailureCode.configuration);
    }
  }
}

sealed class BrainEvent {
  const BrainEvent();
}

final class BrainRouteStarted extends BrainEvent {
  const BrainRouteStarted({
    required this.source,
    required this.providerId,
    required this.epoch,
    required this.startedAtMicroseconds,
    this.failureObservedAtMicroseconds,
  });

  final BrainSource source;
  final String providerId;
  final int epoch;
  final int startedAtMicroseconds;
  final int? failureObservedAtMicroseconds;

  /// Monotonic time from observing the failure to invoking local.generate.
  /// This is not time to the first local token or to audible output.
  Duration? get fallbackDispatchLatency => failureObservedAtMicroseconds == null
      ? null
      : Duration(
          microseconds: startedAtMicroseconds - failureObservedAtMicroseconds!,
        );
}

final class BrainTextDelta extends BrainEvent {
  const BrainTextDelta({required this.epoch, required this.text});
  final int epoch;
  final String text;
}

final class BrainFallback extends BrainEvent {
  const BrainFallback({
    required this.reason,
    required this.providerId,
    required this.fromEpoch,
    required this.toEpoch,
    required this.observedAtMicroseconds,
  });

  final BrainFailureCode reason;
  final String providerId;
  final int fromEpoch;
  final int toEpoch;
  final int observedAtMicroseconds;
}

final class BrainCompleted extends BrainEvent {
  const BrainCompleted({required this.epoch});
  final int epoch;
}

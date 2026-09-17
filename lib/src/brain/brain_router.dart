import 'dart:async';
import 'dart:collection';

import 'contracts.dart';

/// Owns both providers for its lifetime. The local provider must already be
/// loaded before a voice session is advertised as ready. Passing a cloud
/// adapter does not grant permission to transmit: [allowCloud] is explicit.
///
/// Internally the voice coordinator uses a synchronous listener. It invalidates
/// old audio epochs on [BrainFallback] before this router invokes the local
/// worker. Ordinary paused consumers are supported within bounded budgets.
final class BrainRouter {
  BrainRouter({
    required LocalTextBrain local,
    CloudBrain? cloud,
    this.allowCloud = false,
    this.config = const BrainRouterConfig(),
  }) : _local = local,
       _cloud = cloud {
    config.validate();
    if (!local.isReady) {
      throw const BrainException(BrainFailureCode.localUnavailable);
    }
    if (cloud != null &&
        !RegExp(r'^[a-z][a-z0-9_.-]{0,63}$').hasMatch(cloud.id)) {
      throw const BrainException(BrainFailureCode.configuration);
    }
  }

  final LocalTextBrain _local;
  final CloudBrain? _cloud;
  final bool allowCloud;
  final BrainRouterConfig config;
  final Set<_Cleanup> _cleanups = {};
  _Turn? _active;
  int _nextEpoch = 0;
  int _localCleanups = 0;
  int _cloudCleanups = 0;
  bool _localHealthy = true;
  bool _cloudQuarantined = false;
  bool _disposing = false;
  bool _disposed = false;
  bool _localDisposeAcknowledged = false;
  bool _cloudDisposeAcknowledged = false;
  BrainException? _cleanupFailure;
  Future<void>? _disposeFuture;

  bool get isReady =>
      !_disposed && !_disposing && _localHealthy && _local.isReady;
  bool get isRunning => _active != null || _localCleanups != 0;
  bool get isCloudQuarantined => _cloudQuarantined;
  bool get hasPendingCleanup => _cleanups.isNotEmpty;
  BrainException? get lastCleanupFailure => _cleanupFailure;

  /// Stronger than terminal lifecycle state: both providers acknowledged
  /// disposal and all tracked operations settled. A throwing dispose() does not
  /// promise this. Pending providers retain ownership; no forced native free is
  /// attempted. This can become true after a timed-out provider later drains.
  bool get isFullyDisposed =>
      _disposed &&
      _localDisposeAcknowledged &&
      (_cloud == null || _cloudDisposeAcknowledged) &&
      !hasPendingCleanup;

  /// Returns one single-subscription event stream and reserves the turn now.
  /// Inference begins on listen. The default stays local on every invocation.
  /// No network call occurs unless both flags permit cloud use.
  Stream<BrainEvent> generate(String prompt, {bool preferCloud = false}) {
    if (_disposed || _disposing) {
      throw const BrainException(BrainFailureCode.disposed);
    }
    if (!isReady) {
      throw const BrainException(BrainFailureCode.localUnavailable);
    }
    if (isRunning) throw const BrainException(BrainFailureCode.busy);
    if (prompt.trim().isEmpty || prompt.length > config.maxPromptCodeUnits) {
      throw const BrainException(BrainFailureCode.invalidPrompt);
    }
    final turn = _Turn(prompt: prompt, epoch: ++_nextEpoch);
    _active = turn;
    turn.output = StreamController<BrainEvent>(
      sync: true,
      onListen: () => scheduleMicrotask(() {
        if (_isCurrent(turn)) {
          unawaited(_start(turn, preferCloud: preferCloud));
        }
      }),
      onPause: () => _pause(turn),
      onResume: () => _resume(turn),
      onCancel: () async {
        if (!turn.outputClosed) _abort(turn);
        // Stream subscription cancellation must not wait for remote HTTP abort.
        // The owner explicitly calls cancel()/dispose() to drain providers.
      },
    );
    return turn.output.stream;
  }

  bool _isCurrent(_Turn turn, [int? epoch]) =>
      identical(_active, turn) &&
      !turn.producerEnded &&
      !turn.cancelled &&
      !_disposing &&
      !_disposed &&
      (epoch == null || epoch == turn.epoch);

  Future<void> _start(_Turn turn, {required bool preferCloud}) async {
    final cloud = _cloud;
    if (!preferCloud ||
        !allowCloud ||
        cloud == null ||
        _cloudQuarantined ||
        _cloudCleanups != 0) {
      _startLocal(turn);
      return;
    }
    turn.source = BrainSource.cloud;
    final epoch = turn.epoch;
    try {
      // Keep the ORIGINAL future so a timed-out credential refresh cannot be
      // mistaken for completed work and raced by a later cloud turn.
      final validation = Future<CloudReadiness>.sync(cloud.validateCredentials);
      turn.validation = validation;
      final readiness = await validation.timeout(config.credentialTimeout);
      turn.validation = null;
      if (!_isCurrent(turn, epoch)) return;
      if (!readiness.isReady) {
        _cloudFailed(turn, epoch, BrainException(readiness.failure!));
        return;
      }
      _startCloud(turn, cloud);
    } on TimeoutException {
      if (_isCurrent(turn, epoch)) {
        _cloudFailed(
          turn,
          epoch,
          const BrainException(BrainFailureCode.timeout),
        );
      }
    } catch (error) {
      turn.validation = null;
      if (_isCurrent(turn, epoch)) _cloudFailed(turn, epoch, _safeError(error));
    }
  }

  void _startCloud(_Turn turn, CloudBrain cloud) {
    final epoch = turn.epoch;
    // Credential refresh may outlive a resident worker failure. Do not start a
    // cloud turn unless the required fallback owner is still available now.
    if (!_localHealthy || !_local.isReady || _localCleanups != 0) {
      _fail(turn, const BrainException(BrainFailureCode.localUnavailable));
      return;
    }
    try {
      final started = turn.clock.elapsedMicroseconds;
      final stream = cloud.generate(turn.prompt);
      if (!_isCurrent(turn, epoch)) return;
      _emit(
        turn,
        BrainRouteStarted(
          source: BrainSource.cloud,
          providerId: cloud.id,
          epoch: epoch,
          startedAtMicroseconds: started,
        ),
      );
      if (!_isCurrent(turn, epoch)) return;
      turn.idleTimer = Timer(config.firstTokenTimeout, () {
        _cloudFailed(
          turn,
          epoch,
          const BrainException(BrainFailureCode.timeout),
        );
      });
      turn.totalTimer = Timer(config.cloudTurnTimeout, () {
        _cloudFailed(
          turn,
          epoch,
          const BrainException(BrainFailureCode.timeout),
        );
      });
      _listen(turn, stream, epoch);
    } catch (error) {
      _cloudFailed(turn, epoch, _safeError(error));
    }
  }

  void _startLocal(_Turn turn, {int? failureObservedAtMicroseconds}) {
    if (!_isCurrent(turn)) return;
    if (!_localHealthy || !_local.isReady || _localCleanups != 0) {
      _fail(turn, const BrainException(BrainFailureCode.localUnavailable));
      return;
    }
    turn.source = BrainSource.local;
    final epoch = turn.epoch;
    try {
      // This checkpoint occurs AFTER synchronous fallback listeners invalidate
      // old audio, immediately before dispatching the preloaded local worker.
      final started = turn.clock.elapsedMicroseconds;
      final stream = _local.generate(turn.prompt);
      if (!_isCurrent(turn, epoch)) return;
      _emit(
        turn,
        BrainRouteStarted(
          source: BrainSource.local,
          providerId: 'local',
          epoch: epoch,
          startedAtMicroseconds: started,
          failureObservedAtMicroseconds: failureObservedAtMicroseconds,
        ),
      );
      if (_isCurrent(turn, epoch)) _listen(turn, stream, epoch);
    } catch (error) {
      if (_isCurrent(turn, epoch)) _fail(turn, _safeError(error));
    }
  }

  void _listen(_Turn turn, Stream<String> stream, int epoch) {
    // A normal Stream obeys onListen's asynchronous event-delivery contract.
    // The post-listen fence also covers custom sources that deliver immediately.
    final source = turn.source;
    final subscription = stream.listen(
      (text) => _acceptText(turn, epoch, text),
      onError: (Object error, StackTrace _) {
        if (!_isCurrent(turn, epoch)) return;
        if (turn.source == BrainSource.cloud) {
          _cloudFailed(turn, epoch, _safeError(error));
        } else {
          _fail(turn, _safeError(error));
        }
      },
      onDone: () {
        if (!_isCurrent(turn, epoch)) return;
        if (!turn.hasNonWhitespaceText) {
          if (turn.source == BrainSource.cloud) {
            _cloudFailed(
              turn,
              epoch,
              const BrainException(BrainFailureCode.protocol),
            );
          } else {
            _fail(turn, const BrainException(BrainFailureCode.protocol));
          }
          return;
        }
        turn.subscription = null;
        turn.producerEnded = true;
        turn.stopInferenceTimers();
        _emit(turn, BrainCompleted(epoch: epoch));
        turn.finishRequested = true;
        _finishOutput(turn);
      },
      cancelOnError: false,
    );
    if (_isCurrent(turn, epoch)) {
      turn.subscription = subscription;
    } else {
      _trackCleanup(source, subscription.cancel);
    }
  }

  void _acceptText(_Turn turn, int epoch, String text) {
    if (!_isCurrent(turn, epoch) || text.isEmpty) return;
    if (text.length > config.maxSourceDeltaCodeUnits ||
        turn.responseCodeUnits + text.length > config.maxResponseCodeUnits) {
      _fail(turn, const BrainException(BrainFailureCode.resourceLimit));
      return;
    }
    turn.responseCodeUnits += text.length;
    turn.hasNonWhitespaceText |= text.trim().isNotEmpty;
    if (turn.source == BrainSource.cloud) {
      turn.idleTimer?.cancel();
      turn.idleTimer = Timer(config.inactivityTimeout, () {
        _cloudFailed(
          turn,
          epoch,
          const BrainException(BrainFailureCode.timeout),
        );
      });
    }
    for (final delta in _split(text, config.maxOutputDeltaCodeUnits)) {
      if (!_isCurrent(turn, epoch)) return;
      _emit(turn, BrainTextDelta(epoch: epoch, text: delta));
    }
  }

  void _cloudFailed(_Turn turn, int epoch, BrainException failure) {
    if (!_isCurrent(turn, epoch) || turn.source != BrainSource.cloud) return;
    if (!failure.code.permitsLocalFallback || turn.fallbackUsed) {
      _fail(turn, failure);
      return;
    }
    final observed = turn.clock.elapsedMicroseconds;
    turn.fallbackUsed = true;
    turn.stopInferenceTimers();
    turn.epoch = ++_nextEpoch;
    turn.responseCodeUnits = 0;
    turn.hasNonWhitespaceText = false;
    // Fence first, then begin best-effort remote cancellation without awaiting.
    _cancelProvider(turn, BrainSource.cloud);
    turn.source = BrainSource.local;
    // Uncommitted paused-consumer text belongs to the old route and is removed.
    turn.pending.removeWhere(
      (event) => event is BrainTextDelta && event.epoch == epoch,
    );
    turn.pendingCodeUnits = turn.pending.fold<int>(
      0,
      (sum, event) => sum + (event is BrainTextDelta ? event.text.length : 0),
    );
    _emit(
      turn,
      BrainFallback(
        reason: failure.code,
        providerId: _cloud!.id,
        fromEpoch: epoch,
        toEpoch: turn.epoch,
        observedAtMicroseconds: observed,
      ),
    );
    // A synchronous fallback listener is permitted to cancel the turn.
    if (_isCurrent(turn)) {
      _startLocal(turn, failureObservedAtMicroseconds: observed);
    }
  }

  void _emit(_Turn turn, BrainEvent event) {
    if (turn.outputClosed || turn.cancelled) return;
    if (!turn.outputPaused) {
      turn.output.add(event);
      return;
    }
    final units = event is BrainTextDelta ? event.text.length : 0;
    if (turn.pending.length >= config.maxPendingEvents ||
        turn.pendingCodeUnits + units > config.maxPendingCodeUnits) {
      _fail(turn, const BrainException(BrainFailureCode.consumerTooSlow));
      return;
    }
    turn.pending.add(event);
    turn.pendingCodeUnits += units;
  }

  void _pause(_Turn turn) {
    if (turn.outputClosed || turn.cancelled) return;
    turn.outputPaused = true;
    turn.consumerTimer?.cancel();
    turn.consumerTimer = Timer(config.maxConsumerPause, () {
      if (!turn.outputClosed && !turn.cancelled && turn.outputPaused) {
        _fail(turn, const BrainException(BrainFailureCode.consumerTooSlow));
      }
    });
  }

  void _resume(_Turn turn) {
    if (turn.outputClosed || turn.cancelled) return;
    turn.outputPaused = false;
    turn.consumerTimer?.cancel();
    while (turn.pending.isNotEmpty && !turn.outputPaused && !turn.cancelled) {
      final event = turn.pending.removeFirst();
      if (event is BrainTextDelta) turn.pendingCodeUnits -= event.text.length;
      turn.output.add(event);
    }
    if (!turn.outputPaused && !turn.cancelled) {
      final error = turn.terminalError;
      turn.terminalError = null;
      if (error != null) turn.output.addError(error, StackTrace.empty);
      _finishOutput(turn);
    }
  }

  void _fail(_Turn turn, BrainException failure) {
    if (turn.cancelled || turn.outputClosed || turn.terminalError != null) {
      return;
    }
    turn.producerEnded = true;
    turn.stopInferenceTimers();
    turn.pending.clear();
    turn.pendingCodeUnits = 0;
    _cancelProvider(turn, turn.source);
    turn.finishRequested = true;
    if (turn.outputPaused) {
      // At most one safe error is retained, even if the subscriber never resumes.
      turn.terminalError = failure;
      turn.consumerTimer?.cancel();
      if (identical(_active, turn)) _active = null;
    } else {
      turn.output.addError(failure, StackTrace.empty);
      _finishOutput(turn);
    }
  }

  void _finishOutput(_Turn turn, {bool force = false}) {
    if (turn.outputClosed || !turn.finishRequested) return;
    if (!force &&
        (turn.outputPaused ||
            turn.pending.isNotEmpty ||
            turn.terminalError != null)) {
      return;
    }
    turn.outputClosed = true;
    turn.consumerTimer?.cancel();
    if (identical(_active, turn)) _active = null;
    // Never await close: a paused/abandoned subscriber cannot block disposal.
    // Closing a synchronous controller inside its own listener is reentrant.
    // Fence now and deliver done in a microtask after that listener returns.
    scheduleMicrotask(() => unawaited(turn.output.close()));
  }

  void _abort(_Turn turn) {
    if (turn.cancelled || turn.outputClosed) return;
    turn.cancelled = true;
    turn.producerEnded = true;
    turn.stopInferenceTimers();
    turn.consumerTimer?.cancel();
    turn.pending.clear();
    turn.pendingCodeUnits = 0;
    turn.terminalError = null;
    _cancelProvider(turn, turn.source);
    turn.finishRequested = true;
    _finishOutput(turn, force: true);
  }

  void _cancelProvider(_Turn turn, BrainSource source) {
    if (source == BrainSource.cloud) {
      if (turn.cloudCleanupStarted) return;
      turn.cloudCleanupStarted = true;
    } else {
      if (turn.localCleanupStarted) return;
      turn.localCleanupStarted = true;
    }
    final subscription = turn.subscription;
    turn.subscription = null;
    final validation = source == BrainSource.cloud ? turn.validation : null;
    turn.validation = null;
    _trackCleanup(source, () async {
      await Future.wait<void>([
        if (subscription != null) Future<void>.sync(subscription.cancel),
        if (source == BrainSource.local)
          Future<void>.sync(_local.cancel)
        else if (_cloud != null)
          Future<void>.sync(_cloud.cancel),
        if (validation != null)
          validation.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      ]);
    });
  }

  _Cleanup _trackCleanup(BrainSource source, Future<void> Function() action) {
    final cleanup = _Cleanup(source);
    _cleanups.add(cleanup);
    if (source == BrainSource.local) {
      _localCleanups++;
    } else {
      _cloudCleanups++;
    }
    // Even a provider's synchronous cancellation setup runs after fallback
    // dispatch. Epoch fencing, not remote abort latency, stops stale output.
    cleanup.future = Future<void>.microtask(action).then<void>(
      (_) => _cleanupSettled(cleanup),
      onError: (Object _, StackTrace _) {
        cleanup.failure = const BrainException(BrainFailureCode.cleanupFailed);
        _cleanupFailure ??= cleanup.failure;
        if (source == BrainSource.local) {
          _localHealthy = false;
        } else {
          _cloudQuarantined = true;
        }
        _cleanupSettled(cleanup);
      },
    );
    return cleanup;
  }

  void _cleanupSettled(_Cleanup cleanup) {
    _cleanups.remove(cleanup);
    if (cleanup.source == BrainSource.local) {
      _localCleanups--;
    } else {
      _cloudCleanups--;
    }
  }

  /// Fences the active turn immediately and asynchronously drains provider work.
  /// A cloud cleanup timeout quarantines only that cloud provider. Local cleanup
  /// timeout makes the router unusable until it is disposed and reconstructed.
  Future<void> cancel() async {
    if (_disposed) return;
    final turn = _active;
    if (turn != null) _abort(turn);
    await _drainCleanups();
  }

  Future<void> _drainCleanups() async {
    final pending = _cleanups.toList(growable: false);
    if (pending.isEmpty) return;
    try {
      await Future.wait(pending.map((entry) => entry.future))
          .timeout(config.cleanupTimeout);
    } on TimeoutException {
      for (final cleanup in pending.where(_cleanups.contains)) {
        if (cleanup.source == BrainSource.local) {
          _localHealthy = false;
        } else {
          _cloudQuarantined = true;
        }
      }
      _cleanupFailure ??= const BrainException(BrainFailureCode.cleanupTimeout);
      throw const BrainException(BrainFailureCode.cleanupTimeout);
    }
    for (final cleanup in pending) {
      if (cleanup.failure != null) throw cleanup.failure!;
    }
  }

  /// Disables reuse immediately and drains owned work. Successful completion is
  /// proof of acknowledged closure. On cleanup failure/timeout the router stays
  /// terminal, retains pending futures and throws; inspect [isFullyDisposed]
  /// instead of treating terminal state as evidence of released native memory.
  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    if (_disposed) return;
    _disposing = true;
    final turn = _active;
    if (turn != null) _abort(turn);
    BrainException? failure;
    try {
      await _drainCleanups();
    } on BrainException catch (error) {
      failure = error;
    }
    // Provider disposal is required to join native workers before releasing
    // model ownership. A timeout is surfaced, never described as successful free.
    _trackCleanup(BrainSource.local, () async {
      await _local.dispose();
      _localDisposeAcknowledged = true;
    });
    if (_cloud != null) {
      _trackCleanup(BrainSource.cloud, () async {
        await _cloud.dispose();
        _cloudDisposeAcknowledged = true;
      });
    }
    try {
      await _drainCleanups();
    } on BrainException catch (error) {
      failure ??= error;
    } finally {
      _disposed = true;
      _disposing = false;
    }
    if (failure != null) throw failure;
  }

  BrainException _safeError(Object error) => error is BrainException
      ? BrainException(error.code)
      : const BrainException(BrainFailureCode.internal);

  static Iterable<String> _split(String text, int limit) sync* {
    var start = 0;
    while (start < text.length) {
      var end = start + limit;
      if (end >= text.length) {
        yield text.substring(start);
        return;
      }
      // Never introduce an invalid UTF-16 boundary inside a surrogate pair.
      final previous = text.codeUnitAt(end - 1);
      final next = text.codeUnitAt(end);
      if (previous >= 0xD800 &&
          previous <= 0xDBFF &&
          next >= 0xDC00 &&
          next <= 0xDFFF) {
        end--;
      }
      yield text.substring(start, end);
      start = end;
    }
  }
}

final class _Turn {
  _Turn({required this.prompt, required this.epoch});
  final String prompt;
  final Stopwatch clock = Stopwatch()..start();
  final Queue<BrainEvent> pending = Queue();
  // Closed by BrainRouter._finishOutput on every terminal path.
  // ignore: close_sinks
  late StreamController<BrainEvent> output;
  StreamSubscription<String>? subscription;
  Future<CloudReadiness>? validation;
  Timer? idleTimer;
  Timer? totalTimer;
  Timer? consumerTimer;
  BrainSource source = BrainSource.local;
  BrainException? terminalError;
  int epoch;
  int responseCodeUnits = 0;
  int pendingCodeUnits = 0;
  bool fallbackUsed = false;
  bool producerEnded = false;
  bool outputPaused = false;
  bool outputClosed = false;
  bool finishRequested = false;
  bool cancelled = false;
  bool cloudCleanupStarted = false;
  bool localCleanupStarted = false;
  bool hasNonWhitespaceText = false;

  void stopInferenceTimers() {
    idleTimer?.cancel();
    totalTimer?.cancel();
    idleTimer = null;
    totalTimer = null;
  }
}

final class _Cleanup {
  _Cleanup(this.source);
  final BrainSource source;
  late Future<void> future;
  BrainException? failure;
}

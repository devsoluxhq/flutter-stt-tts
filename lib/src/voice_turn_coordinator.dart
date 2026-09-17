import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import '../brain.dart';
import 'sentence_segmenter.dart';
import 'voice_contracts.dart';

export 'sentence_segmenter.dart';
export 'voice_contracts.dart';

/// Owns the supplied speech engine and router, but never closes the host's
/// device/capture session. Construct, observe stateChanges, then initialize.
/// An inference, device or cleanup failure enters failed; dispose and initialize
/// a fresh instance to recover. Refusals and invalid prompts return to ready
/// after cleanup. Local/audio handles survive every successful fallback.
final class VoiceTurnCoordinator {
  VoiceTurnCoordinator({
    required this._speech,
    required this._router,
    required this._playback,
    this.config = const VoiceCoordinatorConfig(),
  });

  final VoiceCoordinatorConfig config;
  final SpeechEngine _speech;
  final BrainRouter _router;
  final PcmPlayback _playback;
  final StreamController<VoiceLifecycleState> _states =
      StreamController<VoiceLifecycleState>.broadcast();
  VoiceLifecycleState _state = VoiceLifecycleState.initializing;
  _Operation? _active;
  int _nextTurn = 0;
  Future<void>? _initialization;
  Future<void>? _cancelFuture;
  Future<void>? _disposeFuture;
  bool _speechDisposed = false;
  Future<void> _flushTail = Future<void>.value();

  VoiceLifecycleState get state => _state;
  Stream<VoiceLifecycleState> get stateChanges => _states.stream;
  int get ttsSampleRate => _speech.ttsSampleRate;

  /// `disposed` rejects reuse even if disposal reported a cleanup failure.
  /// Only this getter confirms that both provider and speech owners closed.
  bool get cleanupComplete =>
      _state == VoiceLifecycleState.disposed &&
      _speechDisposed &&
      _router.isFullyDisposed;

  /// The facade opens all native workers BEFORE calling this method. A cloud
  /// provider cannot make an unloaded or failed local worker appear ready.
  Future<void> initialize() => _initialization ??= Future<void>.sync(() {
    if (_state != VoiceLifecycleState.initializing) {
      throw const VoiceBrainException(
        VoiceErrorCode.initialization,
        'Initialization is no longer available.',
      );
    }
    try {
      config.validate();
      if (!_router.isReady ||
          _speech.ttsSampleRate <= 0 ||
          _speech.maxAudioSamples < 1) {
        throw const VoiceBrainException(
          VoiceErrorCode.initialization,
          'The local language model and both speech workers must be ready.',
        );
      }
      _setState(VoiceLifecycleState.ready);
    } catch (_) {
      _setState(VoiceLifecycleState.failed);
      rethrow;
    }
  });

  Future<String> transcribe(Float32List pcmData) {
    _validatePcm(pcmData);
    final input = Float32List.fromList(pcmData);
    return _exclusive(
      VoiceErrorCode.transcription,
      () => _speech.transcribe(input),
    );
  }

  Future<Float32List> synthesize(String text) {
    if (text.trim().isEmpty || text.contains('\u0000')) {
      throw const VoiceBrainException(
        VoiceErrorCode.invalidInput,
        'Synthesis text must be nonblank and must not contain NUL.',
      );
    }
    return _exclusive(VoiceErrorCode.synthesis, () => _speech.synthesize(text));
  }

  Future<T> _exclusive<T>(
    VoiceErrorCode stage,
    Future<T> Function() action,
  ) async {
    final operation = _begin();
    Object? failure;
    try {
      final result = await action();
      _check(operation);
      return result;
    } on _TurnCancelled {
      throw const VoiceBrainException(
        VoiceErrorCode.cancelled,
        'The operation was cancelled.',
      );
    } catch (error, stack) {
      failure = error;
      operation.recordFailure(error, stack);
      if (operation.cancelled) {
        throw const VoiceBrainException(
          VoiceErrorCode.cancelled,
          'The operation was cancelled.',
        );
      }
      Error.throwWithStackTrace(_asVoiceError(stage, error), stack);
    } finally {
      _finish(operation, failure: failure);
    }
  }

  /// Compatibility text-delta API: always local. A String stream cannot convey
  /// replacement of a partial cloud answer; hybrid UI uses respond's typed
  /// AnswerResetEvent. Pausing cancels the owned operation to bound buffering.
  Stream<String> generate(String prompt) {
    _requireIdle();
    _Operation? owned;
    late StreamController<String> output;
    Future<void> cancelOwned() => identical(_active, owned) && owned != null
        ? cancel()
        : Future<void>.value();
    output = StreamController<String>(
      onListen: () {
        try {
          owned = _begin();
        } catch (error, stack) {
          output.addError(error, stack);
          unawaited(output.close());
          return;
        }
        final operation = owned!;
        unawaited(() async {
          Object? failure;
          StackTrace? failureStack;
          final terminal = Completer<void>();
          StreamSubscription<BrainEvent>? subscription;
          operation.abort = (_) {
            if (!terminal.isCompleted) terminal.complete();
          };
          try {
            subscription = _router
                .generate(prompt)
                .listen(
                  (event) {
                    if (operation.cancelled) return;
                    if (event is BrainTextDelta) output.add(event.text);
                  },
                  onError: (Object error, StackTrace stack) {
                    failure = error;
                    failureStack = stack;
                  },
                  onDone: () {
                    if (!terminal.isCompleted) terminal.complete();
                  },
                );
            await terminal.future;
          } catch (error, stack) {
            failure = error;
            failureStack = stack;
          } finally {
            try {
              await subscription?.cancel();
            } catch (error, stack) {
              failure = _asVoiceError(VoiceErrorCode.cleanup, error);
              failureStack = stack;
            }
            if (failure != null && !operation.cancelled) {
              try {
                await _cancelRouter(operation);
              } catch (error, stack) {
                failure = _asVoiceError(VoiceErrorCode.cleanup, error);
                failureStack = stack;
              }
            }
            if (failure != null && !operation.cancelled) {
              output.addError(
                _asVoiceError(VoiceErrorCode.generation, failure!),
                failureStack,
              );
            }
            operation.recordFailure(failure, failureStack);
            _finish(operation, failure: failure);
            // A paused subscriber cannot hold native ownership open.
            unawaited(output.close());
          }
        }());
      },
      onPause: () => unawaited(cancelOwned().catchError((Object _) {})),
      onCancel: cancelOwned,
    );
    return output.stream;
  }

  /// Accept one complete 16 kHz mono utterance. Cloud inference additionally
  /// requires the router's allowCloud opt-in and this turn's preferCloud flag.
  /// STT/TTS and captured raw audio remain local; only transcript text routes.
  Stream<VoiceEvent> respond(Float32List pcmData, {bool preferCloud = false}) {
    _requireIdle();
    _validatePcm(pcmData);
    final input = Float32List.fromList(pcmData);
    _Operation? owned;
    late StreamController<VoiceEvent> output;
    Future<void> cancelOwned() => identical(_active, owned) && owned != null
        ? cancel()
        : Future<void>.value();
    output = StreamController<VoiceEvent>(
      onListen: () {
        try {
          owned = _begin();
        } catch (error, stack) {
          output.addError(error, stack);
          unawaited(output.close());
          return;
        }
        final operation = owned!;
        unawaited(() async {
          Object? failure;
          var stage = VoiceErrorCode.transcription;
          try {
            final transcript = (await _speech.transcribe(input)).trim();
            _check(operation);
            output.add(TranscriptEvent(operation.id, transcript));
            if (transcript.isNotEmpty) {
              stage = VoiceErrorCode.generation;
              final pipeline = _VoicePipeline(this, operation, output);
              operation.abort = pipeline.abort;
              await pipeline.run(transcript, preferCloud: preferCloud);
              _check(operation);
            }
            output.add(TurnCompletedEvent(operation.id));
          } on _TurnCancelled {
            output.add(TurnCompletedEvent(operation.id, cancelled: true));
          } catch (error, stack) {
            failure = error;
            operation.recordFailure(error, stack);
            if (operation.cancelled) {
              output.add(TurnCompletedEvent(operation.id, cancelled: true));
            } else {
              output.addError(_asVoiceError(stage, error), stack);
            }
          } finally {
            _finish(operation, failure: failure);
            unawaited(output.close());
          }
        }());
      },
      onPause: () => unawaited(cancelOwned().catchError((Object _) {})),
      onCancel: cancelOwned,
    );
    return output.stream;
  }

  /// Fences output and requests audible silence immediately. Completion also
  /// waits for the current FFI call to return; it never kills an owner isolate.
  Future<void> cancel() {
    if (_cancelFuture != null) return _cancelFuture!;
    final operation = _active;
    if (operation == null) return Future<void>.value();
    final done = Completer<void>();
    _cancelFuture = done.future;
    if (_state != VoiceLifecycleState.disposing) {
      _setState(VoiceLifecycleState.cancelling);
    }
    operation.cancelled = true;
    operation.abort?.call(const _TurnCancelled());
    final flush = _requestFlush();
    final routerCancellation = _cancelRouter(operation);
    unawaited(() async {
      Object? failure;
      StackTrace? failureStack;
      try {
        await Future.wait<void>([flush, routerCancellation]);
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
      }
      await operation.done.future;
      // Cancellation suppresses obsolete output, never evidence that an ASR,
      // TTS, language or playback owner failed while its work was draining.
      // Reuse is unsafe even when stop()/router.cancel() themselves succeeded.
      failure ??= operation.healthFailure;
      failureStack ??= operation.healthFailureStack;
      _cancelFuture = null;
      if (_state != VoiceLifecycleState.disposing &&
          _state != VoiceLifecycleState.disposed) {
        _setState(
          failure == null
              ? VoiceLifecycleState.ready
              : VoiceLifecycleState.failed,
        );
      }
      if (failure == null) {
        done.complete();
      } else {
        done.completeError(
          _asVoiceError(VoiceErrorCode.cleanup, failure),
          failureStack,
        );
      }
    }());
    return done.future;
  }

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    _setState(VoiceLifecycleState.disposing);
    Object? failure;
    StackTrace? failureStack;
    Future<void> attempt(Future<void> Function() action) async {
      try {
        await action();
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }

    await attempt(cancel);
    await attempt(_requestFlush);
    await attempt(_router.dispose);
    await attempt(() async {
      await _speech.dispose();
      _speechDisposed = true;
    });
    _setState(VoiceLifecycleState.disposed);
    unawaited(_states.close());
    if (failure != null) {
      Error.throwWithStackTrace(
        _asVoiceError(VoiceErrorCode.cleanup, failure!),
        failureStack!,
      );
    }
  }

  /// Install the gate synchronously; invoke the host asynchronously. Fallback
  /// local dispatch cannot wait for an old play call, stop ack, or TTS result.
  Future<void> _requestFlush() {
    final previous = _flushTail;
    final next = () async {
      try {
        await previous;
      } catch (_) {
        /* A later stop can still silence. */
      }
      await _playback.stop();
    }();
    next.ignore();
    _flushTail = next;
    return next;
  }

  Future<void> _cancelRouter(_Operation operation) =>
      operation.routerCancellation ??= Future<void>.sync(_router.cancel)
        ..ignore();

  _Operation _begin() {
    _requireIdle();
    final operation = _Operation(++_nextTurn);
    _active = operation;
    _setState(VoiceLifecycleState.running);
    return operation;
  }

  void _finish(_Operation operation, {Object? failure}) {
    operation.recordFailure(failure);
    operation.abort = null;
    if (identical(_active, operation)) _active = null;
    if (_state != VoiceLifecycleState.disposing &&
        _state != VoiceLifecycleState.disposed &&
        _cancelFuture == null) {
      _setState(
        _requiresReinitialization(operation.healthFailure ?? failure)
            ? VoiceLifecycleState.failed
            : VoiceLifecycleState.ready,
      );
    }
    if (!operation.done.isCompleted) operation.done.complete();
  }

  void _check(_Operation operation) {
    if (operation.cancelled ||
        !identical(_active, operation) ||
        _state == VoiceLifecycleState.disposing ||
        _state == VoiceLifecycleState.disposed) {
      throw const _TurnCancelled();
    }
  }

  void _requireIdle() {
    if (_state == VoiceLifecycleState.disposed ||
        _state == VoiceLifecycleState.disposing) {
      throw const VoiceBrainException(
        VoiceErrorCode.disposed,
        'The coordinator is closed.',
      );
    }
    if (_state == VoiceLifecycleState.failed) {
      throw const VoiceBrainException(
        VoiceErrorCode.failed,
        'Dispose this failed coordinator and initialize a fresh instance.',
      );
    }
    if (_state != VoiceLifecycleState.ready ||
        _active != null ||
        _cancelFuture != null) {
      throw const VoiceBrainException(
        VoiceErrorCode.busy,
        'The coordinator is initializing or another operation is active.',
      );
    }
  }

  void _validatePcm(Float32List samples) {
    if (samples.isEmpty || samples.length > _speech.maxAudioSamples) {
      throw const VoiceBrainException(
        VoiceErrorCode.invalidInput,
        'Require a nonempty 16 kHz mono utterance within the sample budget.',
      );
    }
    // Native owner validates finite [-1, 1] values off the root isolate.
  }

  void _setState(VoiceLifecycleState value) {
    if (_state == value) return;
    final allowed = switch (_state) {
      VoiceLifecycleState.initializing => {
        VoiceLifecycleState.ready,
        VoiceLifecycleState.failed,
        VoiceLifecycleState.disposing,
      },
      VoiceLifecycleState.ready => {
        VoiceLifecycleState.running,
        VoiceLifecycleState.disposing,
      },
      VoiceLifecycleState.running => {
        VoiceLifecycleState.ready,
        VoiceLifecycleState.cancelling,
        VoiceLifecycleState.failed,
        VoiceLifecycleState.disposing,
      },
      VoiceLifecycleState.cancelling => {
        VoiceLifecycleState.ready,
        VoiceLifecycleState.failed,
        VoiceLifecycleState.disposing,
      },
      VoiceLifecycleState.failed => {VoiceLifecycleState.disposing},
      VoiceLifecycleState.disposing => {VoiceLifecycleState.disposed},
      VoiceLifecycleState.disposed => <VoiceLifecycleState>{},
    };
    if (!allowed.contains(value)) {
      throw StateError('Invalid voice lifecycle transition: $_state -> $value');
    }
    _state = value;
    if (!_states.isClosed) _states.add(value);
  }
}

final class _Operation {
  _Operation(this.id);
  final int id;
  final Completer<void> done = Completer<void>();
  bool cancelled = false;
  void Function(Object)? abort;
  Future<void>? routerCancellation;
  Object? healthFailure;
  StackTrace? healthFailureStack;

  void recordFailure(Object? error, [StackTrace? stack]) {
    if (healthFailure != null || !_requiresReinitialization(error)) return;
    healthFailure = error;
    healthFailureStack = stack ?? StackTrace.current;
  }
}

final class _TextSegment {
  const _TextSegment(this.epoch, this.text);
  final int epoch;
  final String text;
}

final class _VoicePipeline {
  _VoicePipeline(this.owner, this.operation, this.events)
    : sentences = _BoundedQueue<_TextSegment>(
        owner.config.maxPendingSegments,
        maxWeight: owner.config.maxPendingTextCodeUnits,
        weight: (segment) => segment.text.length,
      ),
      pcm = _BoundedQueue<PcmChunk>(owner.config.queuedPlaybackChunks);

  final VoiceTurnCoordinator owner;
  final _Operation operation;
  final StreamController<VoiceEvent> events;
  final _BoundedQueue<_TextSegment> sentences;
  final _BoundedQueue<PcmChunk> pcm;
  final Completer<void> _brainDone = Completer<void>();
  SentenceBuffer? _buffer;
  StreamSubscription<BrainEvent>? _subscription;
  Future<void>? _replacementFlush;
  int _epoch = -1;
  int _sequence = 0;
  bool _completed = false;
  Object? _failure;
  StackTrace? _failureStack;

  bool _current(int epoch) =>
      !operation.cancelled &&
      _failure == null &&
      epoch == _epoch &&
      identical(owner._active, operation);

  Future<void> run(String prompt, {required bool preferCloud}) async {
    // Install consumers before subscribing. Neither pauses the route stream.
    final synthesis = _synthesize();
    final playback = _play();
    try {
      _subscription = owner._router
          .generate(prompt, preferCloud: preferCloud)
          .listen(
            _accept,
            onError: (Object error, StackTrace stack) =>
                _fail(VoiceErrorCode.generation, error, stack),
            onDone: () {
              if (!_completed && _failure == null && !operation.cancelled) {
                _fail(
                  VoiceErrorCode.generation,
                  const BrainException(BrainFailureCode.protocol),
                  StackTrace.current,
                );
              }
              if (!_brainDone.isCompleted) _brainDone.complete();
            },
          );
    } catch (error, stack) {
      _fail(VoiceErrorCode.generation, error, stack);
    }
    await Future.wait<void>([synthesis, playback, _brainDone.future]);
    // A punctuation-only replacement may queue no PCM. Completion must still
    // acknowledge the stop installed during fallback: no playback consumer
    // exists in that case to await the gate on the coordinator's behalf.
    try {
      await _replacementFlush;
    } catch (error, stack) {
      operation.recordFailure(
        _asVoiceError(VoiceErrorCode.playback, error),
        stack,
      );
      _fail(VoiceErrorCode.playback, error, stack);
    }
    _buffer?.dispose();
    try {
      await _subscription?.cancel();
    } catch (error, stack) {
      _failure = _asVoiceError(VoiceErrorCode.cleanup, error);
      _failureStack = stack;
      operation.recordFailure(_failure, stack);
    }
    if (operation.cancelled) throw const _TurnCancelled();
    if (_failure != null) {
      // Turn failure cleanup is explicit. Fallback never enters this branch.
      try {
        await owner._requestFlush();
      } catch (error, stack) {
        _failure = _asVoiceError(VoiceErrorCode.cleanup, error);
        _failureStack = stack;
      }
      try {
        await owner._cancelRouter(operation);
      } catch (error, stack) {
        _failure = _asVoiceError(VoiceErrorCode.cleanup, error);
        _failureStack = stack;
      }
      Error.throwWithStackTrace(_failure!, _failureStack!);
    }
  }

  void _accept(BrainEvent event) {
    if (operation.cancelled || _failure != null) return;
    try {
      switch (event) {
        case BrainRouteStarted():
          _epoch = event.epoch;
          _buffer ??= _newBuffer();
          events.add(BrainRouteEvent(operation.id, event));
        case BrainTextDelta():
          if (!_current(event.epoch)) return;
          events.add(
            TextDeltaEvent(
              operation.id,
              event.text,
              responseEpoch: event.epoch,
            ),
          );
          _buffer!.add(event.text);
        case BrainFallback():
          // No await here: fence first, release queued buffers, install a stop
          // gate, and return so the router can immediately dispatch locally.
          _epoch = event.toEpoch;
          _buffer?.dispose();
          _buffer = _newBuffer();
          sentences.clear();
          pcm.clear();
          final flush = owner._requestFlush();
          _replacementFlush = flush;
          unawaited(
            flush.catchError(
              (Object error, StackTrace stack) =>
                  _fail(VoiceErrorCode.playback, error, stack),
            ),
          );
          events.add(AnswerResetEvent(operation.id, event));
        case BrainCompleted():
          if (!_current(event.epoch)) return;
          _completed = true;
          _buffer?.finish();
          sentences.close();
      }
    } catch (error, stack) {
      _fail(VoiceErrorCode.backpressure, error, stack);
    }
  }

  SentenceBuffer _newBuffer() =>
      SentenceSegmenter(
        maxCharacters: owner.config.segmentCharacters,
        maxCodeUnits: owner.config.segmentCodeUnits,
        maxUtf8Bytes: owner.config.segmentUtf8Bytes,
        minimumPartialCharacters: owner.config.minimumPartialCharacters,
        partialDeadline: owner.config.partialDeadline,
      ).createBuffer((text) {
        try {
          if (_current(_epoch)) sentences.offer(_TextSegment(_epoch, text));
        } catch (error, stack) {
          _fail(VoiceErrorCode.backpressure, error, stack);
        }
      });

  Future<void> _synthesize() async {
    try {
      while (true) {
        final segment = await sentences.take();
        if (segment == null) break;
        if (!_current(segment.epoch)) continue;
        // Exactly one native TTS call at a time. Abort/fallback only suppress
        // its result; the next native call waits for ownership to return.
        final samples = await owner._speech.synthesize(segment.text);
        if (!_current(segment.epoch)) continue;
        final rate = owner._speech.ttsSampleRate;
        final frames = math.max(
          1,
          rate *
              owner.config.playbackChunkDuration.inMicroseconds ~/
              Duration.microsecondsPerSecond,
        );
        for (var start = 0; start < samples.length; start += frames) {
          if (!_current(segment.epoch)) break;
          final view = Float32List.sublistView(
            samples,
            start,
            math.min(start + frames, samples.length),
          );
          final chunk = PcmChunk(
            samples: view,
            sampleRate: rate,
            turnId: operation.id,
            sequence: _sequence++,
            responseEpoch: segment.epoch,
          );
          // Queue clearing wakes this producer. Re-check the epoch *inside*
          // add's retry loop so a pre-fallback blocked add cannot reinsert PCM.
          final inserted = await pcm.add(
            chunk,
            isCurrent: () => _current(segment.epoch),
          );
          if (inserted && _current(segment.epoch)) {
            events.add(
              AudioQueuedEvent(
                operation.id,
                chunk.sequence,
                view.length,
                rate,
                responseEpoch: segment.epoch,
              ),
            );
          }
        }
      }
      pcm.close();
    } catch (error, stack) {
      if (error is! _TurnCancelled) {
        operation.recordFailure(
          _asVoiceError(VoiceErrorCode.synthesis, error),
          stack,
        );
      }
      if (_failure == null && !operation.cancelled) {
        _fail(VoiceErrorCode.synthesis, error, stack);
      }
    }
  }

  Future<void> _play() async {
    try {
      while (true) {
        final chunk = await pcm.take();
        if (chunk == null) return;
        if (!_current(chunk.responseEpoch)) continue;
        await owner._flushTail;
        if (!_current(chunk.responseEpoch)) continue;
        await owner._playback.play(chunk);
      }
    } catch (error, stack) {
      if (error is! _TurnCancelled) {
        operation.recordFailure(
          _asVoiceError(VoiceErrorCode.playback, error),
          stack,
        );
      }
      if (_failure == null && !operation.cancelled) {
        _fail(VoiceErrorCode.playback, error, stack);
      }
    }
  }

  void _fail(VoiceErrorCode stage, Object error, StackTrace stack) {
    if (_failure != null ||
        operation.cancelled ||
        !identical(owner._active, operation)) {
      return;
    }
    _failure = _asVoiceError(stage, error);
    _failureStack = stack;
    abort(_failure!);
    // Request silence and native cancellation in parallel with draining TTS.
    owner._requestFlush().ignore();
    owner._cancelRouter(operation).ignore();
  }

  void abort(Object error) {
    _buffer?.dispose();
    sentences.abort(error);
    pcm.abort(error);
    if (!_brainDone.isCompleted) _brainDone.complete();
  }
}

final class _TurnCancelled implements Exception {
  const _TurnCancelled();
}

VoiceBrainException _asVoiceError(VoiceErrorCode stage, Object error) =>
    error is VoiceBrainException && stage != VoiceErrorCode.cleanup
    ? error
    : VoiceBrainException(stage, 'The ${stage.name} operation failed.', error);

bool _requiresReinitialization(Object? failure) {
  if (failure == null || failure is _TurnCancelled) return false;
  if (failure is VoiceBrainException) {
    if (failure.code == VoiceErrorCode.invalidInput) return false;
    if (failure.code == VoiceErrorCode.cleanup ||
        failure.code == VoiceErrorCode.playback) {
      return true;
    }
    if (failure.cause != null) return _requiresReinitialization(failure.cause);
  }
  if (failure is BrainException) {
    return !const {
      BrainFailureCode.contentRefused,
      BrainFailureCode.unsupportedResponse,
      BrainFailureCode.invalidPrompt,
      BrainFailureCode.cancelled,
    }.contains(failure.code);
  }
  return true;
}

/// A single consumer queue. Text offers are synchronous and bounded; PCM adds
/// await capacity without blocking the brain event listener or failure path.
final class _BoundedQueue<T> {
  _BoundedQueue(this.capacity, {this.maxWeight, int Function(T)? weight})
    : _weight = weight ?? ((_) => 1);
  final int capacity;
  final int? maxWeight;
  final int Function(T) _weight;
  final Queue<T> _items = Queue<T>();
  int _currentWeight = 0;
  bool _closed = false;
  Object? _failure;
  Completer<void>? _changed;

  void offer(T value) {
    _check();
    if (_closed) throw StateError('Queue is closed.');
    final nextWeight = _currentWeight + _weight(value);
    if (_items.length >= capacity ||
        (maxWeight != null && nextWeight > maxWeight!)) {
      throw const VoiceBrainException(
        VoiceErrorCode.backpressure,
        'Pending speech text exceeded its bounded queue.',
      );
    }
    _items.add(value);
    _currentWeight = nextWeight;
    _wake();
  }

  Future<bool> add(T value, {required bool Function() isCurrent}) async {
    while (_items.length >= capacity && !_closed && isCurrent()) {
      _check();
      await _wait();
    }
    _check();
    if (!isCurrent()) return false;
    offer(value);
    return true;
  }

  Future<T?> take() async {
    while (_items.isEmpty && !_closed) {
      _check();
      await _wait();
    }
    _check();
    if (_items.isEmpty) return null;
    final value = _items.removeFirst();
    _currentWeight -= _weight(value);
    _wake();
    return value;
  }

  void clear() {
    _items.clear();
    _currentWeight = 0;
    _wake();
  }

  void close() {
    _closed = true;
    _wake();
  }

  void abort(Object error) {
    _failure ??= error;
    clear();
    close();
  }

  Future<void> _wait() => (_changed ??= Completer<void>()).future;
  void _wake() {
    final changed = _changed;
    _changed = null;
    changed?.complete();
  }

  void _check() {
    if (_failure != null) throw _failure!;
  }
}

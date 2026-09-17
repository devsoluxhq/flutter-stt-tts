import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:stt_tts/voice.dart';

import 'session_contracts.dart';

enum ExamplePhase {
  unloaded,
  loading,
  ready,
  startingRecording,
  recording,
  answering,
  cancelling,
  unloading,
  failed,
}

final class VoiceExampleController extends ChangeNotifier {
  VoiceExampleController({
    required this._factory,
    this.recordingLimit = const Duration(seconds: 30),
  }) {
    if (recordingLimit <= Duration.zero ||
        recordingLimit > const Duration(seconds: 30)) {
      throw ArgumentError.value(recordingLimit, 'recordingLimit');
    }
  }

  final ExampleSessionFactory _factory;
  final Duration recordingLimit;
  ExampleSession? _session;
  SessionLoadCancellation? _loadCancellation;
  Future<void>? _loading;
  Future<void>? _closing;
  Future<void>? _cancelling;
  Future<void>? _startingRecording;
  // Explicitly cancelled by _cancelCurrent and close; natural completion drops it.
  // ignore: cancel_subscriptions
  StreamSubscription<VoiceEvent>? _turn;
  Timer? _captureTimer;
  final Stopwatch _captureClock = Stopwatch();
  ExamplePhase _phase = ExamplePhase.unloaded;
  bool _closed = false;
  bool _notifierDisposed = false;
  bool _suspended = false;
  bool _restartRequired = false;
  ExampleFailure? _deferredCleanupFailure;
  int _epoch = 0;
  int? _responseEpoch;

  String status = 'Load your local models to get started.';
  String transcript = '';
  String answer = '';
  String route = 'On this device';
  String? resetNotice;
  String? errorMessage;
  Duration recordedDuration = Duration.zero;
  int audioChunks = 0;

  ExamplePhase get phase => _phase;
  bool get isSuspended => _suspended;
  bool get restartRequired => _restartRequired;
  bool get hasSession => _session != null;
  bool get canLoad =>
      !_closed &&
      !_restartRequired &&
      _session == null &&
      (_phase == ExamplePhase.unloaded || _phase == ExamplePhase.failed);
  bool get canRecord =>
      !_closed &&
      !_suspended &&
      !_restartRequired &&
      _session != null &&
      _phase == ExamplePhase.ready;
  bool get canFinishRecording => !_closed && _phase == ExamplePhase.recording;
  bool get canCancel =>
      !_closed &&
      switch (_phase) {
        ExamplePhase.loading ||
        ExamplePhase.startingRecording ||
        ExamplePhase.recording ||
        ExamplePhase.answering => true,
        _ => false,
      };
  bool get canUnload =>
      !_closed &&
      _session != null &&
      !_restartRequired &&
      (_phase == ExamplePhase.ready || _phase == ExamplePhase.failed);

  void _notify() {
    if (!_closed && !_notifierDisposed) notifyListeners();
  }

  Future<void> load(ModelImportPaths paths) async {
    if (!canLoad) return;
    final cancellation = SessionLoadCancellation();
    final completion = Completer<void>();
    final work = completion.future;
    // Publish the lifetime before callbacks can reenter close(), including the
    // factory's synchronous progress callback before its first await.
    _loading = work;
    _loadCancellation = cancellation;
    _phase = ExamplePhase.loading;
    errorMessage = null;
    status = 'Checking model folders…';
    try {
      _notify();
      if (_closed) {
        cancellation.cancel();
        return;
      }
      await _load(paths, cancellation);
    } finally {
      completion.complete();
      if (identical(_loading, work)) _loading = null;
      if (identical(_loadCancellation, cancellation)) _loadCancellation = null;
    }
  }

  Future<void> _load(
    ModelImportPaths paths,
    SessionLoadCancellation cancellation,
  ) async {
    try {
      final session = await _factory.load(
        paths: paths,
        cancellation: cancellation,
        onProgress: (message) {
          if (_closed || cancellation.isCancelled) return;
          status = message;
          _notify();
        },
      );
      if (_closed || cancellation.isCancelled) {
        await session.close();
        if (!_closed) {
          _phase = ExamplePhase.unloaded;
          status = 'Loading cancelled.';
          _notify();
        }
        return;
      }
      _session = session;
      _phase = ExamplePhase.ready;
      status = _suspended
          ? 'Paused while the app is inactive.'
          : 'Ready to listen.';
      _notify();
    } catch (error) {
      if (_closed) {
        if (error is ExampleFailure && error.requiresRestart) {
          _deferredCleanupFailure = error;
        }
        return;
      }
      final failure = error is ExampleFailure
          ? error
          : const ExampleFailure(ExampleFailureCode.initializationFailed);
      _restartRequired = failure.requiresRestart;
      _phase = failure.code == ExampleFailureCode.cancelled
          ? ExamplePhase.unloaded
          : ExamplePhase.failed;
      errorMessage = failure.code == ExampleFailureCode.cancelled
          ? null
          : failure.message;
      status = failure.code == ExampleFailureCode.cancelled
          ? 'Loading cancelled.'
          : 'Models are not ready.';
      _notify();
    }
  }

  Future<void> startRecording() async {
    if (!canRecord) return;
    final session = _session!;
    final epoch = ++_epoch;
    _phase = ExamplePhase.startingRecording;
    errorMessage = null;
    transcript = '';
    answer = '';
    resetNotice = null;
    _responseEpoch = null;
    audioChunks = 0;
    recordedDuration = Duration.zero;
    status = 'Opening the microphone…';
    final work = Future<void>.sync(
      () => session.startRecording(maxDuration: recordingLimit),
    );
    _startingRecording = work;
    _notify();
    try {
      await work;
      if (_closed || _suspended || epoch != _epoch) return;
      _captureClock
        ..reset()
        ..start();
      _phase = ExamplePhase.recording;
      status = 'Listening. Tap Finish and send when you are done.';
      _captureTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (_closed || epoch != _epoch || _phase != ExamplePhase.recording) {
          return;
        }
        recordedDuration = _captureClock.elapsed;
        if (recordedDuration >= recordingLimit) {
          recordedDuration = recordingLimit;
          unawaited(finishRecording());
        } else {
          _notify();
        }
      });
      _notify();
    } catch (error) {
      if (_closed || epoch != _epoch) return;
      await _handleTurnFailure(error, ExampleFailureCode.recordingFailed);
    } finally {
      if (identical(_startingRecording, work)) _startingRecording = null;
    }
  }

  Future<void> finishRecording() async {
    if (!canFinishRecording) return;
    final session = _session!;
    final epoch = _epoch;
    _captureTimer?.cancel();
    _captureTimer = null;
    _captureClock.stop();
    _phase = ExamplePhase.answering;
    status = 'Transcribing your recording…';
    _notify();
    try {
      final pcm = await session.stopRecording();
      if (_closed || _suspended || epoch != _epoch) return;
      if (pcm.isEmpty) {
        throw const ExampleFailure(ExampleFailureCode.recordingFailed);
      }
      final subscription = session
          .respond(pcm)
          .listen(
            (event) {
              if (_closed || epoch != _epoch) return;
              _acceptEvent(event);
            },
            onError: (Object error, StackTrace _) {
              if (_closed || epoch != _epoch) return;
              unawaited(
                _handleTurnFailure(error, ExampleFailureCode.turnFailed),
              );
            },
            onDone: () {
              if (_closed || epoch != _epoch) return;
              _turn = null;
              _phase = ExamplePhase.ready;
              status = _suspended
                  ? 'Paused while the app is inactive.'
                  : 'Ready to listen.';
              _notify();
            },
            cancelOnError: false,
          );
      _turn = subscription;
      if (_closed || epoch != _epoch || _phase != ExamplePhase.answering) {
        if (identical(_turn, subscription)) _turn = null;
        await subscription.cancel();
      }
    } catch (error) {
      if (_closed || epoch != _epoch) return;
      await _handleTurnFailure(error, ExampleFailureCode.turnFailed);
    }
  }

  void _acceptEvent(VoiceEvent event) {
    switch (event) {
      case TranscriptEvent(:final text):
        transcript = text;
        status = 'Thinking on this device…';
      case BrainRouteEvent(:final route):
        if (_responseEpoch != null && route.epoch < _responseEpoch!) return;
        _responseEpoch = route.epoch;
        this.route = route.source == BrainSource.local
            ? 'On this device'
            : 'Cloud';
      case AnswerResetEvent(:final fallback):
        if (_responseEpoch != null && fallback.toEpoch <= _responseEpoch!) {
          return;
        }
        _responseEpoch = fallback.toEpoch;
        answer = '';
        audioChunks = 0;
        route = 'On this device';
        resetNotice = 'The reply restarted on this device.';
      case TextDeltaEvent(:final delta, :final responseEpoch):
        if (_responseEpoch != null && _responseEpoch != responseEpoch) return;
        _responseEpoch = responseEpoch;
        answer += delta;
        status = 'Replying…';
      case AudioQueuedEvent(:final responseEpoch):
        if (_responseEpoch != null && _responseEpoch != responseEpoch) return;
        audioChunks++;
      case TurnCompletedEvent(:final cancelled):
        status = cancelled ? 'Turn cancelled.' : 'Reply complete.';
    }
    _notify();
  }

  Future<void> _handleTurnFailure(
    Object error,
    ExampleFailureCode fallback,
  ) async {
    final failure = error is ExampleFailure ? error : ExampleFailure(fallback);
    try {
      await _cancelCurrent();
      if (_closed) return;
      _restartRequired = failure.requiresRestart;
      _phase = _restartRequired || _session?.isReady != true
          ? ExamplePhase.failed
          : ExamplePhase.ready;
      status = _phase == ExamplePhase.failed && !_restartRequired
          ? 'Unload the models, then load them again.'
          : 'The turn has stopped.';
      errorMessage = failure.message;
    } catch (_) {
      if (_closed) return;
      _restartRequired = true;
      _phase = ExamplePhase.failed;
      errorMessage = const ExampleFailure(
        ExampleFailureCode.cleanupFailed,
        requiresRestart: true,
      ).message;
    }
    _notify();
  }

  Future<void> cancel() async {
    if (!canCancel) return;
    if (_phase == ExamplePhase.loading) {
      _loadCancellation?.cancel();
      status = 'Cancelling model loading…';
      _notify();
      await _loading;
      return;
    }
    _phase = ExamplePhase.cancelling;
    status = 'Stopping…';
    _notify();
    try {
      await _cancelCurrent();
      if (_closed) return;
      _phase = _session?.isReady == true
          ? ExamplePhase.ready
          : ExamplePhase.failed;
      status = _phase == ExamplePhase.failed
          ? 'Unload the models, then load them again.'
          : _suspended
          ? 'Paused while the app is inactive.'
          : 'Turn cancelled.';
    } catch (_) {
      if (_closed) return;
      _restartRequired = true;
      _phase = ExamplePhase.failed;
      errorMessage = const ExampleFailure(
        ExampleFailureCode.cleanupFailed,
        requiresRestart: true,
      ).message;
    }
    _notify();
  }

  Future<void> _cancelCurrent() =>
      _cancelling ??= _cancelOwners().whenComplete(() {
        _cancelling = null;
      });

  Future<void> _cancelOwners() async {
    ++_epoch;
    _captureTimer?.cancel();
    _captureTimer = null;
    _captureClock.stop();
    final starting = _startingRecording;
    if (starting != null) {
      try {
        await starting;
      } catch (_) {
        // Cancellation still closes any capture state partially acquired.
      }
    }
    final subscription = _turn;
    _turn = null;
    await Future.wait<void>([
      if (subscription != null) Future<void>.sync(subscription.cancel),
      if (_session != null) Future<void>.sync(_session!.cancel),
    ]);
  }

  Future<void> suspend() async {
    if (_closed) return;
    _suspended = true;
    if (canCancel && _phase != ExamplePhase.loading) {
      await cancel();
    } else {
      if (_phase == ExamplePhase.ready) {
        status = 'Paused while the app is inactive.';
      }
      _notify();
    }
  }

  void resume() {
    if (_closed) return;
    _suspended = false;
    if (_phase == ExamplePhase.ready) status = 'Ready to listen.';
    _notify();
  }

  Future<void> unload() async {
    if (!canUnload) return;
    _phase = ExamplePhase.unloading;
    status = 'Closing the local models…';
    errorMessage = null;
    _notify();
    try {
      await _cancelCurrent();
      await _session!.close();
      _session = null;
      if (_closed) return;
      _phase = ExamplePhase.unloaded;
      status = 'Models unloaded.';
    } catch (_) {
      if (_closed) return;
      _restartRequired = true;
      _phase = ExamplePhase.failed;
      errorMessage = const ExampleFailure(
        ExampleFailureCode.cleanupFailed,
        requiresRestart: true,
      ).message;
    }
    _notify();
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _suspended = true;
    _loadCancellation?.cancel();
    _captureTimer?.cancel();
    await _loading;
    Object? failure = _deferredCleanupFailure;
    try {
      await _cancelCurrent();
    } catch (error) {
      failure = error;
    }
    final session = _session;
    if (session != null) {
      try {
        await session.close();
        _session = null;
      } catch (error) {
        failure ??= error;
      }
    }
    if (failure != null) {
      throw const ExampleFailure(
        ExampleFailureCode.cleanupFailed,
        requiresRestart: true,
      );
    }
  }

  @override
  void dispose() {
    _notifierDisposed = true;
    unawaited(close().catchError((Object _) {}));
    super.dispose();
  }
}

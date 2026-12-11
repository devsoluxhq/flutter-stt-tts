import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

/// Offline model layouts supported by the project's native ABI, version 1.
enum AsrModelKind { whisper, offlineZipformer, offlineZipformerCtc }

enum AudioErrorCode {
  invalidArgument,
  abiMismatch,
  modelLoadFailed,
  inferenceFailed,
  outOfMemory,
  nativeInternal,
  busy,
  closed,
  workerExited,
  workerFailure,
  protocolError,
  libraryLoadFailed,
}

final class AudioNativeException implements Exception {
  const AudioNativeException(this.code, this.message, {this.nativeStatus});

  final AudioErrorCode code;
  final String message;
  final int? nativeStatus;

  @override
  String toString() => 'AudioNativeException(${code.name}): $message';
}

/// Selected model paths must be absolute and refer to verified, completely
/// installed local files. Unused model-family paths may remain null or empty.
///
/// Whisper and transducer Zipformer use encoder/decoder paths. Transducer
/// Zipformer also uses a joiner. CTC Zipformer uses [modelPath] instead.
final class AsrConfig {
  const AsrConfig({
    required this.kind,
    required this.tokensPath,
    this.encoderPath,
    this.decoderPath,
    this.joinerPath,
    this.modelPath,
    this.language = 'en',
    this.numThreads = 2,
    this.featureDim = 80,
  });

  final AsrModelKind kind;
  final String tokensPath;
  final String? encoderPath;
  final String? decoderPath;
  final String? joinerPath;
  final String? modelPath;
  final String language;
  final int numThreads;
  final int featureDim;

  void _validate() {
    _requiredPath(tokensPath, 'ASR tokensPath');
    _threadCount(numThreads);
    if (featureDim != 80 && featureDim != 128) {
      _invalid('featureDim must match the model manifest: 80 or 128.');
    }
    _noNul(language, 'language');
    switch (kind) {
      case AsrModelKind.whisper:
        _requiredPath(encoderPath, 'Whisper encoderPath');
        _requiredPath(decoderPath, 'Whisper decoderPath');
      case AsrModelKind.offlineZipformer:
        _requiredPath(encoderPath, 'Zipformer encoderPath');
        _requiredPath(decoderPath, 'Zipformer decoderPath');
        _requiredPath(joinerPath, 'Zipformer joinerPath');
      case AsrModelKind.offlineZipformerCtc:
        _requiredPath(modelPath, 'Zipformer CTC modelPath');
    }
    for (final path in [encoderPath, decoderPath, joinerPath, modelPath]) {
      if (path != null) _noNul(path, 'ASR model path');
    }
  }
}

/// VITS/Piper files; [dataDir] holds espeak-ng-data for a Piper voice.
///
/// VITS models may instead use [lexiconPath]. Language resources and optional
/// rule files must match the selected voice's verified model manifest.
final class TtsConfig {
  const TtsConfig({
    required this.modelPath,
    required this.tokensPath,
    this.dataDir,
    this.lexiconPath,
    this.ruleFsts,
    this.ruleFars,
    this.numThreads = 2,
    this.speakerId = 0,
    this.speed = 1.0,
    this.noiseScale = 0.667,
    this.noiseScaleW = 0.8,
    this.lengthScale = 1.0,
  });

  final String modelPath;
  final String tokensPath;
  final String? dataDir;
  final String? lexiconPath;
  final String? ruleFsts;
  final String? ruleFars;
  final int numThreads;
  final int speakerId;
  final double speed;
  final double noiseScale;
  final double noiseScaleW;
  final double lengthScale;

  void _validate() {
    _requiredPath(modelPath, 'TTS modelPath');
    _requiredPath(tokensPath, 'TTS tokensPath');
    _threadCount(numThreads);
    _optionalPath(dataDir, 'TTS dataDir');
    _optionalPath(lexiconPath, 'TTS lexiconPath');
    _optionalPathList(ruleFsts, 'TTS ruleFsts');
    _optionalPathList(ruleFars, 'TTS ruleFars');
    if ((dataDir == null || dataDir!.trim().isEmpty) &&
        (lexiconPath == null || lexiconPath!.trim().isEmpty)) {
      _invalid('TTS requires dataDir (Piper) or lexiconPath (VITS).');
    }
    if (speakerId < 0 || !speed.isFinite || speed < 0.25 || speed > 4) {
      _invalid('speakerId must be nonnegative; speed must be in [0.25, 4].');
    }
    if (!noiseScale.isFinite ||
        noiseScale < 0.0001 ||
        noiseScale > 4 ||
        !noiseScaleW.isFinite ||
        noiseScaleW < 0.0001 ||
        noiseScaleW > 4 ||
        !lengthScale.isFinite ||
        lengthScale < 0.25 ||
        lengthScale > 4) {
      _invalid(
        'VITS noise scales must be finite in [0.0001, 4]; '
        'lengthScale must be finite in [0.25, 4].',
      );
    }
  }
}

final class AudioModelConfig {
  const AudioModelConfig({
    required this.asr,
    required this.tts,
    this.maxAudioSamples = 480000,
    this.maxTextCodeUnits = 2048,
    this.maxGeneratedSamples = 5760000,
  });

  final AsrConfig asr;
  final TtsConfig tts;

  /// Per-utterance input bound. The native ABI permits at most 60 s at 16 kHz.
  final int maxAudioSamples;

  /// Sentence-chunk bound; the native ABI additionally caps UTF-8 at 4096 bytes.
  final int maxTextCodeUnits;

  /// Post-inference transfer bound. This does not cap native synthesis memory.
  final int maxGeneratedSamples;

  void _validate() {
    asr._validate();
    tts._validate();
    if (maxAudioSamples < 1 ||
        maxAudioSamples > 960000 ||
        maxTextCodeUnits < 1 ||
        maxTextCodeUnits > 4096 ||
        maxGeneratedSamples < 1 ||
        maxGeneratedSamples > 5760000) {
      _invalid('Audio/text/output limits are outside the supported bounds.');
    }
  }
}

/// Two persistent worker isolates, each owning exactly one native model.
///
/// ASR and TTS may overlap. A second request of the same kind fails with
/// [AudioErrorCode.busy]
/// instead of growing an unbounded queue. All FFI calls, including model creation
/// and destruction, execute in the owning worker. Pointers never cross isolates.
///
/// Audio messages use TransferableTypedData: construction copies bytes, while
/// transferring an already constructed message moves ownership. This convenience
/// API does not promise end-to-end zero-copy audio.
final class NativeAudioEngine {
  NativeAudioEngine._(this._config, this._asr, this._tts)
    : ttsSampleRate = _tts.sampleRate;

  static const inputSampleRate = 16000;

  final AudioModelConfig _config;
  final _NativeWorker _asr;
  final _NativeWorker _tts;

  /// Sample rate reported by the voice, not the ASR input sample rate.
  final int ttsSampleRate;
  bool _closing = false;
  Future<void>? _disposeFuture;

  static Future<NativeAudioEngine> open(
    AudioModelConfig config, {
    String? libraryPath,
  }) async {
    config._validate();
    if (libraryPath != null) _requiredPath(libraryPath, 'libraryPath');
    final asr = await _NativeWorker.start(_WorkerKind.asr, config, libraryPath);
    try {
      final tts = await _NativeWorker.start(
        _WorkerKind.tts,
        config,
        libraryPath,
      );
      return NativeAudioEngine._(config, asr, tts);
    } catch (error, stack) {
      await _cleanupAfterInitializationFailure(asr.dispose);
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// One complete 16 kHz mono utterance, normalized finite float32 in `[-1, 1]`.
  ///
  /// The caller must finish resampling and endpointing before calling this
  /// offline API. Finiteness/range validation happens in the ASR worker. Native
  /// transcript output is bounded to 1 MiB of UTF-8 before its ownership copy.
  Future<String> transcribe(Float32List pcmData) async {
    _ensureOpen();
    _asr.ensureAvailable();
    if (pcmData.isEmpty || pcmData.length > _config.maxAudioSamples) {
      _invalid('PCM length must be 1..${_config.maxAudioSamples} samples.');
    }
    final transfer = TransferableTypedData.fromList([pcmData]);
    return (await _asr.request(_Operation.transcribe, transfer))! as String;
  }

  /// Returns Dart-owned finite mono PCM. Play it at [ttsSampleRate], with the
  /// playback adapter's gain/limiting policy when converting to device PCM.
  Future<Float32List> synthesize(String text) async {
    _ensureOpen();
    _tts.ensureAvailable();
    if (text.trim().isEmpty || text.length > _config.maxTextCodeUnits) {
      _invalid(
        'Text must be nonblank and at most '
        '${_config.maxTextCodeUnits} UTF-16 code units.',
      );
    }
    _noNul(text, 'TTS text');
    final result = await _tts.request(_Operation.synthesize, text);
    return (result! as TransferableTypedData).materialize().asFloat32List();
  }

  /// Rejects new calls, awaits in-flight native work, then destroys both models.
  ///
  /// Idempotent. There is intentionally no Isolate.kill or forced FFI interrupt:
  /// an upper layer cancels a turn by discarding its eventual obsolete result.
  Future<void> dispose() {
    _closing = true;
    return _disposeFuture ??= Future.wait<void>([
      _asr.dispose(),
      _tts.dispose(),
    ]).then((_) {});
  }

  void _ensureOpen() {
    if (_closing) {
      throw const AudioNativeException(
        AudioErrorCode.closed,
        'Audio is closing.',
      );
    }
  }
}

Never _invalid(String message) =>
    throw AudioNativeException(AudioErrorCode.invalidArgument, message);

void _noNul(String value, String name) {
  if (value.contains('\u0000')) _invalid('$name must not contain NUL.');
}

void _requiredPath(String? path, String name) {
  if (path == null || path.trim().isEmpty) _invalid('$name is required.');
  _noNul(path, name);
  if (!p.isAbsolute(path)) {
    _invalid('$name must be an absolute local filesystem path.');
  }
}

void _optionalPath(String? path, String name) {
  if (path != null && path.isNotEmpty) _requiredPath(path, name);
}

void _optionalPathList(String? paths, String name) {
  if (paths == null || paths.isEmpty) return;
  // Matches the native ABI: commas separate files; entries are not trimmed.
  // Empty entries, relative entries, and trailing separators are rejected.
  for (final entry in paths.split(',')) {
    _requiredPath(entry, '$name entry');
  }
}

Future<void> _cleanupAfterInitializationFailure(
  Future<void> Function() dispose,
) async {
  try {
    await dispose();
  } catch (error, stack) {
    // Keep the original initialization error and stack for the caller while
    // retaining a separate diagnostic if cleanup also encounters a failure.
    developer.log(
      'Audio cleanup failed after an initialization error.',
      name: 'stt_tts.audio',
      error: error,
      stackTrace: stack,
    );
  }
}

void _threadCount(int value) {
  if (value < 1 || value > 8) _invalid('numThreads must be in [1, 8].');
}

enum _WorkerKind { asr, tts }

enum _Operation { transcribe, synthesize, dispose, exit }

final class _Bootstrap {
  const _Bootstrap(this.reply, this.kind, this.config, this.libraryPath);
  final SendPort reply;
  final _WorkerKind kind;
  final AudioModelConfig config;
  final String? libraryPath;
}

final class _Ready {
  const _Ready(this.commands, this.sampleRate, this.error);
  final SendPort commands;
  final int sampleRate;
  final _RemoteError? error;
}

final class _Request {
  const _Request(this.id, this.operation, this.payload);
  final int id;
  final _Operation operation;
  final Object? payload;
}

final class _Response {
  const _Response(this.id, this.value, this.error);
  final int id;
  final Object? value;
  final _RemoteError? error;
}

final class _RemoteError {
  _RemoteError(Object error, StackTrace trace)
    : code = error is AudioNativeException
          ? error.code
          : AudioErrorCode.workerFailure,
      message = error is AudioNativeException ? error.message : '$error',
      nativeStatus = error is AudioNativeException ? error.nativeStatus : null,
      stack = trace.toString();

  final AudioErrorCode code;
  final String message;
  final int? nativeStatus;
  final String stack;

  AudioNativeException get exception =>
      AudioNativeException(code, message, nativeStatus: nativeStatus);
}

final class _Pending {
  _Pending(this.id);
  final int id;
  final completer = Completer<Object?>();
}

final class _NativeWorker {
  _NativeWorker() {
    _eventSubscription = _events.listen(_onEvent);
    _errorSubscription = _errors.listen(_onUncaughtError);
    _exitSubscription = _exits.listen((_) => _onExit());
  }

  final _events = ReceivePort();
  final _errors = ReceivePort();
  final _exits = ReceivePort();
  final _ready = Completer<void>();
  final _exited = Completer<void>();
  late final StreamSubscription<dynamic> _eventSubscription;
  late final StreamSubscription<dynamic> _errorSubscription;
  late final StreamSubscription<dynamic> _exitSubscription;
  SendPort? _commands;
  _Pending? _pending;
  int _nextId = 0;
  int sampleRate = 0;
  bool _closing = false;
  bool _closed = false;
  bool _expectedExit = false;
  Future<void>? _disposeFuture;
  Future<void>? _closePortsFuture;

  static Future<_NativeWorker> start(
    _WorkerKind kind,
    AudioModelConfig config,
    String? libraryPath,
  ) async {
    final worker = _NativeWorker();
    try {
      // Future.wait installs handlers for startup and readiness together, so a
      // very early isolate error cannot become an unobserved Future error.
      await Future.wait<void>([
        Isolate.spawn<_Bootstrap>(
          _audioWorkerMain,
          _Bootstrap(worker._events.sendPort, kind, config, libraryPath),
          debugName: 'stt_tts_${kind.name}',
          errorsAreFatal: true,
          onError: worker._errors.sendPort,
          onExit: worker._exits.sendPort,
        ).then<void>((_) {}),
        worker._ready.future,
      ], eagerError: true);
      return worker;
    } catch (error, stack) {
      if (!worker._ready.isCompleted) worker._ready.completeError(error, stack);
      await _cleanupAfterInitializationFailure(worker.dispose);
      Error.throwWithStackTrace(error, stack);
    }
  }

  void ensureAvailable({bool allowClosing = false}) {
    if (_closed || (_closing && !allowClosing) || _commands == null) {
      throw const AudioNativeException(
        AudioErrorCode.closed,
        'Worker is closed.',
      );
    }
    if (_pending != null) {
      throw const AudioNativeException(
        AudioErrorCode.busy,
        'One request is already running in this worker.',
      );
    }
  }

  Future<Object?> request(
    _Operation operation,
    Object? payload, {
    bool allowClosing = false,
  }) {
    ensureAvailable(allowClosing: allowClosing);
    final pending = _Pending(++_nextId);
    _pending = pending;
    try {
      _commands!.send(_Request(pending.id, operation, payload));
    } catch (error, stack) {
      _pending = null;
      pending.completer.completeError(error, stack);
    }
    return pending.completer.future;
  }

  void _onEvent(dynamic event) {
    if (event is _Ready && !_ready.isCompleted) {
      _commands = event.commands;
      sampleRate = event.sampleRate;
      final error = event.error;
      if (error == null) {
        _ready.complete();
      } else {
        _ready.completeError(
          error.exception,
          StackTrace.fromString(error.stack),
        );
      }
      return;
    }
    final pending = _pending;
    if (event is _Response && pending != null && event.id == pending.id) {
      _pending = null;
      final error = event.error;
      if (error == null) {
        pending.completer.complete(event.value);
      } else {
        pending.completer.completeError(
          error.exception,
          StackTrace.fromString(error.stack),
        );
      }
      return;
    }
    // The private protocol must never drift silently. Request exit through the
    // serial command queue, allowing any active native call to finish first.
    _closing = true;
    _expectedExit = true;
    _commands?.send(const _Request(0, _Operation.exit, null));
    _failPending(
      const AudioNativeException(
        AudioErrorCode.protocolError,
        'Unexpected audio worker response.',
      ),
    );
  }

  void _onUncaughtError(dynamic event) {
    final details = event is List && event.isNotEmpty
        ? '${event.first}'
        : '$event';
    final stack = event is List && event.length > 1
        ? StackTrace.fromString('${event[1]}')
        : StackTrace.current;
    _closed = true;
    _failPending(
      AudioNativeException(AudioErrorCode.workerFailure, details),
      stack,
    );
  }

  void _onExit() {
    _closed = true;
    if (!_expectedExit || _pending != null) {
      _failPending(
        const AudioNativeException(
          AudioErrorCode.workerExited,
          'Audio worker exited before completion.',
        ),
      );
    }
    if (!_exited.isCompleted) _exited.complete();
    unawaited(_closePorts());
  }

  void _failPending(Object error, [StackTrace? stack]) {
    if (!_ready.isCompleted) _ready.completeError(error, stack);
    final pending = _pending;
    _pending = null;
    pending?.completer.completeError(error, stack);
  }

  Future<void> dispose() {
    _closing = true;
    return _disposeFuture ??= _finishDispose();
  }

  Future<void> _finishDispose() async {
    try {
      final active = _pending;
      if (active != null) {
        try {
          await active.completer.future;
        } catch (_) {
          // The request's caller receives its error; cleanup still proceeds.
        }
      }
      if (_expectedExit) {
        // A protocol failure may already have queued exit after active work.
        // Never queue disposal behind exit: that request cannot be answered.
        await _exited.future;
        return;
      }
      if (!_closed && _commands != null) {
        await request(_Operation.dispose, null, allowClosing: true);
        // The worker remains alive after the dispose acknowledgement. This
        // explicit exit handshake avoids response/onExit cross-port ordering.
        _expectedExit = true;
        _commands!.send(const _Request(0, _Operation.exit, null));
        await _exited.future;
      }
    } finally {
      _closed = true;
      await _closePorts();
    }
  }

  Future<void> _closePorts() => _closePortsFuture ??= _doClosePorts();

  Future<void> _doClosePorts() async {
    _events.close();
    _errors.close();
    _exits.close();
    await Future.wait<void>([
      _eventSubscription.cancel(),
      _errorSubscription.cancel(),
      _exitSubscription.cancel(),
    ]);
  }
}

Future<void> _audioWorkerMain(_Bootstrap bootstrap) async {
  final commands = ReceivePort();
  _NativeModel? model;
  try {
    try {
      model = _NativeModel.open(
        bootstrap.kind,
        bootstrap.config,
        bootstrap.libraryPath,
      );
      bootstrap.reply.send(_Ready(commands.sendPort, model.sampleRate, null));
    } catch (error, stack) {
      // Stay alive to accept the parent's cleanup handshake after failed init.
      bootstrap.reply.send(
        _Ready(commands.sendPort, 0, _RemoteError(error, stack)),
      );
    }
    await for (final dynamic message in commands) {
      if (message is! _Request) {
        throw const AudioNativeException(
          AudioErrorCode.protocolError,
          'Invalid command.',
        );
      }
      if (message.operation == _Operation.exit) break;
      try {
        Object? value;
        if (message.operation == _Operation.dispose) {
          model?.dispose();
          model = null;
        } else {
          final current = model;
          if (current == null) {
            throw const AudioNativeException(
              AudioErrorCode.closed,
              'Model is closed.',
            );
          }
          value = switch (message.operation) {
            _Operation.transcribe => current.transcribe(
              message.payload! as TransferableTypedData,
            ),
            _Operation.synthesize => current.synthesize(
              message.payload! as String,
            ),
            _ => throw const AudioNativeException(
              AudioErrorCode.protocolError,
              'Invalid operation.',
            ),
          };
        }
        bootstrap.reply.send(_Response(message.id, value, null));
      } catch (error, stack) {
        bootstrap.reply.send(
          _Response(message.id, null, _RemoteError(error, stack)),
        );
      }
    }
  } finally {
    model?.dispose();
    commands.close();
  }
}

// This entire type is instantiated inside a worker, never sent through a port.
final class _NativeModel {
  _NativeModel._(this.api, this.config, this.asr, this.tts, this.sampleRate);

  final _AudioBindings api;
  final AudioModelConfig config;
  ffi.Pointer<_AsrHandle> asr;
  ffi.Pointer<_TtsHandle> tts;
  final int sampleRate;

  static _NativeModel open(
    _WorkerKind kind,
    AudioModelConfig config,
    String? libraryPath,
  ) {
    config._validate();
    late final _AudioBindings api;
    try {
      api = _AudioBindings(_openAudioLibrary(libraryPath));
    } on AudioNativeException {
      rethrow;
    } catch (error) {
      throw AudioNativeException(
        AudioErrorCode.libraryLoadFailed,
        'A required native audio symbol is unavailable: $error',
      );
    }
    if (api.abiVersion() != 1) {
      throw const AudioNativeException(
        AudioErrorCode.abiMismatch,
        'Expected audio ABI version 1.',
      );
    }
    final arena = Arena();
    var asr = ffi.nullptr.cast<_AsrHandle>();
    var tts = ffi.nullptr.cast<_TtsHandle>();
    try {
      final error = arena<_NativeError>();
      if (kind == _WorkerKind.asr) {
        final c = config.asr;
        final native = arena<_NativeAsrConfig>();
        native.ref
          ..structSize = ffi.sizeOf<_NativeAsrConfig>()
          ..abiVersion = 1
          ..family = switch (c.kind) {
            AsrModelKind.whisper => 1,
            AsrModelKind.offlineZipformer => 2,
            AsrModelKind.offlineZipformerCtc => 3,
          }
          ..numThreads = c.numThreads
          ..featureDim = c.featureDim
          ..encoderPath = _nativeString(arena, c.encoderPath)
          ..decoderPath = _nativeString(arena, c.decoderPath)
          ..joinerPath = _nativeString(arena, c.joinerPath)
          ..modelPath = _nativeString(arena, c.modelPath)
          ..tokensPath = _nativeString(arena, c.tokensPath)
          ..language = _nativeString(arena, c.language);
        final output = arena<ffi.Pointer<_AsrHandle>>();
        output.value = ffi.nullptr;
        final status = api.asrCreate(native, output, error);
        asr = output.value;
        _checkStatus(status, error);
        if (asr == ffi.nullptr) _badResult('ASR create returned a null model.');
        return _NativeModel._(api, config, asr, tts, 0);
      }
      final c = config.tts;
      final native = arena<_NativeTtsConfig>();
      native.ref
        ..structSize = ffi.sizeOf<_NativeTtsConfig>()
        ..abiVersion = 1
        ..numThreads = c.numThreads
        ..modelPath = _nativeString(arena, c.modelPath)
        ..tokensPath = _nativeString(arena, c.tokensPath)
        ..lexiconPath = _nativeString(arena, c.lexiconPath)
        ..espeakDataDir = _nativeString(arena, c.dataDir)
        ..ruleFsts = _nativeString(arena, c.ruleFsts)
        ..ruleFars = _nativeString(arena, c.ruleFars)
        ..noiseScale = c.noiseScale
        ..noiseScaleW = c.noiseScaleW
        ..lengthScale = c.lengthScale;
      final output = arena<ffi.Pointer<_TtsHandle>>();
      output.value = ffi.nullptr;
      final status = api.ttsCreate(native, output, error);
      tts = output.value;
      _checkStatus(status, error);
      if (tts == ffi.nullptr) _badResult('TTS create returned a null model.');
      final rate = api.ttsSampleRate(tts);
      if (rate < 8000 || rate > 192000) {
        _badResult('TTS returned an invalid sample rate.');
      }
      if (c.speakerId >= api.ttsNumSpeakers(tts)) {
        _invalid('speakerId is outside the loaded voice\'s supported range.');
      }
      return _NativeModel._(api, config, asr, tts, rate);
    } catch (_) {
      if (asr != ffi.nullptr) api.asrDestroy(asr);
      if (tts != ffi.nullptr) api.ttsDestroy(tts);
      rethrow;
    } finally {
      // Native create copied these strings. They never outlive this scope.
      arena.releaseAll();
    }
  }

  String transcribe(TransferableTypedData transfer) {
    if (asr == ffi.nullptr) _badResult('ASR model is unavailable.');
    final bytes = transfer.materialize();
    if (bytes.lengthInBytes % ffi.sizeOf<ffi.Float>() != 0) {
      _invalid('Misaligned PCM payload.');
    }
    final pcm = bytes.asFloat32List();
    if (pcm.isEmpty || pcm.length > config.maxAudioSamples) {
      _invalid('PCM exceeds configured bounds.');
    }
    for (final sample in pcm) {
      if (!sample.isFinite || sample < -1 || sample > 1) {
        _invalid('Every PCM sample must be finite and normalized to [-1, 1].');
      }
    }
    final arena = Arena();
    var owner = ffi.nullptr.cast<_TextHandle>();
    try {
      final input = arena<ffi.Float>(pcm.length);
      input.asTypedList(pcm.length).setAll(0, pcm);
      final output = arena<ffi.Pointer<_TextHandle>>();
      output.value = ffi.nullptr;
      final error = arena<_NativeError>();
      final status = api.asrTranscribe(asr, input, pcm.length, output, error);
      owner = output.value;
      _checkStatus(status, error);
      if (owner == ffi.nullptr) _badResult('ASR returned a null result.');
      final length = api.textSize(owner);
      final data = api.textData(owner);
      if (length < 0 ||
          length > 1048576 ||
          (length > 0 && data == ffi.nullptr)) {
        _badResult('ASR returned invalid text metadata.');
      }
      return length == 0 ? '' : data.toDartString(length: length);
    } finally {
      if (owner != ffi.nullptr) api.textDestroy(owner);
      arena.releaseAll();
    }
  }

  TransferableTypedData synthesize(String text) {
    if (tts == ffi.nullptr) _badResult('TTS model is unavailable.');
    _noNul(text, 'TTS text');
    final encoded = utf8.encode(text);
    if (text.trim().isEmpty ||
        text.length > config.maxTextCodeUnits ||
        encoded.isEmpty ||
        encoded.length > 4096) {
      _invalid('TTS text exceeds the configured limit or 4096 UTF-8 bytes.');
    }
    final arena = Arena();
    var owner = ffi.nullptr.cast<_AudioHandle>();
    try {
      final input = arena<ffi.Uint8>(encoded.length);
      input.asTypedList(encoded.length).setAll(0, encoded);
      final output = arena<ffi.Pointer<_AudioHandle>>();
      output.value = ffi.nullptr;
      final error = arena<_NativeError>();
      final status = api.ttsSynthesize(
        tts,
        input.cast<Utf8>(),
        encoded.length,
        config.tts.speakerId,
        config.tts.speed,
        output,
        error,
      );
      owner = output.value;
      _checkStatus(status, error);
      if (owner == ffi.nullptr) _badResult('TTS returned a null result.');
      final count = api.audioSampleCount(owner);
      final rate = api.audioSampleRate(owner);
      final data = api.audioSamples(owner);
      if (count < 1 ||
          count > config.maxGeneratedSamples ||
          rate != sampleRate ||
          data == ffi.nullptr) {
        _badResult('TTS returned invalid or oversized audio metadata.');
      }
      // fromList COPIES the borrowed native PCM into transferable Dart storage
      // before finally destroys its native owner. Materialization at the
      // receiver moves that storage into the caller's Float32List without
      // another PCM copy. Never return data.asTypedList directly to the caller.
      return TransferableTypedData.fromList([data.asTypedList(count)]);
    } finally {
      if (owner != ffi.nullptr) api.audioDestroy(owner);
      arena.releaseAll();
    }
  }

  void dispose() {
    final oldAsr = asr;
    final oldTts = tts;
    asr = ffi.nullptr;
    tts = ffi.nullptr;
    if (oldAsr != ffi.nullptr) api.asrDestroy(oldAsr);
    if (oldTts != ffi.nullptr) api.ttsDestroy(oldTts);
  }
}

Never _badResult(String message) =>
    throw AudioNativeException(AudioErrorCode.nativeInternal, message);

ffi.Pointer<Utf8> _nativeString(Arena arena, String? text) =>
    text == null || text.isEmpty
    ? ffi.nullptr
    : text.toNativeUtf8(allocator: arena);

void _checkStatus(int status, ffi.Pointer<_NativeError> error) {
  if (status == 0) return;
  final bytes = <int>[];
  for (var i = 0; i < 512; i++) {
    final value = error.ref.message[i] & 0xff;
    if (value == 0) break;
    bytes.add(value);
  }
  final code = switch (status) {
    1 => AudioErrorCode.invalidArgument,
    2 => AudioErrorCode.abiMismatch,
    3 => AudioErrorCode.modelLoadFailed,
    4 => AudioErrorCode.inferenceFailed,
    5 => AudioErrorCode.outOfMemory,
    _ => AudioErrorCode.nativeInternal,
  };
  throw AudioNativeException(
    code,
    bytes.isEmpty
        ? 'Native audio call failed with status $status.'
        : utf8.decode(bytes, allowMalformed: true),
    nativeStatus: status,
  );
}

ffi.DynamicLibrary _openAudioLibrary(String? path) {
  try {
    if (path != null) return ffi.DynamicLibrary.open(path);
    if (Platform.isIOS || Platform.isMacOS) return ffi.DynamicLibrary.process();
    if (Platform.isAndroid || Platform.isLinux) {
      return ffi.DynamicLibrary.open('libstt_tts_audio.so');
    }
    if (Platform.isWindows) return ffi.DynamicLibrary.open('stt_tts_audio.dll');
    throw UnsupportedError(
      'Native audio supports Android, iOS, macOS, Linux and Windows.',
    );
  } catch (error) {
    throw AudioNativeException(AudioErrorCode.libraryLoadFailed, '$error');
  }
}

// Narrow PROJECT ABI only; no manually reconstructed sherpa structs appear here.
// Release gate: regenerate these declarations with ffigen from the bundled
// native/include/stt_tts_audio.h and compare size/offsets on every target ABI.
final class _AsrHandle extends ffi.Opaque {}

final class _TtsHandle extends ffi.Opaque {}

final class _TextHandle extends ffi.Opaque {}

final class _AudioHandle extends ffi.Opaque {}

final class _NativeError extends ffi.Struct {
  @ffi.Int32()
  external int code;
  @ffi.Array(512)
  external ffi.Array<ffi.Char> message;
}

final class _NativeAsrConfig extends ffi.Struct {
  @ffi.Uint32()
  external int structSize;
  @ffi.Uint32()
  external int abiVersion;
  @ffi.Int32()
  external int family;
  @ffi.Int32()
  external int numThreads;
  @ffi.Int32()
  external int featureDim;
  external ffi.Pointer<Utf8> encoderPath;
  external ffi.Pointer<Utf8> decoderPath;
  external ffi.Pointer<Utf8> joinerPath;
  external ffi.Pointer<Utf8> modelPath;
  external ffi.Pointer<Utf8> tokensPath;
  external ffi.Pointer<Utf8> language;
}

final class _NativeTtsConfig extends ffi.Struct {
  @ffi.Uint32()
  external int structSize;
  @ffi.Uint32()
  external int abiVersion;
  @ffi.Int32()
  external int numThreads;
  external ffi.Pointer<Utf8> modelPath;
  external ffi.Pointer<Utf8> tokensPath;
  external ffi.Pointer<Utf8> lexiconPath;
  external ffi.Pointer<Utf8> espeakDataDir;
  external ffi.Pointer<Utf8> ruleFsts;
  external ffi.Pointer<Utf8> ruleFars;
  @ffi.Float()
  external double noiseScale;
  @ffi.Float()
  external double noiseScaleW;
  @ffi.Float()
  external double lengthScale;
}

typedef _VersionN = ffi.Uint32 Function();
typedef _VersionD = int Function();
typedef _AsrCreateN = ffi.Int32 Function(
  ffi.Pointer<_NativeAsrConfig>,
  ffi.Pointer<ffi.Pointer<_AsrHandle>>,
  ffi.Pointer<_NativeError>,
);
typedef _AsrCreateD = int Function(
  ffi.Pointer<_NativeAsrConfig>,
  ffi.Pointer<ffi.Pointer<_AsrHandle>>,
  ffi.Pointer<_NativeError>,
);
typedef _AsrRunN = ffi.Int32 Function(
  ffi.Pointer<_AsrHandle>,
  ffi.Pointer<ffi.Float>,
  ffi.Int32,
  ffi.Pointer<ffi.Pointer<_TextHandle>>,
  ffi.Pointer<_NativeError>,
);
typedef _AsrRunD = int Function(
  ffi.Pointer<_AsrHandle>,
  ffi.Pointer<ffi.Float>,
  int,
  ffi.Pointer<ffi.Pointer<_TextHandle>>,
  ffi.Pointer<_NativeError>,
);
typedef _AsrDestroyN = ffi.Void Function(ffi.Pointer<_AsrHandle>);
typedef _AsrDestroyD = void Function(ffi.Pointer<_AsrHandle>);
typedef _TextData = ffi.Pointer<Utf8> Function(ffi.Pointer<_TextHandle>);
typedef _TextSizeN = ffi.Int32 Function(ffi.Pointer<_TextHandle>);
typedef _TextSizeD = int Function(ffi.Pointer<_TextHandle>);
typedef _TextDestroyN = ffi.Void Function(ffi.Pointer<_TextHandle>);
typedef _TextDestroyD = void Function(ffi.Pointer<_TextHandle>);
typedef _TtsCreateN = ffi.Int32 Function(
  ffi.Pointer<_NativeTtsConfig>,
  ffi.Pointer<ffi.Pointer<_TtsHandle>>,
  ffi.Pointer<_NativeError>,
);
typedef _TtsCreateD = int Function(
  ffi.Pointer<_NativeTtsConfig>,
  ffi.Pointer<ffi.Pointer<_TtsHandle>>,
  ffi.Pointer<_NativeError>,
);
typedef _TtsIntN = ffi.Int32 Function(ffi.Pointer<_TtsHandle>);
typedef _TtsIntD = int Function(ffi.Pointer<_TtsHandle>);
typedef _TtsRunN = ffi.Int32 Function(
  ffi.Pointer<_TtsHandle>,
  ffi.Pointer<Utf8>,
  ffi.Int32,
  ffi.Int32,
  ffi.Float,
  ffi.Pointer<ffi.Pointer<_AudioHandle>>,
  ffi.Pointer<_NativeError>,
);
typedef _TtsRunD = int Function(
  ffi.Pointer<_TtsHandle>,
  ffi.Pointer<Utf8>,
  int,
  int,
  double,
  ffi.Pointer<ffi.Pointer<_AudioHandle>>,
  ffi.Pointer<_NativeError>,
);
typedef _TtsDestroyN = ffi.Void Function(ffi.Pointer<_TtsHandle>);
typedef _TtsDestroyD = void Function(ffi.Pointer<_TtsHandle>);
typedef _AudioSamples = ffi.Pointer<ffi.Float> Function(
  ffi.Pointer<_AudioHandle>,
);
typedef _AudioIntN = ffi.Int32 Function(ffi.Pointer<_AudioHandle>);
typedef _AudioIntD = int Function(ffi.Pointer<_AudioHandle>);
typedef _AudioDestroyN = ffi.Void Function(ffi.Pointer<_AudioHandle>);
typedef _AudioDestroyD = void Function(ffi.Pointer<_AudioHandle>);

final class _AudioBindings {
  // Resolve every required symbol before allocating a native owner. A missing
  // destructor symbol must fail initialization, never a cleanup path.
  _AudioBindings(ffi.DynamicLibrary library)
    : abiVersion = library.lookupFunction<_VersionN, _VersionD>(
        'stt_tts_audio_abi_version',
      ),
      asrCreate = library.lookupFunction<_AsrCreateN, _AsrCreateD>(
        'stt_tts_asr_create',
      ),
      asrTranscribe = library.lookupFunction<_AsrRunN, _AsrRunD>(
        'stt_tts_asr_transcribe',
      ),
      asrDestroy = library.lookupFunction<_AsrDestroyN, _AsrDestroyD>(
        'stt_tts_asr_destroy',
      ),
      textData = library.lookupFunction<_TextData, _TextData>(
        'stt_tts_text_data',
      ),
      textSize = library.lookupFunction<_TextSizeN, _TextSizeD>(
        'stt_tts_text_size',
      ),
      textDestroy = library.lookupFunction<_TextDestroyN, _TextDestroyD>(
        'stt_tts_text_destroy',
      ),
      ttsCreate = library.lookupFunction<_TtsCreateN, _TtsCreateD>(
        'stt_tts_tts_create',
      ),
      ttsSampleRate = library.lookupFunction<_TtsIntN, _TtsIntD>(
        'stt_tts_tts_sample_rate',
      ),
      ttsNumSpeakers = library.lookupFunction<_TtsIntN, _TtsIntD>(
        'stt_tts_tts_num_speakers',
      ),
      ttsSynthesize = library.lookupFunction<_TtsRunN, _TtsRunD>(
        'stt_tts_tts_synthesize',
      ),
      ttsDestroy = library.lookupFunction<_TtsDestroyN, _TtsDestroyD>(
        'stt_tts_tts_destroy',
      ),
      audioSamples = library.lookupFunction<_AudioSamples, _AudioSamples>(
        'stt_tts_audio_samples',
      ),
      audioSampleCount = library.lookupFunction<_AudioIntN, _AudioIntD>(
        'stt_tts_audio_sample_count',
      ),
      audioSampleRate = library.lookupFunction<_AudioIntN, _AudioIntD>(
        'stt_tts_audio_sample_rate',
      ),
      audioDestroy = library.lookupFunction<_AudioDestroyN, _AudioDestroyD>(
        'stt_tts_audio_destroy',
      );

  final _VersionD abiVersion;
  final _AsrCreateD asrCreate;
  final _AsrRunD asrTranscribe;
  final _AsrDestroyD asrDestroy;
  final _TextData textData;
  final _TextSizeD textSize;
  final _TextDestroyD textDestroy;
  final _TtsCreateD ttsCreate;
  final _TtsIntD ttsSampleRate;
  final _TtsIntD ttsNumSpeakers;
  final _TtsRunD ttsSynthesize;
  final _TtsDestroyD ttsDestroy;
  final _AudioSamples audioSamples;
  final _AudioIntD audioSampleCount;
  final _AudioIntD audioSampleRate;
  final _AudioDestroyD audioDestroy;
}

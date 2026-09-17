library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:stt_tts/brain.dart';

/// Only applications that select this adapter resolve or package its native SDK.
/// The callback supplies a user-owned key at runtime; no key belongs in assets,
/// compile-time defines, source code, logs, or a distributed application binary.
final class OpenAiCloudBrain implements CloudBrain {
  OpenAiCloudBrain({
    required this._apiKeyProvider,
    required this.model,
    this.maxCompletionTokens = 256,
    this.nativeLibraryPath,
  });

  final FutureOr<String?> Function() _apiKeyProvider;
  final String model;
  final int maxCompletionTokens;

  /// An application-controlled absolute artifact path, or platform loader default.
  final String? nativeLibraryPath;
  Future<_Worker>? _starting;
  _Worker? _worker;
  String? _turnKey;
  bool _disposed = false;
  Future<void>? _disposeFuture;
  bool _busy = false;
  int _epoch = 0;

  @override
  String get id => 'openai';

  Future<_Worker> _ensureWorker() async {
    if (_disposed) {
      throw BrainException(BrainFailureCode.disposed, providerId: id);
    }
    final existing = _worker;
    if (existing != null && !existing._closed) return existing;
    if (existing != null) {
      _worker = null;
      _starting = null;
    }
    final pending = _starting ??= _Worker.spawn(nativeLibraryPath);
    try {
      final worker = await pending;
      _worker = worker;
      return worker;
    } on Object {
      _starting = null;
      throw BrainException(BrainFailureCode.unavailable, providerId: id);
    }
  }

  @override
  Future<CloudReadiness> validateCredentials() async {
    _turnKey = null;
    if (_disposed) {
      return const CloudReadiness.unavailable(BrainFailureCode.disposed);
    }
    if (_busy) return const CloudReadiness.unavailable(BrainFailureCode.busy);
    if (model.isEmpty ||
        model.length > 128 ||
        model.codeUnits.any((v) => v < 33 || v > 126) ||
        maxCompletionTokens < 1 ||
        maxCompletionTokens > 4096) {
      return const CloudReadiness.unavailable(BrainFailureCode.configuration);
    }
    final attempt = _epoch;
    String? key;
    try {
      key = await _apiKeyProvider();
    } on Object {
      return const CloudReadiness.unavailable(BrainFailureCode.authentication);
    }
    if (key == null || key.isEmpty) {
      return const CloudReadiness.unavailable(
        BrainFailureCode.missingCredentials,
      );
    }
    // Opaque secret: shape validation cannot establish identity, validity or scope.
    // No prefix or rigid length is treated as evidence of remote authorization.
    if (key.length > 4096 || key.codeUnits.any((v) => v < 33 || v > 126)) {
      return const CloudReadiness.unavailable(
        BrainFailureCode.malformedCredentials,
      );
    }
    try {
      await _ensureWorker();
    } on Object {
      return const CloudReadiness.unavailable(BrainFailureCode.unavailable);
    }
    if (_disposed || attempt != _epoch) {
      return const CloudReadiness.unavailable(BrainFailureCode.cancelled);
    }
    _turnKey = key;
    // Actual authentication is the inference request; there is no extra probe RTT.
    return const CloudReadiness.ready();
  }

  @override
  Stream<String> generate(String prompt) async* {
    if (_disposed) {
      throw BrainException(BrainFailureCode.disposed, providerId: id);
    }
    if (_busy) throw BrainException(BrainFailureCode.busy, providerId: id);
    if (prompt.length > 64 * 1024 ||
        prompt.trim().isEmpty ||
        !_isWellFormedUtf16(prompt) ||
        utf8.encode(prompt).length > 64 * 1024) {
      throw BrainException(BrainFailureCode.invalidPrompt, providerId: id);
    }
    final key = _turnKey;
    _turnKey = null;
    if (key == null) {
      throw BrainException(BrainFailureCode.missingCredentials, providerId: id);
    }
    _busy = true;
    final turn = _epoch;
    _Worker? owner;
    try {
      owner = await _ensureWorker();
      if (turn != _epoch || _disposed) return;
      await owner.call('start', <String, Object>{
        'api_key': key,
        'model': model,
        'prompt': prompt,
        'max_completion_tokens': maxCompletionTokens,
      });
      while (turn == _epoch && !_disposed) {
        // Pull exactly one event. A paused consumer stops Dart and native queues
        // from growing: native Tokio mpsc applies backpressure at 16 x 4 KiB.
        final result = await owner.call('next');
        if (turn != _epoch || _disposed) return;
        final event = result[0] as int;
        if (event == 2) return;
        if (event >= 100) {
          throw BrainException(_failure(event - 100), providerId: id);
        }
        if (event != 1 || result.length != 2 || result[1] is! String) {
          throw BrainException(BrainFailureCode.protocol, providerId: id);
        }
        yield result[1] as String;
      }
    } on BrainException {
      rethrow;
    } on Object {
      throw BrainException(BrainFailureCode.unavailable, providerId: id);
    } finally {
      if (owner != null && !_disposed) {
        try {
          await owner.call('cancel');
        } on Object {
          // Preserve the original typed stream failure for the fallback router.
        }
      }
      _busy = false;
    }
  }

  @override
  Future<void> cancel() async {
    ++_epoch; // Suppress late worker results before waiting for native cleanup.
    _turnKey = null;
    final starting = _starting;
    if (starting == null) return;
    try {
      final worker = await starting;
      await worker.call('cancel');
    } on Object {
      // Worker failure is already surfaced by its pending stream request.
    }
  }

  @override
  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    ++_epoch;
    _turnKey = null;
    final starting = _starting;
    if (starting != null) {
      try {
        await (await starting).dispose();
      } on Object {
        // A failed startup closes its response port and creates no usable handle.
      }
    }
    _starting = null;
    _worker = null;
  }
}

// JSON decoders require Unicode scalar values. Reject unpaired UTF-16
// surrogates instead of accepting UTF-8 replacement characters in one boundary
// and failing the Rust JSON parse at a later, differently classified boundary.
bool _isWellFormedUtf16(String value) {
  for (var index = 0; index < value.length; index++) {
    final unit = value.codeUnitAt(index);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (++index == value.length) return false;
      final trail = value.codeUnitAt(index);
      if (trail < 0xdc00 || trail > 0xdfff) return false;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      return false;
    }
  }
  return true;
}

BrainFailureCode _failure(int value) => switch (value) {
  1 => BrainFailureCode.authentication,
  2 => BrainFailureCode.permissionDenied,
  3 => BrainFailureCode.network,
  4 => BrainFailureCode.timeout,
  5 => BrainFailureCode.rateLimited,
  6 => BrainFailureCode.unavailable,
  7 => BrainFailureCode.configuration,
  8 => BrainFailureCode.contentRefused,
  9 => BrainFailureCode.protocol,
  10 => BrainFailureCode.resourceLimit,
  11 => BrainFailureCode.cancelled,
  _ => BrainFailureCode.internal,
};

final class _Worker {
  _Worker._(this._responses);
  final ReceivePort _responses;
  final Completer<SendPort> _ready = Completer<SendPort>();
  final Map<int, Completer<List<Object?>>> _pending = {};
  int _serial = 0;
  bool _closed = false;
  SendPort? _commands;

  static Future<_Worker> spawn(String? path) async {
    final worker = _Worker._(ReceivePort());
    worker._responses.listen(worker._receive);
    try {
      final started = await Future.wait<Object?>([
        Isolate.spawn<List<Object?>>(
          _workerMain,
          <Object?>[worker._responses.sendPort, path],
          onError: worker._responses.sendPort,
          onExit: worker._responses.sendPort,
          errorsAreFatal: true,
          debugName: 'stt_tts_openai_ffi',
        ),
        worker._ready.future,
      ], eagerError: true);
      worker._commands = started[1] as SendPort;
      return worker;
    } on Object {
      worker._closed = true;
      worker._responses.close();
      rethrow;
    }
  }

  void _receive(Object? message) {
    if (message is! List || message.length < 2 || message[0] is! int) {
      _fail();
      return;
    }
    final serial = message[0] as int;
    if (serial == 0) {
      if (message[1] is SendPort) {
        if (!_ready.isCompleted) _ready.complete(message[1] as SendPort);
      } else {
        _fail();
      }
      return;
    }
    final pending = _pending.remove(serial);
    if (pending == null) return;
    if (message[1] == true && message.length == 3 && message[2] is List) {
      pending.complete((message[2] as List).cast<Object?>());
    } else {
      pending.completeError(
        BrainException(BrainFailureCode.unavailable, providerId: 'openai'),
      );
    }
  }

  void _fail() {
    final error = BrainException(
      BrainFailureCode.unavailable,
      providerId: 'openai',
    );
    if (!_ready.isCompleted) _ready.completeError(error);
    for (final pending in _pending.values) {
      pending.completeError(error);
    }
    _pending.clear();
    _closed = true;
    _responses.close();
  }

  Future<List<Object?>> call(String command, [Object? data]) {
    if (_closed || _commands == null) {
      return Future.error(
        BrainException(BrainFailureCode.unavailable, providerId: 'openai'),
      );
    }
    final serial = ++_serial;
    final response = Completer<List<Object?>>();
    _pending[serial] = response;
    _commands!.send(<Object?>[serial, command, data]);
    return response.future;
  }

  Future<void> dispose() async {
    if (_closed) return;
    try {
      await call('dispose');
    } finally {
      _closed = true;
      for (final pending in _pending.values) {
        pending.completeError(
          BrainException(BrainFailureCode.cancelled, providerId: 'openai'),
        );
      }
      _pending.clear();
      _responses.close();
    }
  }
}

@pragma('vm:entry-point')
void _workerMain(List<Object?> initial) {
  final responses = initial[0] as SendPort;
  final commands = ReceivePort();
  try {
    final owner = _NativeOwner(initial[1] as String?);
    commands.listen((Object? message) {
      if (message is! List || message.length != 3 || message[0] is! int) return;
      final serial = message[0] as int;
      final command = message[1] as String;
      Future<void> dispatch() async {
        try {
          final result = await owner.execute(command, message[2]);
          responses.send(<Object?>[serial, true, result]);
        } on Object {
          // Do not transport native exceptions, prompts, keys or HTTP error bodies.
          responses.send(<Object?>[serial, false]);
        } finally {
          if (command == 'dispose') commands.close();
        }
      }

      unawaited(dispatch());
    });
    responses.send(<Object?>[0, commands.sendPort]);
  } on Object {
    commands.close();
    responses.send(<Object?>[0, false]);
  }
}

typedef _CreateNative = ffi.Pointer<ffi.Void> Function();
typedef _CreateDart = ffi.Pointer<ffi.Void> Function();
typedef _StartNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Uint8>,
  ffi.Size,
);
typedef _StartDart = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Uint8>,
  int,
);
typedef _PollNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Uint8>,
  ffi.Size,
  ffi.Pointer<ffi.Size>,
  ffi.Pointer<ffi.Uint32>,
);
typedef _PollDart = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Uint8>,
  int,
  ffi.Pointer<ffi.Size>,
  ffi.Pointer<ffi.Uint32>,
);
typedef _CancelNative = ffi.Int32 Function(ffi.Pointer<ffi.Void>);
typedef _CancelDart = int Function(ffi.Pointer<ffi.Void>);
typedef _DestroyNative = ffi.Void Function(ffi.Pointer<ffi.Void>);
typedef _DestroyDart = void Function(ffi.Pointer<ffi.Void>);

final class _NativeOwner {
  _NativeOwner(String? path) {
    final ffi.DynamicLibrary library;
    if (path != null) {
      if (!File(path).isAbsolute) {
        throw const FormatException('absolute native path required');
      }
      library = ffi.DynamicLibrary.open(path);
    } else if (Platform.isIOS || Platform.isMacOS) {
      library = ffi.DynamicLibrary.process();
    } else {
      library = ffi.DynamicLibrary.open(
        Platform.isWindows ? 'stt_tts_openai.dll' : 'libstt_tts_openai.so',
      );
    }
    final abi = library.lookupFunction<ffi.Uint32 Function(), int Function()>(
      'stt_openai_abi_version',
    );
    if (abi() != 1) throw const FormatException('native ABI mismatch');
    _start = library.lookupFunction<_StartNative, _StartDart>(
      'stt_openai_start',
    );
    _poll = library.lookupFunction<_PollNative, _PollDart>('stt_openai_poll');
    _cancel = library.lookupFunction<_CancelNative, _CancelDart>(
      'stt_openai_cancel',
    );
    _destroy = library.lookupFunction<_DestroyNative, _DestroyDart>(
      'stt_openai_destroy',
    );
    _handle = library.lookupFunction<_CreateNative, _CreateDart>(
      'stt_openai_create',
    )();
    if (_handle == ffi.nullptr) throw StateError('native runtime unavailable');
    try {
      _buffer = calloc<ffi.Uint8>(4096);
      _written = calloc<ffi.Size>();
      _event = calloc<ffi.Uint32>();
    } on Object {
      dispose();
      rethrow;
    }
  }

  late final _StartDart _start;
  late final _PollDart _poll;
  late final _CancelDart _cancel;
  late final _DestroyDart _destroy;
  ffi.Pointer<ffi.Void> _handle = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> _buffer = ffi.nullptr;
  ffi.Pointer<ffi.Size> _written = ffi.nullptr;
  ffi.Pointer<ffi.Uint32> _event = ffi.nullptr;
  bool _pulling = false;
  int _generation = 0;

  Future<List<Object?>> execute(String command, Object? data) async {
    if (command == 'dispose') {
      dispose();
      return const [];
    }
    if (_handle == ffi.nullptr) throw StateError('disposed');
    switch (command) {
      case 'start':
        final encoded = utf8.encode(jsonEncode(data));
        final bytes = calloc<ffi.Uint8>(encoded.length);
        try {
          bytes.asTypedList(encoded.length).setAll(0, encoded);
          if (_start(_handle, bytes, encoded.length) != 0) {
            throw StateError('request rejected');
          }
          ++_generation;
        } finally {
          bytes.asTypedList(encoded.length).fillRange(0, encoded.length, 0);
          encoded.fillRange(0, encoded.length, 0);
          calloc.free(bytes);
        }
        return const [];
      case 'cancel':
        ++_generation;
        if (_cancel(_handle) != 0) throw StateError('cancel failed');
        return const [];
      case 'next':
        if (_pulling) throw StateError('concurrent pull');
        _pulling = true;
        final generation = _generation;
        try {
          while (_handle != ffi.nullptr && generation == _generation) {
            if (_poll(_handle, _buffer, 4096, _written, _event) != 0) {
              throw StateError('poll failed');
            }
            if (_written.value > 4096) {
              throw StateError('native length invalid');
            }
            if (_event.value == 1) {
              return [1, utf8.decode(_buffer.asTypedList(_written.value))];
            }
            if (_event.value != 0) return [_event.value];
            await Future<void>.delayed(const Duration(milliseconds: 8));
          }
          return const [111];
        } finally {
          _pulling = false;
        }
      default:
        throw ArgumentError('unknown command');
    }
  }

  void dispose() {
    ++_generation;
    final handle = _handle;
    _handle = ffi.nullptr;
    if (handle != ffi.nullptr) _destroy(handle);
    if (_buffer != ffi.nullptr) calloc.free(_buffer);
    if (_written != ffi.nullptr) calloc.free(_written);
    if (_event != ffi.nullptr) calloc.free(_event);
    _buffer = ffi.nullptr;
    _written = ffi.nullptr;
    _event = ffi.nullptr;
  }
}

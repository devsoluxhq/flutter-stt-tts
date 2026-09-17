import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show DartPluginRegistrant, RootIsolateToken;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_gemma/core/registry/runtime_config.dart';
import 'package:flutter_gemma/flutter_gemma.dart';
import 'package:flutter_gemma_litertlm/flutter_gemma_litertlm.dart';
import 'package:path/path.dart' as path;

/// Immutable settings for one loaded, text-only LiteRT-LM model.
///
/// The model must already be downloaded, integrity-checked, and installed at
/// an app-owned absolute path. [modelType] must match the model's tokenizer and
/// chat template; changing a filename does not convert a model to LiteRT-LM.
final class GemmaBrainConfig {
  const GemmaBrainConfig({
    required this.modelPath,
    this.modelType = ModelType.qwen3,
    this.preferredBackend = PreferredBackend.cpu,
    this.contextTokens = 2048,
    this.maxOutputTokens = 256,
    this.maxPromptBytes = 16384,
    this.maxResponseCodeUnits = 16384,
    this.temperature = 0.6,
    this.systemInstruction =
        'Answer concisely in the language of the user. '
        'Write natural sentences suitable for speech. '
        'Return only the answer without reasoning, markup, or tool calls.',
  });

  final String modelPath;
  final ModelType modelType;
  final PreferredBackend preferredBackend;
  final int contextTokens;
  final int maxOutputTokens;
  final int maxPromptBytes;
  final int maxResponseCodeUnits;
  final double temperature;
  final String systemInstruction;

  void _validate() {
    if (!path.isAbsolute(modelPath) ||
        !modelPath.toLowerCase().endsWith('.litertlm') ||
        modelPath.contains('\u0000') ||
        contextTokens < 1024 ||
        maxOutputTokens < 1 ||
        maxOutputTokens + _templateReserve >= contextTokens ||
        maxPromptBytes < 1 ||
        maxResponseCodeUnits < 1 ||
        systemInstruction.length > maxPromptBytes ||
        utf8.encode(systemInstruction).length > maxPromptBytes ||
        !temperature.isFinite ||
        temperature < 0 ||
        temperature > 2) {
      throw const GemmaBrainException(
        GemmaBrainErrorCode.invalidConfiguration,
        'Require an absolute .litertlm path and valid context/output limits.',
      );
    }
  }
}

enum GemmaBrainErrorCode {
  invalidConfiguration,
  missingModel,
  contextExceeded,
  responseTooLarge,
  busy,
  disposed,
  inferenceFailed,
  workerFailed,
  cleanupFailed,
}

final class GemmaBrainException implements Exception {
  const GemmaBrainException(this.code, this.message, {this.detail});

  final GemmaBrainErrorCode code;
  final String message;
  final String? detail;

  @override
  String toString() => 'GemmaBrainException(${code.name}): $message';
}

const int _templateReserve = 128;

/// Owns a persistent worker isolate, one native model, and at most one turn.
///
/// Call [open] from the Flutter root isolate. Model registration/provisioning
/// stays there because it uses Flutter plugins. The worker owns inference,
/// prompt token counting, response filtering, session closure and model closure.
/// No native pointer or model handle crosses an isolate boundary.
///
/// A turn uses a fresh conversation. The caller supplies any bounded dialogue
/// history explicitly in the prompt. Retaining a model does not retain a turn's
/// KV cache. [cancel] and [dispose] wait for native generation to drain; neither
/// kills the worker while native code owns callbacks or model memory.
final class GemmaBrain {
  GemmaBrain._(this.config) {
    _incoming = ReceivePort();
    _subscription = _incoming.listen(_receive);
  }

  final GemmaBrainConfig config;
  late final ReceivePort _incoming;
  late final StreamSubscription<Object?> _subscription;
  final Completer<void> _ready = Completer<void>();
  final Completer<void> _exited = Completer<void>();
  final Map<int, Completer<void>> _requests = {};
  SendPort? _commands;
  _Generation? _active;
  int _sequence = 0;
  bool _disposing = false;
  GemmaBrainException? _failure;
  Future<void>? _disposeFuture;
  Future<void>? _cancelFuture;
  int? _disposeRequestId;
  bool _modelDisposeAcknowledged = false;
  PreferredBackend? _activeBackend;
  int _actualContextTokens = 0;

  PreferredBackend? get activeBackend => _activeBackend;
  int get actualContextTokens => _actualContextTokens;

  /// Reflects the worker owner, including fatal protocol and cleanup failures.
  /// A previously loaded model is not sufficient evidence of current readiness.
  bool get isReady =>
      _ready.isCompleted &&
      _commands != null &&
      !_disposing &&
      !_exited.isCompleted &&
      _failure == null;

  bool get isFullyDisposed => _modelDisposeAcknowledged && _exited.isCompleted;

  static Future<void>? _bootstrap;

  static Future<void> _initialize() async {
    final initialization = _bootstrap ??= FlutterGemma.initialize(
      // This is the exported 1.6.4 symbol. LiteRtEngine does not exist.
      inferenceEngines: const [LiteRtLmEngine()],
    );
    try {
      await initialization;
    } catch (_) {
      if (identical(_bootstrap, initialization)) _bootstrap = null;
      rethrow;
    }
  }

  static Future<GemmaBrain> open(GemmaBrainConfig config) async {
    config._validate();
    WidgetsFlutterBinding.ensureInitialized();
    final rootToken = RootIsolateToken.instance;
    if (rootToken == null) {
      throw const GemmaBrainException(
        GemmaBrainErrorCode.invalidConfiguration,
        'GemmaBrain.open must be called from the Flutter root isolate.',
      );
    }
    final modelFile = File(config.modelPath);
    if (!await modelFile.exists() || await modelFile.length() == 0) {
      throw const GemmaBrainException(
        GemmaBrainErrorCode.missingModel,
        'The configured .litertlm model is missing or empty.',
      );
    }
    await _initialize();
    final installation = await FlutterGemma.installModel(
      modelType: config.modelType,
      fileType: ModelFileType.litertlm,
    ).fromFile(config.modelPath).install();

    final brain = GemmaBrain._(config);
    // A fast worker failure can arrive before Isolate.spawn completes.
    // Mark this future handled now; awaiting it below still propagates errors.
    brain._ready.future.ignore();
    try {
      // Retaining a kill handle would invite unsafe teardown during native
      // callbacks. Lifetime is controlled exclusively by the dispose command.
      await Isolate.spawn<_WorkerStart>(
        _gemmaWorkerMain,
        _WorkerStart(
          brain._incoming.sendPort,
          rootToken,
          installation.spec,
          config,
        ),
        onError: brain._incoming.sendPort,
        onExit: brain._incoming.sendPort,
        errorsAreFatal: true,
        debugName: 'stt_tts.llm',
      );
    } catch (error) {
      await brain._subscription.cancel();
      brain._incoming.close();
      throw GemmaBrainException(
        GemmaBrainErrorCode.workerFailed,
        'Could not start the LLM worker.',
        detail: error.toString(),
      );
    }
    try {
      await brain._ready.future;
      return brain;
    } catch (_) {
      await brain._exited.future;
      await brain._subscription.cancel();
      brain._incoming.close();
      rethrow;
    }
  }

  /// Starts a turn immediately and returns a single-subscription text stream.
  ///
  /// Native output is capped by maxOutputTokens; the secondary character cap
  /// limits buffering when a consumer pauses. Native decoding cannot be paused
  /// by a Dart subscription; cancellation is the supported interruption path.
  Stream<String> generate(String prompt) {
    _checkUsable();
    if (_active != null || _cancelFuture != null || _requests.isNotEmpty) {
      throw const GemmaBrainException(
        GemmaBrainErrorCode.busy,
        'A generation is already active. Await cancel before another turn.',
      );
    }
    if (prompt.trim().isEmpty || prompt.length > config.maxPromptBytes) {
      throw const GemmaBrainException(
        GemmaBrainErrorCode.invalidConfiguration,
        'The prompt must be non-empty and within the configured size limit.',
      );
    }
    final generation = _Generation(++_sequence);
    _active = generation;
    generation.output.onCancel = () async {
      if (identical(_active, generation)) await cancel();
    };
    _commands!.send(_GenerateCommand(generation.id, prompt));
    return generation.output.stream;
  }

  /// Suppresses further text immediately, then drains and closes the turn.
  Future<void> cancel() {
    if (_disposing) {
      return _disposeFuture ?? Future<void>.value();
    }
    _checkUsable();
    return _cancelFuture ??= _cancel().whenComplete(() {
      _cancelFuture = null;
    });
  }

  Future<void> _cancel() async {
    final generation = _active;
    if (generation == null) return;
    generation.cancelled = true;
    final requestId = ++_sequence;
    final completion = Completer<void>();
    _requests[requestId] = completion;
    _commands!.send(_CancelCommand(requestId, generation.id));
    await completion.future;
  }

  /// Idempotently disposes the native model after the current turn drains.
  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    _disposing = true;
    _active?.cancelled = true;
    try {
      // A protocol/session failure can leave the command loop alive. It still
      // owns native memory and must receive shutdown even when _failure is set.
      if (!_exited.isCompleted && _commands != null) {
        final requestId = ++_sequence;
        _disposeRequestId = requestId;
        final completion = Completer<void>();
        _requests[requestId] = completion;
        _commands!.send(_DisposeCommand(requestId));
        await Future.any<void>([
          completion.future,
          _exited.future.then((_) {
            if (!_modelDisposeAcknowledged) {
              throw _failure ??
                  const GemmaBrainException(
                    GemmaBrainErrorCode.cleanupFailed,
                    'The LLM worker exited without acknowledging model disposal.',
                  );
            }
          }),
        ]);
      }
      if (!_modelDisposeAcknowledged) {
        throw _failure ??
            const GemmaBrainException(
              GemmaBrainErrorCode.cleanupFailed,
              'The LLM model did not acknowledge disposal.',
            );
      }
    } finally {
      await _exited.future;
      await _subscription.cancel();
      _incoming.close();
    }
  }

  void _checkUsable() {
    if (_disposing) {
      throw const GemmaBrainException(
        GemmaBrainErrorCode.disposed,
        'The LLM is disposing or has been disposed.',
      );
    }
    if (_failure case final failure?) throw failure;
  }

  void _receive(Object? message) {
    switch (message) {
      case _ReadyReply(:final commands, :final backend, :final contextTokens):
        _commands = commands;
        _activeBackend = backend;
        _actualContextTokens = contextTokens;
        if (!_ready.isCompleted) _ready.complete();
      case _TokenReply(:final turnId, :final text):
        final active = _active;
        if (active != null && active.id == turnId && !active.cancelled) {
          active.output.add(text);
        }
      case _ErrorReply(:final requestId, :final error):
        final request = _requests.remove(requestId);
        if (request != null) {
          request.completeError(error);
        } else if (_active case final active?) {
          if (active.id == requestId && !active.cancelled) {
            active.output.addError(error);
          }
        }
      case _DoneReply(:final turnId):
        final active = _active;
        if (active != null && active.id == turnId) {
          _active = null;
          unawaited(active.output.close());
        }
      case _AckReply(:final requestId):
        if (requestId == _disposeRequestId) {
          _modelDisposeAcknowledged = true;
        }
        _requests.remove(requestId)?.complete();
      case _FatalReply(:final error):
        _fail(error);
      case null:
        if (!_exited.isCompleted) _exited.complete();
        if (!_disposing || _requests.isNotEmpty) {
          _fail(
            _failure ??
                const GemmaBrainException(
                  GemmaBrainErrorCode.workerFailed,
                  'The LLM worker exited unexpectedly.',
                ),
          );
        }
      case List<Object?>():
        _fail(
          const GemmaBrainException(
            GemmaBrainErrorCode.workerFailed,
            'An uncaught error terminated the LLM worker.',
          ),
        );
      default:
        _fail(
          const GemmaBrainException(
            GemmaBrainErrorCode.workerFailed,
            'The LLM worker sent an invalid protocol message.',
          ),
        );
    }
  }

  void _fail(GemmaBrainException error) {
    _failure ??= error;
    if (!_ready.isCompleted) _ready.completeError(error);
    for (final request in _requests.values) {
      if (!request.isCompleted) request.completeError(error);
    }
    _requests.clear();
    final active = _active;
    _active = null;
    if (active != null) {
      if (!active.cancelled) active.output.addError(error);
      unawaited(active.output.close());
    }
  }
}

final class _Generation {
  _Generation(this.id);
  final int id;
  // Closed by GemmaBrain._receive(_DoneReply) or _fail on every terminal path.
  // ignore: close_sinks
  final StreamController<String> output = StreamController<String>();
  bool cancelled = false;
}

final class _WorkerStart {
  const _WorkerStart(this.replies, this.rootToken, this.spec, this.config);
  final SendPort replies;
  final RootIsolateToken rootToken;
  final InferenceModelSpec spec;
  final GemmaBrainConfig config;
}

final class _GenerateCommand {
  const _GenerateCommand(this.id, this.prompt);
  final int id;
  final String prompt;
}

final class _CancelCommand {
  const _CancelCommand(this.id, this.turnId);
  final int id;
  final int turnId;
}

final class _DisposeCommand {
  const _DisposeCommand(this.id);
  final int id;
}

final class _ReadyReply {
  const _ReadyReply(this.commands, this.backend, this.contextTokens);
  final SendPort commands;
  final PreferredBackend? backend;
  final int contextTokens;
}

final class _TokenReply {
  const _TokenReply(this.turnId, this.text);
  final int turnId;
  final String text;
}

final class _ErrorReply {
  const _ErrorReply(this.requestId, this.error);
  final int requestId;
  final GemmaBrainException error;
}

final class _DoneReply {
  const _DoneReply(this.turnId);
  final int turnId;
}

final class _AckReply {
  const _AckReply(this.requestId);
  final int requestId;
}

final class _FatalReply {
  const _FatalReply(this.error);
  final GemmaBrainException error;
}

@pragma('vm:entry-point')
Future<void> _gemmaWorkerMain(_WorkerStart start) async {
  final commands = ReceivePort();
  InferenceModel? model;
  _GemmaWorker? worker;
  _DisposeCommand? disposal;
  try {
    BackgroundIsolateBinaryMessenger.ensureInitialized(start.rootToken);
    DartPluginRegistrant.ensureInitialized();
    FlutterGemma.logLevel = GemmaLogLevel.none;

    // Public engine-provider seam. Model-management plugins stay on the root
    // isolate; this isolate receives an immutable spec, never a native model.
    const engine = LiteRtLmEngine();
    final nativeModel = await engine.createModel(
      start.spec,
      RuntimeConfig(
        modelPath: start.config.modelPath,
        maxTokens: start.config.contextTokens,
        preferredBackend: start.config.preferredBackend,
        supportImage: false,
        supportAudio: false,
        enableSpeculativeDecoding: false,
        maxConcurrentSessions: 1,
      ),
    );
    model = nativeModel;
    final activeWorker = _GemmaWorker(nativeModel, start.config, start.replies);
    worker = activeWorker;
    start.replies.send(
      _ReadyReply(
        commands.sendPort,
        nativeModel.activeBackend,
        nativeModel.maxTokens,
      ),
    );
    await for (final command in commands) {
      switch (command) {
        case _GenerateCommand():
          activeWorker.generate(command);
        case _CancelCommand():
          unawaited(activeWorker.cancel(command));
        case _DisposeCommand():
          // The outer owner drains and closes exactly once before replying.
          disposal = command;
          return;
        default:
          throw StateError('Invalid LLM worker command.');
      }
    }
  } catch (error) {
    start.replies.send(
      _FatalReply(
        _asBrainError(
          error,
          'The LLM worker could not initialize or continue.',
        ),
      ),
    );
  } finally {
    // One ownership site closes the model on initialization failure, protocol
    // failure and explicit disposal. Never acknowledge before model.close.
    GemmaBrainException? cleanupFailure;
    try {
      await worker?.drainForShutdown();
    } catch (error) {
      cleanupFailure = GemmaBrainException(
        GemmaBrainErrorCode.cleanupFailed,
        'The LLM worker could not drain cleanly.',
        detail: error.toString(),
      );
    } finally {
      try {
        await model?.close();
      } catch (error) {
        cleanupFailure ??= GemmaBrainException(
          GemmaBrainErrorCode.cleanupFailed,
          'The LLM model could not close cleanly.',
          detail: error.toString(),
        );
      } finally {
        if (disposal case final request?) {
          if (cleanupFailure case final failure?) {
            start.replies.send(_ErrorReply(request.id, failure));
          } else {
            start.replies.send(_AckReply(request.id));
          }
        } else if (cleanupFailure case final failure?) {
          start.replies.send(_FatalReply(failure));
        }
        commands.close();
      }
    }
  }
}

final class _GemmaWorker {
  _GemmaWorker(this.model, this.config, this.replies);
  final InferenceModel model;
  final GemmaBrainConfig config;
  final SendPort replies;
  InferenceChat? _chat;
  Future<void>? _turn;
  Future<void>? _drain;
  int? _turnId;
  bool _cancelled = false;
  bool _disposing = false;

  void generate(_GenerateCommand command) {
    if (_turn != null || _drain != null || _disposing) {
      replies.send(
        _ErrorReply(
          command.id,
          const GemmaBrainException(
            GemmaBrainErrorCode.busy,
            'The native model is already processing a turn.',
          ),
        ),
      );
      replies.send(_DoneReply(command.id));
      return;
    }
    _turnId = command.id;
    _cancelled = false;
    final done = Completer<void>();
    _turn = done.future;
    unawaited(
      _generate(command).then((_) {
        _turn = null;
        _turnId = null;
        replies.send(_DoneReply(command.id));
        done.complete();
      }),
    );
  }

  Future<void> _generate(_GenerateCommand command) async {
    GemmaBrainException? outputError;
    try {
      if (utf8.encode(command.prompt).length > config.maxPromptBytes) {
        throw const GemmaBrainException(
          GemmaBrainErrorCode.invalidConfiguration,
          'The UTF-8 prompt exceeds the configured byte limit.',
        );
      }
      _chat = await model.createChat(
        temperature: config.temperature,
        topK: 40,
        topP: 0.9,
        tokenBuffer: _templateReserve,
        supportImage: false,
        supportAudio: false,
        supportsFunctionCalls: false,
        tools: const [],
        toolChoice: ToolChoice.none,
        isThinking: false,
        modelType: config.modelType,
        systemInstruction: config.systemInstruction,
        maxOutputTokens: config.maxOutputTokens,
      );
      if (_cancelled) return;
      final chat = _chat!;
      final inputTokens = await chat.session.sizeInTokens(
        '${config.systemInstruction}\n${command.prompt}',
      );
      if (inputTokens + config.maxOutputTokens + _templateReserve >
          model.maxTokens) {
        throw const GemmaBrainException(
          GemmaBrainErrorCode.contextExceeded,
          'The prompt and reserved reply do not fit the model context.',
        );
      }
      if (_cancelled) return;
      await chat.addQueryChunk(
        Message.text(text: command.prompt, isUser: true),
      );
      if (_cancelled) return;
      var codeUnits = 0;
      await for (final response in chat.generateChatResponseAsync()) {
        if (_cancelled) continue; // Keep draining to the native terminal event.
        if (response is TextResponse && response.token.isNotEmpty) {
          codeUnits += response.token.length;
          if (codeUnits > config.maxResponseCodeUnits) {
            outputError = const GemmaBrainException(
              GemmaBrainErrorCode.responseTooLarge,
              'The response exceeded the configured text buffer limit.',
            );
            _cancelled = true;
            try {
              await chat.stopGeneration();
            } catch (error) {
              // Preserve the buffer failure and keep consuming the stream.
              // A failed stop request must not skip the native terminal event.
              outputError = GemmaBrainException(
                GemmaBrainErrorCode.responseTooLarge,
                'The response exceeded the configured text buffer limit.',
                detail: 'Native cancellation failed: $error',
              );
            }
          } else {
            replies.send(_TokenReply(command.id, response.token));
          }
        }
        // Thinking and tool responses are never passed into speech.
      }
      if (outputError != null) throw outputError;
    } catch (error) {
      replies.send(
        _ErrorReply(
          command.id,
          outputError ?? _asBrainError(error, 'Local text generation failed.'),
        ),
      );
    } finally {
      try {
        await _chat?.close();
      } catch (error) {
        // A failed session release must revoke readiness even if the user
        // cancelled this turn and its ordinary output errors are suppressed.
        _disposing = true;
        replies.send(
          _FatalReply(
            GemmaBrainException(
              GemmaBrainErrorCode.cleanupFailed,
              'The LLM session could not close cleanly.',
              detail: error.toString(),
            ),
          ),
        );
      }
      _chat = null;
    }
  }

  Future<void> cancel(_CancelCommand command) async {
    try {
      if (_turnId == command.turnId) await _stopAndDrain();
      replies.send(_AckReply(command.id));
    } catch (error) {
      replies.send(
        _ErrorReply(
          command.id,
          _asBrainError(error, 'Could not cancel local generation.'),
        ),
      );
    }
  }

  Future<void> _stopAndDrain() =>
      _drain ??= _performStopAndDrain().whenComplete(() {
        _drain = null;
      });

  Future<void> _performStopAndDrain() async {
    _cancelled = true;
    final pendingTurn = _turn;
    try {
      await _chat?.stopGeneration();
    } finally {
      await pendingTurn;
    }
  }

  Future<void> drainForShutdown() {
    _disposing = true;
    return _stopAndDrain();
  }
}

GemmaBrainException _asBrainError(Object error, String message) =>
    error is GemmaBrainException
    ? error
    : GemmaBrainException(
        GemmaBrainErrorCode.inferenceFailed,
        message,
        detail: error.toString(),
      );

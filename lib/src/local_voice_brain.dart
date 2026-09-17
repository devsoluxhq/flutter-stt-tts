import 'dart:async';
import 'dart:typed_data';

import '../brain.dart';
import 'audio_native.dart';
import 'gemma_brain.dart';
import 'voice_turn_coordinator.dart';

export '../brain.dart';
export 'audio_native.dart';
export 'gemma_brain.dart';
export 'voice_turn_coordinator.dart';

/// Core has no cloud SDK imports. A selected application composition installs
/// an adapter package, constructs CloudBrain, and opts into cloud routing.
final class VoiceBrainConfig {
  const VoiceBrainConfig({
    required this.audio,
    required this.brain,
    this.nativeLibraryPath,
    this.allowCloud = false,
    this.router = const BrainRouterConfig(),
    this.segmentCharacters = 240,
    this.minimumPartialCharacters = 16,
    this.partialDeadline = const Duration(milliseconds: 350),
    this.playbackChunkDuration = const Duration(milliseconds: 250),
    this.queuedPlaybackChunks = 8,
    this.maxPendingSegments = 1024,
    this.maxPendingTextCodeUnits = 65536,
  });
  final AudioModelConfig audio;
  final GemmaBrainConfig brain;
  final String? nativeLibraryPath;
  final bool allowCloud;
  final BrainRouterConfig router;
  final int segmentCharacters;
  final int minimumPartialCharacters;
  final Duration partialDeadline;
  final Duration playbackChunkDuration;
  final int queuedPlaybackChunks;
  final int maxPendingSegments;
  final int maxPendingTextCodeUnits;

  VoiceCoordinatorConfig get coordinator => VoiceCoordinatorConfig(
    segmentCharacters: segmentCharacters,
    segmentCodeUnits: audio.maxTextCodeUnits,
    segmentUtf8Bytes: 4096,
    minimumPartialCharacters: minimumPartialCharacters,
    partialDeadline: partialDeadline,
    playbackChunkDuration: playbackChunkDuration,
    queuedPlaybackChunks: queuedPlaybackChunks,
    maxPendingSegments: maxPendingSegments,
    maxPendingTextCodeUnits: maxPendingTextCodeUnits,
  );

  void validate() {
    coordinator.validate();
    router.validate();
  }
}

/// Native ownership facade. Call on the Flutter root isolate after model
/// provisioning; inference and tokenization belong to persistent owner workers.
final class LocalVoiceBrain {
  LocalVoiceBrain._(this.coordinator, this._stateSubscription);
  final VoiceTurnCoordinator coordinator;
  final StreamSubscription<VoiceLifecycleState>? _stateSubscription;
  Future<void>? _disposeFuture;

  VoiceLifecycleState get state => coordinator.state;
  Stream<VoiceLifecycleState> get stateChanges => coordinator.stateChanges;
  int get ttsSampleRate => coordinator.ttsSampleRate;
  bool get cleanupComplete => coordinator.cleanupComplete;

  static Future<LocalVoiceBrain> initialize({
    required VoiceBrainConfig config,
    required PcmPlayback playback,
    CloudBrain? cloud,
    void Function(VoiceLifecycleState)? onStateChanged,
  }) async {
    onStateChanged?.call(VoiceLifecycleState.initializing);
    NativeAudioEngine? audio;
    GemmaBrain? gemma;
    VoiceTurnCoordinator? coordinator;
    StreamSubscription<VoiceLifecycleState>? stateSubscription;
    try {
      config.validate();
      audio = await NativeAudioEngine.open(
        config.audio,
        libraryPath: config.nativeLibraryPath,
      );
      // GemmaBrain.open uses FlutterGemma.initialize(inferenceEngines:
      // const [LiteRtLmEngine()]), explicit ModelFileType.litertlm, and the
      // validated absolute file path. Ready means native model creation ended.
      gemma = await GemmaBrain.open(config.brain);
      final router = BrainRouter(
        local: _GemmaLocalBrain(gemma),
        cloud: cloud,
        allowCloud: config.allowCloud,
        config: config.router,
      );
      coordinator = VoiceTurnCoordinator(
        speech: _NativeSpeechEngine(audio, config.audio.maxAudioSamples),
        router: router,
        playback: playback,
        config: config.coordinator,
      );
      if (onStateChanged != null) {
        stateSubscription = coordinator.stateChanges.listen(onStateChanged);
      }
      await coordinator.initialize();
      return LocalVoiceBrain._(coordinator, stateSubscription);
    } catch (error, stack) {
      // An initialized coordinator owns both workers and the injected adapter.
      // Before transfer, release every completed acquisition independently.
      if (coordinator != null) {
        try {
          await coordinator.dispose();
        } catch (_) {
          /* Preserve cause. */
        }
      } else {
        try {
          await gemma?.dispose();
        } catch (_) {
          /* Preserve cause. */
        }
        try {
          await audio?.dispose();
        } catch (_) {
          /* Preserve cause. */
        }
        try {
          await cloud?.dispose();
        } catch (_) {
          /* Preserve cause. */
        }
        onStateChanged?.call(VoiceLifecycleState.failed);
      }
      await stateSubscription?.cancel();
      Error.throwWithStackTrace(
        VoiceBrainException(
          VoiceErrorCode.initialization,
          'Could not initialize the local speech and language workers.',
          error,
        ),
        stack,
      );
    }
  }

  Future<String> transcribe(Float32List pcmData) =>
      coordinator.transcribe(pcmData);
  Future<Float32List> synthesize(String text) => coordinator.synthesize(text);
  Stream<String> generate(String prompt) => coordinator.generate(prompt);
  Stream<VoiceEvent> respond(Float32List pcmData, {bool preferCloud = false}) =>
      coordinator.respond(pcmData, preferCloud: preferCloud);
  Future<void> cancel() => coordinator.cancel();

  Future<void> dispose() => _disposeFuture ??= () async {
    try {
      await coordinator.dispose();
    } finally {
      await _stateSubscription?.cancel();
    }
  }();
}

final class _NativeSpeechEngine implements SpeechEngine {
  const _NativeSpeechEngine(this._engine, this.maxAudioSamples);
  final NativeAudioEngine _engine;
  @override
  final int maxAudioSamples;
  @override
  int get ttsSampleRate => _engine.ttsSampleRate;
  @override
  Future<String> transcribe(Float32List pcmData) =>
      _mapInputErrors(() => _engine.transcribe(pcmData));
  @override
  Future<Float32List> synthesize(String text) =>
      _mapInputErrors(() => _engine.synthesize(text));
  @override
  Future<void> dispose() => _engine.dispose();

  Future<T> _mapInputErrors<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on AudioNativeException catch (error, stack) {
      if (error.code != AudioErrorCode.invalidArgument) rethrow;
      Error.throwWithStackTrace(
        const VoiceBrainException(
          VoiceErrorCode.invalidInput,
          'The samples or synthesis text violate the configured input contract.',
        ),
        stack,
      );
    }
  }
}

final class _GemmaLocalBrain implements LocalTextBrain {
  _GemmaLocalBrain(this._engine);
  final GemmaBrain _engine;
  @override
  bool get isReady => _engine.isReady;
  @override
  Stream<String> generate(String prompt) {
    try {
      // Preserve immediate dispatch: async* would defer sending the command
      // until subscription. Both setup and streamed worker failures cross the
      // public router boundary as sanitized, stable error categories.
      return _engine
          .generate(prompt)
          .transform(
            StreamTransformer<String, String>.fromHandlers(
              handleError: (error, stack, output) =>
                  output.addError(_mapError(error), stack),
            ),
          );
    } catch (error, stack) {
      Error.throwWithStackTrace(_mapError(error), stack);
    }
  }

  @override
  Future<void> cancel() => _run(_engine.cancel);
  @override
  Future<void> dispose() => _run(_engine.dispose);

  Future<void> _run(Future<void> Function() action) async {
    try {
      await action();
    } catch (error, stack) {
      Error.throwWithStackTrace(_mapError(error), stack);
    }
  }

  static BrainException _mapError(Object error) => BrainException(
    error is! GemmaBrainException
        ? BrainFailureCode.internal
        : switch (error.code) {
            GemmaBrainErrorCode.invalidConfiguration ||
            GemmaBrainErrorCode.contextExceeded =>
              BrainFailureCode.invalidPrompt,
            GemmaBrainErrorCode.responseTooLarge =>
              BrainFailureCode.resourceLimit,
            GemmaBrainErrorCode.busy => BrainFailureCode.busy,
            GemmaBrainErrorCode.disposed => BrainFailureCode.disposed,
            GemmaBrainErrorCode.cleanupFailed => BrainFailureCode.cleanupFailed,
            GemmaBrainErrorCode.missingModel ||
            GemmaBrainErrorCode.workerFailed =>
              BrainFailureCode.localUnavailable,
            GemmaBrainErrorCode.inferenceFailed => BrainFailureCode.internal,
          },
  );
}

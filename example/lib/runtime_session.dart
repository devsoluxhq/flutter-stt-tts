import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:stt_tts/models_flutter.dart';
import 'package:stt_tts/stt_tts.dart';
import 'package:stt_tts_audio_device/stt_tts_audio_device.dart';

import 'session_contracts.dart';

/// Loads only verified local files. No model URL, inference response, API key,
/// account, or cloud dependency is embedded in this example.
final class LocalExampleSessionFactory implements ExampleSessionFactory {
  @override
  Future<ExampleSession> load({
    required ModelImportPaths paths,
    required SessionLoadCancellation cancellation,
    required void Function(String message) onProgress,
  }) async {
    if (_LocalResources.hasQuarantinedOwners) {
      throw const ExampleFailure(
        ExampleFailureCode.initializationFailed,
        requiresRestart: true,
      );
    }
    final resources = _LocalResources();
    final installCancellation = ModelInstallCancellation();
    final removeInstallCancellation = cancellation.onCancel(
      installCancellation.cancel,
    );
    void Function()? removeBrainCancellation;
    var stage = ExampleFailureCode.importFailed;
    try {
      final sources = [paths.recognizer, paths.voice, paths.reasoning];
      for (final source in sources) {
        if (source.isEmpty ||
            source.length > 4096 ||
            source.contains('\u0000') ||
            !Directory(source).isAbsolute ||
            !await Directory(source).exists()) {
          throw const ExampleFailure(ExampleFailureCode.invalidPaths);
        }
      }
      cancellation.check();
      final manifests = <ModelManifest>[];
      for (final source in sources) {
        final manifestPath = Directory(source).uri
            .resolve('manifest.json')
            .toFilePath();
        manifests.add(await ModelManifest.read(manifestPath));
        cancellation.check();
      }
      if (!manifests[0].family.isAsr ||
          !manifests[1].family.isTts ||
          !manifests[2].family.isText ||
          manifests.map((manifest) => manifest.bundleId).toSet().length != 3) {
        throw const ExampleFailure(ExampleFailureCode.invalidPaths);
      }
      final support = await getApplicationSupportDirectory();
      cancellation.check();
      final store = await ModelBundleStore.open(
        rootPath: Directory.fromUri(support.uri.resolve('model-bundles/')).path,
      );
      resources.store = store;
      final installed = <InstalledModelBundle>[];
      const descriptions = ['speech recognition', 'voice', 'reasoning'];
      for (var i = 0; i < sources.length; i++) {
        onProgress('Verifying and copying the ${descriptions[i]} model…');
        installed.add(
          await store.importDirectory(
            sourceDirectory: sources[i],
            manifest: manifests[i],
            cancellation: installCancellation,
          ),
        );
        cancellation.check();
      }
      for (final bundle in installed) {
        resources.leases.add(
          await store.lease(bundle, cancellation: installCancellation),
        );
      }
      cancellation.check();
      // Validate conversion before entering native initialization so ordinary
      // metadata/configuration mistakes can release leases and be corrected.
      final config = voiceBrainConfigFromBundles(
        asr: resources.leases[0],
        tts: resources.leases[1],
        brain: resources.leases[2],
        allowCloud: false,
        contextTokens: math.min(2048, manifests[2].contextTokens ?? 2048),
      );
      config.validate();
      cancellation.check();
      stage = ExampleFailureCode.deviceUnavailable;
      onProgress('Opening the microphone and speaker…');
      final device = await NativeAudioDevice.open();
      resources.device = device;
      cancellation.check();
      stage = ExampleFailureCode.initializationFailed;
      onProgress('Loading the speech and reasoning models…');
      resources.initializationAttempted = true;
      final brain = await LocalVoiceBrain.initialize(
        config: config,
        playback: device,
      );
      resources.brain = brain;
      removeBrainCancellation = cancellation.onCancel(
        () => unawaited(brain.cancel().catchError((Object _) {})),
      );
      cancellation.check();
      if (brain.ttsSampleRate != manifests[1].sampleRate) {
        throw const ExampleFailure(ExampleFailureCode.initializationFailed);
      }
      onProgress('Checking speech recognition…');
      // One second of real PCM traverses the ASR native implementation. Silence
      // may legitimately produce an empty transcript; this is an execution check.
      await brain.transcribe(Float32List(16000));
      cancellation.check();
      onProgress('Checking speech synthesis…');
      final samples = await brain.synthesize(
        _voiceProbe(manifests[1].languages),
      );
      if (samples.isEmpty || samples.any((sample) => !sample.isFinite)) {
        throw const ExampleFailure(ExampleFailureCode.initializationFailed);
      }
      cancellation.check();
      onProgress('Checking local reasoning…');
      var hasVisibleText = false;
      await for (final delta in brain.generate(
        'Reply with one brief greeting.',
      )) {
        cancellation.check();
        hasVisibleText = hasVisibleText || delta.trim().isNotEmpty;
      }
      cancellation.check();
      if (!hasVisibleText) {
        throw const ExampleFailure(ExampleFailureCode.initializationFailed);
      }
      cancellation.check();
      onProgress('Activating the verified models…');
      // All three owners have already completed real smoke operations. Commit
      // one activation snapshot only now; a failed check keeps the previous set.
      await store.activateAll(
        installed,
        cancellation: installCancellation,
        smokeTest: (_) async {
          cancellation.check();
          if (brain.state != VoiceLifecycleState.ready) {
            throw const ExampleFailure(ExampleFailureCode.initializationFailed);
          }
        },
      );
      cancellation.check();
      return _LocalExampleSession(resources);
    } catch (error) {
      try {
        await resources.close();
      } catch (_) {
        throw const ExampleFailure(
          ExampleFailureCode.cleanupFailed,
          requiresRestart: true,
        );
      }
      if (cancellation.isCancelled ||
          (error is ModelStoreException &&
              error.code == ModelStoreErrorCode.cancelled)) {
        throw const ExampleFailure(ExampleFailureCode.cancelled);
      }
      if (error is ExampleFailure) rethrow;
      if (error is AudioDeviceException) {
        throw ExampleFailure(
          error.code == AudioDeviceErrorCode.permissionDenied
              ? ExampleFailureCode.permissionDenied
              : ExampleFailureCode.deviceUnavailable,
        );
      }
      throw ExampleFailure(stage);
    } finally {
      removeBrainCancellation?.call();
      removeInstallCancellation();
    }
  }

  String _voiceProbe(List<String> languages) =>
      switch (languages.firstOrNull?.split('-').first) {
        'de' => 'Bereit.',
        'fr' => 'Prêt.',
        'es' => 'Listo.',
        'tr' => 'Hazır.',
        'ar' => 'جاهز.',
        'zh' => '准备好了。',
        'ja' => '準備ができました。',
        'it' => 'Pronto.',
        'pt' => 'Pronto.',
        _ => 'Ready.',
      };
}

final class _LocalExampleSession implements ExampleSession {
  _LocalExampleSession(this._resources);

  final _LocalResources _resources;
  bool _closed = false;
  bool _healthy = true;

  NativeAudioDevice get _device => _resources.device!;
  LocalVoiceBrain get _brain => _resources.brain!;

  @override
  bool get isReady =>
      !_closed && _healthy && _brain.state == VoiceLifecycleState.ready;

  void _check() {
    if (_closed) throw const ExampleFailure(ExampleFailureCode.cancelled);
  }

  @override
  Future<void> startRecording({required Duration maxDuration}) async {
    _check();
    try {
      await _device.startRecording(maxDuration: maxDuration);
    } on AudioDeviceException catch (error) {
      if (error.code != AudioDeviceErrorCode.permissionDenied) _healthy = false;
      throw ExampleFailure(
        error.code == AudioDeviceErrorCode.permissionDenied
            ? ExampleFailureCode.permissionDenied
            : ExampleFailureCode.recordingFailed,
      );
    }
  }

  @override
  Future<Float32List> stopRecording() async {
    _check();
    try {
      return await _device.stopRecording();
    } catch (_) {
      _healthy = false;
      throw const ExampleFailure(ExampleFailureCode.recordingFailed);
    }
  }

  @override
  Stream<VoiceEvent> respond(Float32List pcm) {
    _check();
    return _brain.respond(pcm, preferCloud: false);
  }

  @override
  Future<void> cancel() async {
    if (_closed) return;
    Object? failure;
    for (final operation in <Future<void> Function()>[
      _device.cancelRecording,
      _brain.cancel,
      _device.stop,
    ]) {
      try {
        await operation();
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
  Future<void> close() async {
    _closed = true;
    await _resources.close();
  }
}

/// Failed native acquisition exposes no trustworthy complete-cleanup evidence.
/// Keep these references and leases until process termination; a restart is the
/// explicit recovery policy rather than replacing files still potentially mapped.
final class _LocalResources {
  static final List<_LocalResources> _quarantined = [];
  static bool get hasQuarantinedOwners => _quarantined.isNotEmpty;

  ModelBundleStore? store;
  final List<ModelBundleLease> leases = [];
  NativeAudioDevice? device;
  LocalVoiceBrain? brain;
  bool initializationAttempted = false;
  Future<void>? _closing;

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    var clean = !initializationAttempted;
    final owner = brain;
    if (owner != null) {
      try {
        await owner.dispose();
        clean = owner.cleanupComplete;
      } catch (_) {
        clean = false;
      }
    }
    final audioDevice = device;
    if (audioDevice != null) {
      try {
        await audioDevice.dispose();
        clean = clean && audioDevice.cleanupComplete;
      } catch (_) {
        clean = false;
      }
    }
    if (!clean) {
      _quarantine();
      throw const ExampleFailure(
        ExampleFailureCode.cleanupFailed,
        requiresRestart: true,
      );
    }
    try {
      for (final lease in leases.reversed) {
        await lease.release();
      }
      leases.clear();
      await store?.close();
      store = null;
      brain = null;
      device = null;
    } catch (_) {
      _quarantine();
      throw const ExampleFailure(
        ExampleFailureCode.cleanupFailed,
        requiresRestart: true,
      );
    }
  }

  void _quarantine() {
    if (!_quarantined.contains(this)) _quarantined.add(this);
  }
}

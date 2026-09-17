library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:stt_tts/voice.dart';

export 'package:stt_tts/voice.dart' show PcmChunk, PcmPlayback;

enum AudioDeviceErrorCode {
  permissionDenied,
  unsupportedPlatform,
  deviceUnavailable,
  invalidInput,
  busy,
  disposed,
  captureFailed,
  playbackFailed,
  cleanupFailed,
}

final class AudioDeviceException implements Exception {
  const AudioDeviceException(this.code);
  final AudioDeviceErrorCode code;
  @override
  String toString() => 'AudioDeviceException(${code.name})';
}

/// One microphone/playback lease per Flutter engine root isolate. Native I/O
/// owns its worker threads; no microphone bytes pass through an event channel.
/// Capture is half duplex and capped at 30 seconds. The host releases/flushes a
/// previous voice turn before calling [startRecording] for barge-in.
final class NativeAudioDevice implements PcmPlayback {
  NativeAudioDevice._(this._channel, this.maxPlaybackSamples);
  static const _defaultChannel = MethodChannel('stt_tts_audio_device');
  static NativeAudioDevice? _owner;
  static bool _opening = false;
  static bool _uncertainNativeOwnership = false;

  final MethodChannel _channel;
  final int maxPlaybackSamples;
  bool _recording = false;
  bool _disposing = false;
  bool _disposed = false;
  bool _failed = false;
  bool _cleanupComplete = false;
  int _requestId = 0;
  int _recordingLimit = 0;
  Future<void>? _captureStart;
  Future<Float32List>? _captureStop;
  Future<void>? _captureCancel;
  Future<void>? _playFuture;
  Future<void>? _stopFuture;
  Future<void>? _disposeFuture;

  bool get isRecording => _recording;
  bool get isPlaying => _playFuture != null;
  bool get isDisposed => _disposed;
  bool get cleanupComplete => _cleanupComplete;

  /// Requests microphone access where the OS provides an in-app permission
  /// dialog. A desktop OS privacy/device rejection remains an explicit error.
  /// [channel] is an injection seam for Flutter channel contract tests.
  static Future<NativeAudioDevice> open({MethodChannel? channel}) async {
    if (_uncertainNativeOwnership) {
      throw const AudioDeviceException(AudioDeviceErrorCode.deviceUnavailable);
    }
    if (_opening || _owner != null) {
      throw const AudioDeviceException(AudioDeviceErrorCode.busy);
    }
    _opening = true;
    final transport = channel ?? _defaultChannel;
    try {
      final response = await _invoke<Object?>(transport, 'open');
      final metadata = response is Map<Object?, Object?> ? response : null;
      final maximum = metadata?['maxPlaybackSamples'];
      if (metadata?['captureSampleRate'] != 16000 ||
          maximum is! int ||
          maximum < 1 ||
          maximum > 192000) {
        try {
          await _invoke<void>(transport, 'dispose');
        } catch (_) {
          // Invalid native metadata never publishes an executable lease. A
          // failed cleanup cannot be represented as permission to open another
          // singleton device owner; recreate the Flutter engine to recover.
          _uncertainNativeOwnership = true;
        }
        throw const AudioDeviceException(
          AudioDeviceErrorCode.deviceUnavailable,
        );
      }
      final device = NativeAudioDevice._(transport, maximum);
      _owner = device;
      return device;
    } finally {
      _opening = false;
    }
  }

  Future<void> startRecording({
    Duration maxDuration = const Duration(seconds: 30),
  }) {
    _check();
    final samples =
        maxDuration.inMicroseconds * 16000 ~/ Duration.microsecondsPerSecond;
    if (maxDuration <= Duration.zero ||
        maxDuration > const Duration(seconds: 30) ||
        samples < 1) {
      throw const AudioDeviceException(AudioDeviceErrorCode.invalidInput);
    }
    if (_recording ||
        _captureStart != null ||
        _captureStop != null ||
        _captureCancel != null ||
        _playFuture != null ||
        _stopFuture != null) {
      throw const AudioDeviceException(AudioDeviceErrorCode.busy);
    }
    _recording = true;
    _recordingLimit = samples;
    final pending = _invoke<void>(_channel, 'startRecording', {
      'maxSamples': samples,
    });
    _captureStart = pending;
    return pending.then<void>(
      (_) {
        _captureStart = null;
      },
      onError: (Object error, StackTrace stack) {
        _captureStart = null;
        _recording = false;
        Error.throwWithStackTrace(error, stack);
      },
    );
  }

  /// Returns the bounded recording after its native owner has stopped. If the
  /// maximum was reached earlier, the retained capped recording is returned.
  Future<Float32List> stopRecording() {
    _check();
    if (_captureStop != null) return _captureStop!;
    if (!_recording || _captureCancel != null) {
      throw const AudioDeviceException(AudioDeviceErrorCode.busy);
    }
    _recording = false;
    final started = _captureStart;
    final limit = _recordingLimit;
    final result = () async {
      try {
        await started;
        final samples = await _invoke<Object?>(_channel, 'stopRecording');
        if (samples is! Float32List ||
            samples.length > limit ||
            samples.any((sample) => !sample.isFinite || sample.abs() > 1)) {
          throw const AudioDeviceException(AudioDeviceErrorCode.captureFailed);
        }
        return samples;
      } catch (_) {
        _failed = true;
        rethrow;
      } finally {
        _captureStop = null;
      }
    }();
    _captureStop = result;
    return result;
  }

  Future<void> cancelRecording() {
    if (_disposed) return Future<void>.value();
    if (_captureCancel != null) return _captureCancel!;
    if (!_recording && _captureStart == null && _captureStop == null) {
      return Future<void>.value();
    }
    _recording = false;
    final started = _captureStart;
    final stopping = _captureStop;
    final result = () async {
      try {
        try {
          await started;
        } catch (_) {
          /* Native start did not acquire capture. */
        }
        try {
          await stopping;
        } catch (_) {
          /* Still release the capture owner. */
        }
        await _invoke<void>(_channel, 'cancelRecording');
      } catch (_) {
        _failed = true;
        rethrow;
      } finally {
        _captureCancel = null;
      }
    }();
    _captureCancel = result;
    return result;
  }

  @override
  Future<void> play(PcmChunk chunk) {
    _check();
    if (_recording ||
        _captureStart != null ||
        _captureStop != null ||
        _captureCancel != null ||
        _playFuture != null ||
        _stopFuture != null) {
      throw const AudioDeviceException(AudioDeviceErrorCode.busy);
    }
    if (chunk.sampleRate < 8000 ||
        chunk.sampleRate > 192000 ||
        chunk.samples.isEmpty ||
        chunk.samples.length > math.min(maxPlaybackSamples, chunk.sampleRate)) {
      throw const AudioDeviceException(AudioDeviceErrorCode.invalidInput);
    }
    final samples = Float32List(chunk.samples.length);
    for (var index = 0; index < samples.length; index++) {
      final sample = chunk.samples[index];
      if (!sample.isFinite) {
        throw const AudioDeviceException(AudioDeviceErrorCode.invalidInput);
      }
      // Some voices/resamplers overshoot at peaks. Saturation happens once at
      // this playback boundary; nonfinite samples remain a hard input error.
      samples[index] = sample > 1
          ? 1
          : sample < -1
          ? -1
          : sample;
    }
    final pending = _invoke<void>(_channel, 'play', {
      'requestId': ++_requestId,
      'sampleRate': chunk.sampleRate,
      'samples': samples,
    });
    _playFuture = pending;
    return pending.then<void>(
      (_) {
        if (identical(_playFuture, pending)) _playFuture = null;
      },
      onError: (Object error, StackTrace stack) {
        if (identical(_playFuture, pending)) _playFuture = null;
        _failed = true;
        Error.throwWithStackTrace(error, stack);
      },
    );
  }

  /// Flushes queued PCM and acknowledges silence. The microphone, native audio
  /// session and device lease remain available for the next turn.
  @override
  Future<void> stop() {
    if (_disposed) return Future<void>.value();
    if (_stopFuture != null) return _stopFuture!;
    final playing = _playFuture;
    final result = () async {
      try {
        await _invoke<void>(_channel, 'stop');
        await playing;
      } catch (_) {
        _failed = true;
        rethrow;
      } finally {
        _stopFuture = null;
      }
    }();
    _stopFuture = result;
    return result;
  }

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    _disposing = true;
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

    await Future.wait<void>([attempt(cancelRecording), attempt(stop)]);
    var acknowledged = false;
    await attempt(() async {
      await _invoke<void>(_channel, 'dispose');
      acknowledged = true;
    });
    _recording = false;
    _disposed = true;
    _disposing = false;
    _cleanupComplete = acknowledged;
    if (acknowledged && identical(_owner, this)) _owner = null;
    if (failure != null) {
      Error.throwWithStackTrace(
        const AudioDeviceException(AudioDeviceErrorCode.cleanupFailed),
        failureStack!,
      );
    }
  }

  void _check() {
    if (_disposing || _disposed) {
      throw const AudioDeviceException(AudioDeviceErrorCode.disposed);
    }
    if (_failed) {
      throw const AudioDeviceException(AudioDeviceErrorCode.deviceUnavailable);
    }
  }

  static Future<T?> _invoke<T>(
    MethodChannel channel,
    String method, [
    Object? arguments,
  ]) async {
    try {
      return await channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      throw const AudioDeviceException(
        AudioDeviceErrorCode.unsupportedPlatform,
      );
    } on PlatformException catch (error) {
      throw AudioDeviceException(switch (error.code) {
        'permissionDenied' => AudioDeviceErrorCode.permissionDenied,
        'unsupportedPlatform' => AudioDeviceErrorCode.unsupportedPlatform,
        'invalidArgument' ||
        'invalidInput' => AudioDeviceErrorCode.invalidInput,
        'busy' => AudioDeviceErrorCode.busy,
        'closed' || 'disposed' => AudioDeviceErrorCode.disposed,
        'captureFailed' => AudioDeviceErrorCode.captureFailed,
        'playbackFailed' => AudioDeviceErrorCode.playbackFailed,
        'cleanupFailed' => AudioDeviceErrorCode.cleanupFailed,
        _ => AudioDeviceErrorCode.deviceUnavailable,
      });
    }
  }
}

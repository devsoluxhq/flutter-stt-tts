import 'dart:typed_data';

import '../brain.dart';

enum VoiceLifecycleState {
  initializing,
  ready,
  running,
  cancelling,
  disposing,
  disposed,
  failed,
}

enum VoiceErrorCode {
  busy,
  disposed,
  invalidInput,
  initialization,
  transcription,
  generation,
  synthesis,
  playback,
  cancelled,
  backpressure,
  failed,
  cleanup,
}

final class VoiceBrainException implements Exception {
  const VoiceBrainException(this.code, this.message, [this.cause]);
  final VoiceErrorCode code;
  final String message;
  final Object? cause;

  // Do not interpolate native/provider exceptions, credentials or prompts.
  @override
  String toString() => 'VoiceBrainException(${code.name}): $message';
}

/// Implementations own inference in persistent native workers or isolates.
/// Samples crossing this interface belong to Dart and contain mono float32 PCM.
abstract interface class SpeechEngine {
  int get ttsSampleRate;
  int get maxAudioSamples;
  Future<String> transcribe(Float32List pcmData);
  Future<Float32List> synthesize(String text);
  Future<void> dispose();
}

/// A view retains its entire source sentence until its last consumer releases
/// it. Chunk count bounds playback duration, not native peak synthesis memory.
final class PcmChunk {
  const PcmChunk({
    required this.samples,
    required this.sampleRate,
    required this.turnId,
    required this.sequence,
    required this.responseEpoch,
  });
  final Float32List samples;
  final int sampleRate;
  final int turnId;
  final int sequence;
  final int responseEpoch;
  int get channels => 1;
  Duration get duration => Duration(
    microseconds: samples.length * Duration.microsecondsPerSecond ~/ sampleRate,
  );
}

/// The application owns the device session, microphone and audio callback.
/// [play] completes after consumption, not after enqueueing. [stop] discards
/// queued device PCM, unblocks an outstanding play, and acknowledges silence.
/// It MUST retain the open device/capture session. Both methods return promptly;
/// resampling and buffering occur outside the real-time audio render callback.
/// The coordinator serializes play calls and gates new-epoch PCM on stop's ack.
abstract interface class PcmPlayback {
  Future<void> play(PcmChunk chunk);
  Future<void> stop();
}

sealed class VoiceEvent {
  const VoiceEvent(this.turnId);
  final int turnId;
}

final class TranscriptEvent extends VoiceEvent {
  const TranscriptEvent(super.turnId, this.text);
  final String text;
}

final class BrainRouteEvent extends VoiceEvent {
  const BrainRouteEvent(super.turnId, this.route);
  final BrainRouteStarted route;
}

/// Replace the displayed answer and discard all pending audio from fromEpoch.
/// Previously audible speech cannot be recalled. Local regeneration uses the
/// original prompt; it is never appended to the failed cloud answer.
final class AnswerResetEvent extends VoiceEvent {
  const AnswerResetEvent(super.turnId, this.fallback);
  final BrainFallback fallback;
}

final class TextDeltaEvent extends VoiceEvent {
  const TextDeltaEvent(super.turnId, this.delta, {required this.responseEpoch});
  final String delta;
  final int responseEpoch;
}

/// Metadata only: UI and diagnostic subscribers never retain the PCM buffers.
final class AudioQueuedEvent extends VoiceEvent {
  const AudioQueuedEvent(
    super.turnId,
    this.sequence,
    this.frames,
    this.sampleRate, {
    required this.responseEpoch,
  });
  final int sequence;
  final int frames;
  final int sampleRate;
  final int responseEpoch;
}

final class TurnCompletedEvent extends VoiceEvent {
  const TurnCompletedEvent(super.turnId, {this.cancelled = false});
  final bool cancelled;
}

final class VoiceCoordinatorConfig {
  const VoiceCoordinatorConfig({
    this.segmentCharacters = 240,
    this.segmentCodeUnits = 2048,
    this.segmentUtf8Bytes = 4096,
    this.minimumPartialCharacters = 16,
    this.partialDeadline = const Duration(milliseconds: 350),
    this.playbackChunkDuration = const Duration(milliseconds: 250),
    this.queuedPlaybackChunks = 8,
    this.maxPendingSegments = 1024,
    this.maxPendingTextCodeUnits = 65536,
  });
  final int segmentCharacters;

  /// Must not exceed the speech owner's configured UTF-16 input limit.
  final int segmentCodeUnits;

  /// The direct sherpa bridge caps each UTF-8 synthesis request at 4096 bytes.
  final int segmentUtf8Bytes;
  final int minimumPartialCharacters;
  final Duration partialDeadline;
  final Duration playbackChunkDuration;
  final int queuedPlaybackChunks;
  final int maxPendingSegments;
  final int maxPendingTextCodeUnits;

  void validate() {
    if (segmentCharacters < 32 ||
        segmentCharacters > 512 ||
        segmentCodeUnits < 1 ||
        segmentCodeUnits > 4096 ||
        segmentUtf8Bytes < 1 ||
        segmentUtf8Bytes > 4096 ||
        minimumPartialCharacters < 1 ||
        minimumPartialCharacters > segmentCharacters ||
        partialDeadline <= Duration.zero ||
        playbackChunkDuration <= Duration.zero ||
        playbackChunkDuration > const Duration(seconds: 1) ||
        queuedPlaybackChunks < 1 ||
        queuedPlaybackChunks > 16 ||
        maxPendingSegments < 1 ||
        maxPendingSegments > 4096 ||
        maxPendingTextCodeUnits < segmentCharacters ||
        maxPendingTextCodeUnits > 262144) {
      throw const VoiceBrainException(
        VoiceErrorCode.invalidInput,
        'Invalid segmentation, text queue or playback budget.',
      );
    }
  }
}

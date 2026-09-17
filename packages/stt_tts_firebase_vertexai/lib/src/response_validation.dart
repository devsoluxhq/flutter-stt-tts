// The legacy facade re-exports these exact classes from firebase_ai 3.2.0.
// Keep that implementation pinned: importing its pure Dart types here allows
// parser/guard regression tests to run against real SDK source without Flutter
// engine substitutes. Changes to this boundary require SDK requalification.
// ignore_for_file: implementation_imports

import 'package:firebase_ai/src/api.dart';
import 'package:firebase_ai/src/content.dart';
import 'package:firebase_ai/src/error.dart';
import 'package:stt_tts/brain.dart';

/// Applies the text-only contract before joining or exposing response parts.
/// Raw JSON and SSE allocation limits remain the transport's responsibility.
final class FirebaseResponseGuard {
  FirebaseResponseGuard({required this.maxOutputCharacters}) {
    if (maxOutputCharacters < 1 || maxOutputCharacters > 65536) {
      throw const BrainException(
        BrainFailureCode.configuration,
        providerId: 'firebase_vertexai',
      );
    }
  }

  final int maxOutputCharacters;
  int _emittedCharacters = 0;
  bool _terminalSeen = false;
  bool _visibleTextSeen = false;

  Never _reject(BrainFailureCode code) =>
      throw BrainException(code, providerId: 'firebase_vertexai');

  /// Returns one incremental visible text delta, or null for metadata/thoughts.
  String? accept(GenerateContentResponse response) {
    final feedback = response.promptFeedback;
    if (feedback?.blockReason != null ||
        feedback?.safetyRatings.any((rating) => rating.isBlocked == true) ==
            true) {
      _reject(BrainFailureCode.contentRefused);
    }
    // Inspect structured refusal fields in every candidate before selecting the
    // requested single candidate. Never turn a second candidate's block into a
    // generic protocol error eligible for local retry.
    for (final candidate in response.candidates) {
      if (candidate.finishReason == FinishReason.safety ||
          candidate.finishReason == FinishReason.recitation ||
          candidate.safetyRatings?.any((rating) => rating.isBlocked == true) ==
              true) {
        _reject(BrainFailureCode.contentRefused);
      }
    }
    if (response.candidates.isEmpty) return null;
    if (response.candidates.length != 1) {
      _reject(BrainFailureCode.unsupportedResponse);
    }
    final candidate = response.candidates.single;
    final reason = candidate.finishReason;
    if (_terminalSeen ||
        reason == FinishReason.unknown ||
        reason == FinishReason.other) {
      _reject(BrainFailureCode.unsupportedResponse);
    }
    final parts = candidate.content.parts;
    if (parts.length > 256) _reject(BrainFailureCode.resourceLimit);
    // This adapter never executes tools or emits audio/image/file data. Reject
    // unexpected modalities even when they are mixed with apparently valid text.
    if (parts.any((part) => part is! TextPart)) {
      _reject(BrainFailureCode.unsupportedResponse);
    }
    final visibleParts = parts.whereType<TextPart>().where(
      (part) => part.isThought != true,
    );
    var addedCharacters = 0;
    for (final part in visibleParts) {
      addedCharacters += part.text.length;
      if (addedCharacters > maxOutputCharacters - _emittedCharacters) {
        _reject(BrainFailureCode.resourceLimit);
      }
    }
    _terminalSeen =
        reason == FinishReason.stop || reason == FinishReason.maxTokens;
    if (addedCharacters == 0) return null;
    // The bound is checked before allocating the concatenated String.
    final delta = visibleParts.map((part) => part.text).join();
    _emittedCharacters += addedCharacters;
    _visibleTextSeen = _visibleTextSeen || delta.trim().isNotEmpty;
    return delta;
  }

  /// An abrupt end or an empty completed response permits availability fallback.
  void finish() {
    if (!_terminalSeen || !_visibleTextSeen) {
      _reject(BrainFailureCode.protocol);
    }
  }
}

/// A parser failure can represent a new moderation reason absent from the
/// pinned enum. It must never automatically re-submit the prompt to local LLM.
BrainFailureCode? classifyFirebaseResponseParseError(Object error) {
  if (error is FormatException ||
      error is FirebaseAISdkException ||
      error is TypeError) {
    return BrainFailureCode.unsupportedResponse;
  }
  return null;
}

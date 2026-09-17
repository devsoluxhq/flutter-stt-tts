import 'dart:async';
import 'dart:convert';

import 'package:characters/characters.dart';

import 'voice_contracts.dart';

/// Locale-neutral baseline. Certify abbreviation/pronunciation rules against
/// the languages and voices selected for a released application.
final class SentenceSegmenter {
  const SentenceSegmenter({
    this.maxCharacters = 240,
    this.maxCodeUnits = 2048,
    this.maxUtf8Bytes = 4096,
    this.minimumPartialCharacters = 16,
    this.partialDeadline = const Duration(milliseconds: 350),
  });
  final int maxCharacters;
  final int maxCodeUnits;
  final int maxUtf8Bytes;
  final int minimumPartialCharacters;
  final Duration partialDeadline;

  SentenceBuffer createBuffer(void Function(String) onSegment) {
    if (maxCharacters < 1 ||
        maxCharacters > 512 ||
        maxCodeUnits < 1 ||
        maxCodeUnits > 4096 ||
        maxUtf8Bytes < 1 ||
        maxUtf8Bytes > 4096 ||
        minimumPartialCharacters < 1 ||
        minimumPartialCharacters > maxCharacters ||
        partialDeadline <= Duration.zero) {
      throw const VoiceBrainException(
        VoiceErrorCode.invalidInput,
        'Invalid sentence segmentation limits.',
      );
    }
    return SentenceBuffer._(this, onSegment);
  }

  Stream<String> bind(Stream<String> source) {
    // Validate before the returned stream is subscribed.
    final validation = createBuffer((_) {});
    validation.dispose();
    late StreamController<String> output;
    StreamSubscription<String>? subscription;
    SentenceBuffer? buffer;
    var ended = false;
    void fail(Object error, StackTrace stack) {
      if (ended) return;
      ended = true;
      buffer?.dispose();
      output.addError(error, stack);
      unawaited(output.close());
    }

    output = StreamController<String>(
      onListen: () {
        buffer = createBuffer(output.add);
        try {
          subscription = source.listen(
            (delta) {
              if (ended) return;
              try {
                buffer!.add(delta);
              } catch (error, stack) {
                fail(error, stack);
              }
            },
            onError: fail,
            onDone: () {
              if (ended) return;
              try {
                buffer!.finish();
                ended = true;
                unawaited(output.close());
              } catch (error, stack) {
                fail(error, stack);
              }
            },
            cancelOnError: true,
          );
        } catch (error, stack) {
          fail(error, stack);
        }
      },
      onPause: () {
        buffer?.pause();
        subscription?.pause();
      },
      onResume: () {
        subscription?.resume();
        buffer?.resume();
      },
      onCancel: () async {
        ended = true;
        buffer?.dispose();
        await subscription?.cancel();
      },
    );
    return output.stream;
  }
}

/// Synchronous input is deliberate: slow TTS must not delay observation of a
/// cloud failure. The coordinator enqueues emitted sentences with hard bounds.
final class SentenceBuffer {
  SentenceBuffer._(this._config, this._onSegment);
  final SentenceSegmenter _config;
  final void Function(String) _onSegment;
  String _buffer = '';
  Timer? _timer;
  bool _paused = false;
  bool _closed = false;

  void add(String delta) {
    if (_closed) return;
    _buffer += delta;
    while (_buffer.isNotEmpty && !_closed) {
      final prefix = _boundedPrefix();
      var sentenceEnd = -1;
      for (final match in RegExp(r'[.!?。！？]').allMatches(_buffer)) {
        if (match.end > prefix.length) break;
        final index = match.start;
        // A trailing period can be half of a split decimal/abbreviation.
        if (_buffer[index] == '.' && match.end == _buffer.length) continue;
        final before = index > 0 ? _buffer[index - 1] : '';
        final after = index + 1 < _buffer.length ? _buffer[index + 1] : '';
        if (_buffer[index] == '.' &&
            RegExp(r'\d').hasMatch(before) &&
            RegExp(r'\d').hasMatch(after)) {
          continue;
        }
        // Interior dots in e.g., i.e., U.S. and hostnames are not sentence
        // endings. A trailing dot waits for lookahead, so this also handles
        // token boundaries between any two characters of an abbreviation.
        if (_buffer[index] == '.' &&
            (after == '.' ||
                RegExp(r'[\p{L}]', unicode: true).hasMatch(after))) {
          continue;
        }
        final token = _buffer
            .substring(0, index)
            .split(RegExp(r'\s+'))
            .last
            .toLowerCase();
        if (_buffer[index] == '.' &&
            (const {
                  'mr',
                  'mrs',
                  'ms',
                  'dr',
                  'prof',
                  'vs',
                  'e.g',
                  'i.e',
                }.contains(token) ||
                RegExp(r'^(?:[a-z]\.)+[a-z]$').hasMatch(token))) {
          continue;
        }
        if (_buffer.substring(0, match.end).characters.length >=
            _config.minimumPartialCharacters) {
          sentenceEnd = match.end;
          break;
        }
      }
      if (sentenceEnd > 0 && sentenceEnd <= prefix.length) {
        _emit(sentenceEnd);
      } else if (prefix.length < _buffer.length) {
        var whitespace = -1;
        for (final match in RegExp(r'\s+').allMatches(prefix)) {
          whitespace = match.start;
        }
        _emit(
          whitespace > 0 &&
                  prefix.substring(0, whitespace).characters.length >=
                      _config.minimumPartialCharacters
              ? whitespace
              : prefix.length,
        );
      } else {
        break;
      }
    }
    _arm();
  }

  String _boundedPrefix() {
    var characters = 0;
    var codeUnits = 0;
    var utf8Bytes = 0;
    for (final grapheme in _buffer.characters) {
      final bytes = utf8.encode(grapheme).length;
      if (characters == _config.maxCharacters ||
          codeUnits + grapheme.length > _config.maxCodeUnits ||
          utf8Bytes + bytes > _config.maxUtf8Bytes) {
        break;
      }
      characters++;
      codeUnits += grapheme.length;
      utf8Bytes += bytes;
    }
    if (codeUnits == 0) {
      // A cluster can contain arbitrarily many combining characters. Splitting
      // that cluster or silently omitting it would corrupt the spoken text.
      dispose();
      throw const VoiceBrainException(
        VoiceErrorCode.invalidInput,
        'A grapheme exceeds the configured synthesis text or UTF-8 limit.',
      );
    }
    return _buffer.substring(0, codeUnits);
  }

  void _emit(int end) {
    final value = _buffer.substring(0, end).trim();
    _buffer = _buffer.substring(end).trimLeft();
    _timer?.cancel();
    _timer = null;
    if (RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(value)) {
      _onSegment(value);
    }
  }

  void _arm() {
    if (_closed || _paused || _timer != null || _buffer.isEmpty) return;
    _timer = Timer(_config.partialDeadline, () {
      _timer = null;
      if (_buffer.characters.length >= _config.minimumPartialCharacters) {
        _emit(_buffer.length);
      }
      _arm();
    });
  }

  void finish() {
    if (_closed) return;
    _timer?.cancel();
    _timer = null;
    if (_buffer.isNotEmpty) _emit(_buffer.length);
    _closed = true;
  }

  void pause() {
    _paused = true;
    _timer?.cancel();
    _timer = null;
  }

  void resume() {
    _paused = false;
    _arm();
  }

  void dispose() {
    _closed = true;
    _buffer = '';
    _timer?.cancel();
    _timer = null;
  }
}

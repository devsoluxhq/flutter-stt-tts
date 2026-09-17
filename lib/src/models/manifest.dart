import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

const maxModelManifestBytes = 8 * 1024 * 1024;
const maxModelBundleBytes = 128 * 1024 * 1024 * 1024;

enum ModelStoreErrorCode {
  invalidManifest,
  invalidPath,
  missingFile,
  integrityMismatch,
  sourceChanged,
  cancelled,
  storageLimit,
  insufficientSpace,
  inUse,
  notFound,
  notActive,
  foreignBundle,
  closed,
  storeLocked,
  smokeTestFailed,
  ioFailure,
  workerFailed,
  reentrantOperation,
}

final class ModelStoreException implements Exception {
  const ModelStoreException(this.code);
  final ModelStoreErrorCode code;
  @override
  String toString() => 'ModelStoreException(${code.name})';
}

enum ModelEngine {
  sherpaOnnx('sherpa-onnx-c-api'),
  liteRtLm('litertlm');

  const ModelEngine(this.wireName);
  final String wireName;
}

enum ModelFamily {
  whisper('whisper'),
  zipformerTransducer('zipformer-transducer'),
  zipformerCtc('zipformer-ctc'),
  vits('vits'),
  piper('piper'),
  qwen3('qwen3'),
  gemma4('gemma4'),
  otherCertifiedText('other-certified-text');

  const ModelFamily(this.wireName);
  final String wireName;
  bool get isAsr => index <= zipformerCtc.index;
  bool get isTts => this == vits || this == piper;
  bool get isText => !isAsr && !isTts;
}

final class ModelFileEntry {
  const ModelFileEntry._({
    required this.role,
    required this.path,
    required this.bytes,
    required this.sha256,
  });

  final String role;
  final String path;
  final int bytes;
  final String sha256;

  Map<String, Object?> toJson() => {
    'role': role,
    'path': path,
    'bytes': bytes,
    'sha256': sha256,
  };
}

/// Integrity metadata, not a signature or evidence of model compatibility.
/// Obtain manifests and model licenses from an independently trusted source.
final class ModelManifest {
  ModelManifest._({
    required this.bundleId,
    required this.bundleVersion,
    required this.engine,
    required this.family,
    required List<ModelFileEntry> files,
    required List<String> licenses,
    required List<String> languages,
    required List<String> backends,
    required this.sampleRate,
    required this.channels,
    required this.speakerCount,
    required this.featureDim,
    required this.quantization,
    required this.minimumAvailableMemoryBytes,
    required this.textOnly,
    required this.contextTokens,
    required this.notes,
  }) : files = List.unmodifiable(files),
       licenses = List.unmodifiable(licenses),
       languages = List.unmodifiable(languages),
       backends = List.unmodifiable(backends);

  final String bundleId;
  final String bundleVersion;
  final ModelEngine engine;
  final ModelFamily family;
  final List<ModelFileEntry> files;
  final List<String> licenses;
  final List<String> languages;
  final List<String> backends;
  final int? sampleRate;
  final int? channels;
  final int? speakerCount;
  final int featureDim;
  final String? quantization;
  final int? minimumAvailableMemoryBytes;
  final bool? textOnly;
  final int? contextTokens;
  final String? notes;

  int get totalBytes => files.fold(0, (sum, file) => sum + file.bytes);
  late final String canonicalJson = jsonEncode(toJson());
  late final String fingerprint = sha256
      .convert(utf8.encode(canonicalJson))
      .toString();
  String get storageKey => '$bundleId-$fingerprint';
  bool get hasPhonemizer => files.any((file) => file.role == 'phonemizer');

  List<ModelFileEntry> filesForRole(String role) =>
      List.unmodifiable(files.where((file) => file.role == role));

  ModelFileEntry fileForRole(String role) {
    final matches = filesForRole(role);
    if (matches.length != 1) {
      throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
    }
    return matches.single;
  }

  static Future<ModelManifest> read(
    String manifestPath,
  ) => Isolate.run(() async {
    try {
      if (!p.isAbsolute(manifestPath) || manifestPath.contains('\u0000')) {
        throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
      }
      final file = File(manifestPath);
      if (await FileSystemEntity.type(manifestPath, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const ModelStoreException(ModelStoreErrorCode.missingFile);
      }
      if (await file.length() > maxModelManifestBytes) {
        throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in file.openRead(0, maxModelManifestBytes + 1)) {
        bytes.add(chunk);
        if (bytes.length > maxModelManifestBytes) {
          throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
        }
      }
      final value = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (value is! Map<String, Object?>) {
        throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
      }
      final result = ModelManifest.fromJson(value);
      // Compute bounded metadata before crossing back to the UI isolate.
      result.fingerprint;
      return result;
    } on ModelStoreException {
      rethrow;
    } on FormatException {
      throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
    } on FileSystemException {
      throw const ModelStoreException(ModelStoreErrorCode.ioFailure);
    }
  });

  factory ModelManifest.fromJson(Map<String, Object?> json) {
    void invalid() =>
        throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
    const allowed = {
      'schemaVersion',
      'bundleId',
      'bundleVersion',
      'engine',
      'family',
      'files',
      'licenses',
      'languages',
      'backends',
      'sampleRate',
      'channels',
      'speakerCount',
      'featureDim',
      'quantization',
      'minimumAvailableMemoryBytes',
      'textOnly',
      'contextTokens',
      'notes',
    };
    if (json.keys.any((key) => !allowed.contains(key)) ||
        json['schemaVersion'] != 1) {
      invalid();
    }
    final id = _text(json['bundleId'], 1, 64);
    if (!RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(id)) invalid();
    final version = _text(json['bundleVersion'], 1, 64);
    final engineName = _text(json['engine'], 1, 64);
    final familyName = _text(json['family'], 1, 64);
    final engines = ModelEngine.values.where(
      (value) => value.wireName == engineName,
    );
    final families = ModelFamily.values.where(
      (value) => value.wireName == familyName,
    );
    if (engines.length != 1 || families.length != 1) invalid();
    final engine = engines.single;
    final family = families.single;
    if (family.isText != (engine == ModelEngine.liteRtLm)) invalid();
    final rawFiles = json['files'];
    if (rawFiles is! List || rawFiles.isEmpty || rawFiles.length > 8192) {
      invalid();
    }
    final files = <ModelFileEntry>[];
    final normalizedPaths = <String>{};
    var totalBytes = 0;
    for (final raw in rawFiles as List) {
      if (raw is! Map<String, Object?> ||
          raw.length != 4 ||
          !raw.keys.toSet().containsAll({'role', 'path', 'bytes', 'sha256'})) {
        invalid();
      }
      final entry = raw as Map<String, Object?>;
      final role = _text(entry['role'], 1, 64);
      if (!RegExp(r'^[a-z][a-z0-9_-]{0,63}$').hasMatch(role)) invalid();
      final relativePath = _text(entry['path'], 1, 512);
      validateModelRelativePath(relativePath);
      if ({
            '_manifest.json',
            'manifest.json',
          }.contains(relativePath.split('/').first.toLowerCase()) ||
          !normalizedPaths.add(relativePath.toLowerCase())) {
        invalid();
      }
      final bytes = _integer(entry['bytes'], 1, 32 * 1024 * 1024 * 1024);
      totalBytes += bytes;
      if (totalBytes > maxModelBundleBytes) invalid();
      final digest = _text(entry['sha256'], 64, 64);
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) invalid();
      if (role == 'phonemizer' && !relativePath.startsWith('espeak-ng-data/')) {
        invalid();
      }
      files.add(
        ModelFileEntry._(
          role: role,
          path: relativePath,
          bytes: bytes,
          sha256: digest,
        ),
      );
    }
    for (final path in normalizedPaths) {
      final segments = path.split('/');
      for (var i = 1; i < segments.length; i++) {
        if (normalizedPaths.contains(segments.take(i).join('/'))) invalid();
      }
    }
    final directorySpellings = <String, String>{};
    for (final file in files) {
      final segments = file.path.split('/');
      for (var i = 1; i < segments.length; i++) {
        final directory = segments.take(i).join('/');
        final old = directorySpellings[directory.toLowerCase()];
        if (old != null && old != directory) invalid();
        directorySpellings[directory.toLowerCase()] = directory;
      }
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    void one(String role) {
      if (files.where((file) => file.role == role).length != 1) invalid();
    }

    switch (family) {
      case ModelFamily.whisper:
        one('encoder');
        one('decoder');
        one('tokens');
      case ModelFamily.zipformerTransducer:
        one('encoder');
        one('decoder');
        one('joiner');
        one('tokens');
      case ModelFamily.zipformerCtc:
        one('model');
        one('tokens');
      case ModelFamily.vits || ModelFamily.piper:
        one('model');
        one('tokens');
        final lexicons = files.where((file) => file.role == 'lexicon').length;
        if (lexicons > 1 ||
            (lexicons == 0 &&
                !files.any((file) => file.role == 'phonemizer'))) {
          invalid();
        }
      case ModelFamily.qwen3 ||
          ModelFamily.gemma4 ||
          ModelFamily.otherCertifiedText:
        one('model');
        if (json['textOnly'] != true ||
            !files
                .singleWhere((file) => file.role == 'model')
                .path
                .toLowerCase()
                .endsWith('.litertlm')) {
          invalid();
        }
    }
    for (final role in [
      'model',
      'encoder',
      'decoder',
      'joiner',
      'tokens',
      'lexicon',
    ]) {
      if (files.where((file) => file.role == role).length > 1) invalid();
    }
    final requiredRoles = switch (family) {
      ModelFamily.whisper => {'encoder', 'decoder', 'tokens'},
      ModelFamily.zipformerTransducer => {
        'encoder',
        'decoder',
        'joiner',
        'tokens',
      },
      ModelFamily.zipformerCtc => {'model', 'tokens'},
      ModelFamily.vits || ModelFamily.piper => {'model', 'tokens', 'lexicon'},
      _ => {'model'},
    };
    final allowedRoles = {
      ...requiredRoles,
      'phonemizer',
      'rule-fst',
      'rule-far',
      'resource',
      'license',
    };
    if (files.any((file) => !allowedRoles.contains(file.role))) invalid();
    final licenses = _texts(json['licenses'], 1, 128, 1, 2048);
    final languages = _texts(json['languages'], 0, 512, 2, 32);
    final backends = _texts(json['backends'], 1, 3, 3, 3);
    if (backends.any((value) => !{'cpu', 'gpu', 'npu'}.contains(value))) {
      invalid();
    }
    final sampleRate = _optionalInt(json, 'sampleRate', 8000, 192000);
    final channels = _optionalInt(json, 'channels', 1, 1);
    if (family.isAsr && (sampleRate != 16000 || channels != 1)) invalid();
    if (family.isTts && (sampleRate == null || channels != 1)) invalid();
    final featureDim = json.containsKey('featureDim')
        ? _integer(json['featureDim'], 80, 128)
        : 80;
    if (featureDim != 80 && featureDim != 128) invalid();
    if (json.containsKey('textOnly') && json['textOnly'] is! bool) invalid();
    return ModelManifest._(
      bundleId: id,
      bundleVersion: version,
      engine: engine,
      family: family,
      files: files,
      licenses: licenses,
      languages: languages,
      backends: backends,
      sampleRate: sampleRate,
      channels: channels,
      speakerCount: _optionalInt(json, 'speakerCount', 1, 65536),
      featureDim: featureDim,
      quantization: json.containsKey('quantization')
          ? _text(json['quantization'], 1, 128)
          : null,
      minimumAvailableMemoryBytes: _optionalInt(
        json,
        'minimumAvailableMemoryBytes',
        1,
        maxModelBundleBytes,
      ),
      textOnly: json['textOnly'] as bool?,
      contextTokens: _optionalInt(json, 'contextTokens', 1, 1048576),
      notes: json.containsKey('notes') ? _text(json['notes'], 0, 4096) : null,
    );
  }

  Map<String, Object?> toJson() => {
    'schemaVersion': 1,
    'bundleId': bundleId,
    'bundleVersion': bundleVersion,
    'engine': engine.wireName,
    'family': family.wireName,
    'files': files.map((file) => file.toJson()).toList(growable: false),
    'licenses': licenses,
    'languages': languages,
    'backends': backends,
    if (sampleRate != null) 'sampleRate': sampleRate,
    if (channels != null) 'channels': channels,
    if (speakerCount != null) 'speakerCount': speakerCount,
    if (family.isAsr) 'featureDim': featureDim,
    if (quantization != null) 'quantization': quantization,
    if (minimumAvailableMemoryBytes != null)
      'minimumAvailableMemoryBytes': minimumAvailableMemoryBytes,
    if (textOnly != null) 'textOnly': textOnly,
    if (contextTokens != null) 'contextTokens': contextTokens,
    if (notes != null) 'notes': notes,
  };
}

String _text(Object? value, int minimum, int maximum) {
  if (value is! String ||
      value.length < minimum ||
      value.length > maximum ||
      (minimum > 0 && value.trim().isEmpty) ||
      value.codeUnits.any((unit) => unit < 32 || unit == 127)) {
    throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
  }
  return value;
}

int _integer(Object? value, int minimum, int maximum) {
  if (value is! int || value < minimum || value > maximum) {
    throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
  }
  return value;
}

int? _optionalInt(
  Map<String, Object?> json,
  String key,
  int minimum,
  int maximum,
) => json.containsKey(key) ? _integer(json[key], minimum, maximum) : null;

List<String> _texts(
  Object? value,
  int minimum,
  int maximum,
  int minText,
  int maxText,
) {
  if (value is! List || value.length < minimum || value.length > maximum) {
    throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
  }
  final result = value.map((entry) => _text(entry, minText, maxText)).toList();
  if (result.toSet().length != result.length) {
    throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
  }
  return result;
}

/// Portable lexical boundary: no traversal, drive/UNC paths, Windows aliases,
/// ambiguous separators or control characters. Filesystem checks are separate.
void validateModelRelativePath(String value) {
  final segments = value.split('/');
  if (value.isEmpty ||
      value.length > 512 ||
      segments.length > 32 ||
      value.codeUnits.any((unit) => unit < 32 || unit > 126) ||
      RegExp(r'[\\<>:"|?*\x00-\x1f\x7f]').hasMatch(value) ||
      segments.any(
        (segment) =>
            segment.isEmpty ||
            segment == '.' ||
            segment == '..' ||
            segment.endsWith('.') ||
            segment.endsWith(' ') ||
            RegExp(
              r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)',
              caseSensitive: false,
            ).hasMatch(segment),
      )) {
    throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
  }
}

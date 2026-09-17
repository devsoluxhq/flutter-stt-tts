import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'manifest.dart';

final class ModelInstallCancellation {
  bool _cancelled = false;
  final Set<void Function()> _listeners = {};
  bool get isCancelled => _cancelled;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in _listeners.toList(growable: false)) {
      listener();
    }
  }

  void throwIfCancelled() {
    if (_cancelled) {
      throw const ModelStoreException(ModelStoreErrorCode.cancelled);
    }
  }
}

final class ModelInstallProgress {
  const ModelInstallProgress({
    required this.completedBytes,
    required this.totalBytes,
    required this.completedFiles,
    required this.totalFiles,
  });
  final int completedBytes;
  final int totalBytes;
  final int completedFiles;
  final int totalFiles;
}

final class InstalledModelBundle {
  const InstalledModelBundle._(this._store, this.manifest, this.directoryPath);
  final ModelBundleStore _store;
  final ModelManifest manifest;
  final String directoryPath;
  String get storageKey => manifest.storageKey;
}

/// Keep the lease until every native owner has acknowledged shutdown. Releasing
/// a lease while a model is mapped violates the caller's ownership contract.
final class ModelBundleLease {
  ModelBundleLease._(this._store, this.bundle);
  final ModelBundleStore _store;
  final InstalledModelBundle bundle;
  bool _released = false;
  bool get isReleased => _released;
  ModelManifest get manifest => bundle.manifest;
  String get directoryPath {
    _checkHeld();
    return bundle.directoryPath;
  }

  String pathForRole(String role) => pathForFile(manifest.fileForRole(role));
  List<String> pathsForRole(String role) =>
      manifest.filesForRole(role).map(pathForFile).toList(growable: false);
  String pathForFile(ModelFileEntry file) {
    _checkHeld();
    if (!manifest.files.contains(file)) {
      throw const ModelStoreException(ModelStoreErrorCode.foreignBundle);
    }
    return p.joinAll([bundle.directoryPath, ...file.path.split('/')]);
  }

  String? get phonemizerDataDirectory {
    _checkHeld();
    return manifest.hasPhonemizer
        ? p.join(bundle.directoryPath, 'espeak-ng-data')
        : null;
  }

  void _checkHeld() {
    if (_released) throw const ModelStoreException(ModelStoreErrorCode.closed);
  }

  Future<void> release() async {
    if (_released) return;
    _released = true;
    _store._release(bundle.storageKey);
  }
}

/// Single owner per application process. Open on the owning isolate and share
/// this object, never open the same root from another isolate. The OS advisory
/// lock excludes cooperating processes; in-isolate registration excludes a
/// second owner. All writes are serialized and all model bytes are processed in
/// a disposable worker isolate. No inference-time networking is performed.
final class ModelBundleStore {
  ModelBundleStore._(
    this.rootPath,
    this._lock,
    this.maxStoredBytes,
    this._availableBytes,
  );
  final String rootPath;
  final RandomAccessFile _lock;
  final int maxStoredBytes;
  final Future<int> Function()? _availableBytes;
  final Map<String, InstalledModelBundle> _bundles = {};
  final Map<String, String> _active = {};
  final Map<String, int> _leases = {};
  final List<ModelStoreErrorCode> _recoveryWarnings = [];
  Future<void> _tail = Future<void>.value();
  bool _closed = false;
  bool _needsRecovery = false;
  int _generation = 0;
  String? _currentRecordPath;
  static final Set<String> _openRoots = {};
  static final Object _transactionZoneKey = Object();

  List<ModelStoreErrorCode> get recoveryWarnings =>
      List.unmodifiable(_recoveryWarnings);
  bool get isClosed => _closed;
  int get liveLeaseCount => _leases.values.fold(0, (sum, value) => sum + value);

  static Future<ModelBundleStore> open({
    required String rootPath,
    int maxStoredBytes = maxModelBundleBytes,
    Future<int> Function()? availableBytes,
  }) async {
    if (!p.isAbsolute(rootPath) ||
        rootPath.contains('\u0000') ||
        maxStoredBytes < 1) {
      throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
    }
    RandomAccessFile? lock;
    String? canonical;
    var registered = false;
    try {
      final type = await FileSystemEntity.type(rootPath, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.directory) {
        throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
      }
      await Directory(rootPath).create(recursive: true);
      canonical = await Directory(rootPath).resolveSymbolicLinks();
      if (!_openRoots.add(canonical)) {
        throw const ModelStoreException(ModelStoreErrorCode.storeLocked);
      }
      registered = true;
      final lockPath = p.join(canonical, '.store.lock');
      final lockType = await FileSystemEntity.type(
        lockPath,
        followLinks: false,
      );
      if (lockType != FileSystemEntityType.notFound &&
          lockType != FileSystemEntityType.file) {
        throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
      }
      lock = await File(lockPath).open(mode: FileMode.append);
      try {
        await lock.lock(FileLock.exclusive);
      } on FileSystemException {
        throw const ModelStoreException(ModelStoreErrorCode.storeLocked);
      }
      final store = ModelBundleStore._(
        canonical,
        lock,
        maxStoredBytes,
        availableBytes,
      );
      await store._recover();
      return store;
    } catch (error) {
      if (lock != null) await lock.close();
      if (registered) _openRoots.remove(canonical);
      if (error is ModelStoreException) rethrow;
      throw const ModelStoreException(ModelStoreErrorCode.ioFailure);
    }
  }

  Future<T> _serial<T>(
    Future<T> Function() action, {
    bool permitClosed = false,
  }) {
    if (identical(Zone.current[_transactionZoneKey], this)) {
      return Future<T>.error(
        const ModelStoreException(ModelStoreErrorCode.reentrantOperation),
      );
    }
    final operation = _tail.then((_) async {
      if (_closed && !permitClosed) {
        throw const ModelStoreException(ModelStoreErrorCode.closed);
      }
      try {
        return await runZoned(action, zoneValues: {_transactionZoneKey: this});
      } on ModelStoreException {
        rethrow;
      } on FileSystemException {
        throw const ModelStoreException(ModelStoreErrorCode.ioFailure);
      }
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }

  Future<List<InstalledModelBundle>> installedBundles() =>
      _serial(() async => List.unmodifiable(_bundles.values));

  Future<InstalledModelBundle?> activeBundle(String bundleId) =>
      _serial(() async => _bundles[_active[bundleId]]);

  Future<InstalledModelBundle> importDirectory({
    required String sourceDirectory,
    required ModelManifest manifest,
    ModelInstallCancellation? cancellation,
    void Function(ModelInstallProgress)? onProgress,
  }) => _serial(() async {
    _requireWritable();
    cancellation?.throwIfCancelled();
    final existing = _bundles[manifest.storageKey];
    if (existing != null) {
      await _verify(existing, cancellation);
      return existing;
    }
    final source = await _canonicalDirectory(sourceDirectory);
    if (p.equals(source, rootPath) ||
        p.isWithin(rootPath, source) ||
        p.isWithin(source, rootPath)) {
      throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
    }
    final stored = _bundles.values.fold<int>(
      0,
      (sum, item) => sum + item.manifest.totalBytes,
    );
    if (stored + manifest.totalBytes > maxStoredBytes) {
      throw const ModelStoreException(ModelStoreErrorCode.storageLimit);
    }
    final space = _availableBytes;
    if (space != null &&
        await space() < manifest.totalBytes + maxModelManifestBytes) {
      throw const ModelStoreException(ModelStoreErrorCode.insufficientSpace);
    }
    final stage = p.join(rootPath, 'staging', _nonce());
    final destination = p.join(rootPath, 'bundles', manifest.storageKey);
    await _assertStoreDirectories();
    await Directory(stage).create();
    Object? primaryError;
    try {
      await _runWorker(
        _IoRequest(source, stage, manifest, true),
        cancellation,
        onProgress,
      );
      cancellation?.throwIfCancelled();
      await _assertStoreDirectories();
      if (await FileSystemEntity.type(destination, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const ModelStoreException(ModelStoreErrorCode.integrityMismatch);
      }
      // Same filesystem, new immutable name: readers never see a partial copy.
      await Directory(stage).rename(destination);
      final installed = InstalledModelBundle._(this, manifest, destination);
      _bundles[installed.storageKey] = installed;
      return installed;
    } catch (error) {
      primaryError = error;
      rethrow;
    } finally {
      try {
        if (await FileSystemEntity.type(stage, followLinks: false) ==
            FileSystemEntityType.directory) {
          await Directory(stage).delete(recursive: true);
        }
      } on FileSystemException {
        _needsRecovery = true;
        _recoveryWarnings.add(ModelStoreErrorCode.ioFailure);
        if (primaryError == null) {
          throw const ModelStoreException(ModelStoreErrorCode.ioFailure);
        }
      }
    }
  });

  Future<ModelBundleLease> lease(
    InstalledModelBundle bundle, {
    ModelInstallCancellation? cancellation,
  }) => _serial(() => _leaseVerified(bundle, cancellation));

  Future<ModelBundleLease> acquire(
    String bundleId, {
    ModelInstallCancellation? cancellation,
  }) => _serial(() async {
    final bundle = _bundles[_active[bundleId]];
    if (bundle == null) {
      throw const ModelStoreException(ModelStoreErrorCode.notActive);
    }
    return _leaseVerified(bundle, cancellation);
  });

  Future<ModelBundleLease> _leaseVerified(
    InstalledModelBundle bundle,
    ModelInstallCancellation? token,
  ) async {
    _owned(bundle);
    await _verify(bundle, token);
    token?.throwIfCancelled();
    _leases.update(bundle.storageKey, (value) => value + 1, ifAbsent: () => 1);
    return ModelBundleLease._(this, bundle);
  }

  Future<void> _verify(
    InstalledModelBundle bundle,
    ModelInstallCancellation? token,
  ) async {
    await _assertStoreDirectories();
    await _runWorker(
      _IoRequest(bundle.directoryPath, null, bundle.manifest, false),
      token,
      null,
    );
  }

  void _owned(InstalledModelBundle bundle) {
    if (!identical(bundle._store, this) ||
        !identical(_bundles[bundle.storageKey], bundle)) {
      throw const ModelStoreException(ModelStoreErrorCode.foreignBundle);
    }
  }

  void _release(String key) {
    final count = _leases[key];
    if (count == null || count < 1) {
      throw StateError('Model lease ownership was lost.');
    }
    if (count == 1) {
      _leases.remove(key);
    } else {
      _leases[key] = count - 1;
    }
  }

  Future<void> activate(
    InstalledModelBundle bundle, {
    required Future<void> Function(ModelBundleLease) smokeTest,
    ModelInstallCancellation? cancellation,
  }) => activateAll(
    [bundle],
    smokeTest: (leases) => smokeTest(leases.single),
    cancellation: cancellation,
  );

  /// Atomically publishes one complete active-bundle snapshot. Callback-created
  /// owners must be drained before the callback completes, including on failure.
  /// The callback consumes supplied leases; do not recursively call store APIs.
  Future<void> activateAll(
    List<InstalledModelBundle> bundles, {
    required Future<void> Function(List<ModelBundleLease>) smokeTest,
    ModelInstallCancellation? cancellation,
  }) {
    // Snapshot before queuing or awaiting any work. Caller mutation cannot
    // change which verified selection is eventually published.
    final selection = List<InstalledModelBundle>.unmodifiable(bundles);
    return _serial(() async {
      _requireWritable();
      cancellation?.throwIfCancelled();
      if (selection.isEmpty ||
          selection.length > 128 ||
          selection.map((bundle) => bundle.manifest.bundleId).toSet().length !=
              selection.length) {
        throw const ModelStoreException(ModelStoreErrorCode.invalidManifest);
      }
      for (final bundle in selection) {
        _owned(bundle);
        final old = _active[bundle.manifest.bundleId];
        if (old != null &&
            old != bundle.storageKey &&
            (_leases[old] ?? 0) > 0) {
          throw const ModelStoreException(ModelStoreErrorCode.inUse);
        }
      }
      final held = <ModelBundleLease>[];
      try {
        for (final bundle in selection) {
          held.add(await _leaseVerified(bundle, cancellation));
        }
        try {
          await smokeTest(List.unmodifiable(held));
        } catch (_) {
          cancellation?.throwIfCancelled();
          throw const ModelStoreException(ModelStoreErrorCode.smokeTestFailed);
        }
        cancellation?.throwIfCancelled();
        final next = Map<String, String>.from(_active);
        for (final bundle in selection) {
          next[bundle.manifest.bundleId] = bundle.storageKey;
        }
        if (next.length > 128) {
          throw const ModelStoreException(ModelStoreErrorCode.storageLimit);
        }
        await _commitActive(next);
      } finally {
        for (final lease in held) {
          await lease.release();
        }
      }
    });
  }

  Future<void> remove(InstalledModelBundle bundle) => _serial(() async {
    _requireWritable();
    _owned(bundle);
    if ((_leases[bundle.storageKey] ?? 0) > 0 ||
        _active.containsValue(bundle.storageKey)) {
      throw const ModelStoreException(ModelStoreErrorCode.inUse);
    }
    await _assertStoreDirectories();
    await _canonicalDirectory(bundle.directoryPath);
    await Directory(bundle.directoryPath).delete(recursive: true);
    _bundles.remove(bundle.storageKey);
  });

  /// Remove only the activation pointer. Unleased immutable files remain until
  /// explicitly removed, permitting deliberate rollback to a previous bundle.
  Future<void> deactivate(String bundleId) => _serial(() async {
    _requireWritable();
    final key = _active[bundleId];
    if (key == null) return;
    if ((_leases[key] ?? 0) > 0) {
      throw const ModelStoreException(ModelStoreErrorCode.inUse);
    }
    await _commitActive(Map<String, String>.from(_active)..remove(bundleId));
  });

  void _requireWritable() {
    if (_needsRecovery) {
      throw const ModelStoreException(ModelStoreErrorCode.ioFailure);
    }
  }

  Future<void> close() => _serial(() async {
    if (_closed) return;
    if (_leases.isNotEmpty) {
      throw const ModelStoreException(ModelStoreErrorCode.inUse);
    }
    await _lock.unlock();
    await _lock.close();
    _closed = true;
    _openRoots.remove(rootPath);
  }, permitClosed: true);

  Future<void> _assertStoreDirectories() async {
    if (await _canonicalDirectory(rootPath) != rootPath) {
      throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
    }
    for (final name in ['bundles', 'staging', 'activations']) {
      if (await _canonicalDirectory(p.join(rootPath, name)) !=
          p.join(rootPath, name)) {
        throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
      }
    }
  }

  Future<void> _recover() async {
    for (final name in ['bundles', 'staging', 'activations']) {
      final directory = p.join(rootPath, name);
      final type = await FileSystemEntity.type(directory, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        await Directory(directory).create();
      } else if (type != FileSystemEntityType.directory) {
        throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
      }
    }
    await _assertStoreDirectories();
    // The store lock proves no cooperating installer still owns these stages.
    await for (final entity in Directory(
      p.join(rootPath, 'staging'),
    ).list(followLinks: false)) {
      await entity.delete(recursive: entity is Directory);
    }
    await for (final entity in Directory(
      p.join(rootPath, 'bundles'),
    ).list(followLinks: false)) {
      if (entity is! Directory) {
        _recoveryWarnings.add(ModelStoreErrorCode.invalidPath);
        continue;
      }
      try {
        final manifest = await ModelManifest.read(
          p.join(entity.path, '_manifest.json'),
        );
        if (manifest.storageKey != p.basename(entity.path)) {
          throw const ModelStoreException(
            ModelStoreErrorCode.integrityMismatch,
          );
        }
        _bundles[manifest.storageKey] = InstalledModelBundle._(
          this,
          manifest,
          entity.path,
        );
      } on ModelStoreException catch (error) {
        _recoveryWarnings.add(error.code);
      }
    }
    final records = <File>[];
    await for (final entity in Directory(
      p.join(rootPath, 'activations'),
    ).list(followLinks: false)) {
      if (entity is File && entity.path.endsWith('.part')) {
        await entity.delete();
        continue;
      }
      if (entity is! File ||
          !RegExp(
            r'^\d{16}-[0-9a-f]{32}\.json$',
          ).hasMatch(p.basename(entity.path))) {
        _recoveryWarnings.add(ModelStoreErrorCode.invalidPath);
        continue;
      }
      records.add(entity);
      if (records.length > 4096) {
        throw const ModelStoreException(ModelStoreErrorCode.storageLimit);
      }
    }
    records.sort((a, b) => b.path.compareTo(a.path));
    for (final record in records) {
      final generation = int.parse(p.basename(record.path).substring(0, 16));
      try {
        final json = await _readActivationRecord(record);
        if (json is! Map<String, dynamic> ||
            json['schemaVersion'] != 1 ||
            json['generation'] != generation ||
            json['active'] is! Map<String, dynamic>) {
          throw const FormatException();
        }
        final active = Map<String, String>.from(json['active'] as Map);
        if (active.length > 128 ||
            active.entries.any(
              (entry) => _bundles[entry.value]?.manifest.bundleId != entry.key,
            )) {
          throw const FormatException();
        }
        final payload = jsonEncode({
          'schemaVersion': 1,
          'generation': generation,
          'active': active,
        });
        if (json['sha256'] != sha256.convert(utf8.encode(payload)).toString()) {
          throw const FormatException();
        }
        _generation = generation;
        _currentRecordPath = record.path;
        _active.addAll(active);
        break;
      } catch (_) {
        _recoveryWarnings.add(ModelStoreErrorCode.integrityMismatch);
      }
    }
  }

  Future<void> _commitActive(Map<String, String> next) async {
    await _assertStoreDirectories();
    if (_generation >= 9999999999999999) {
      throw const ModelStoreException(ModelStoreErrorCode.storageLimit);
    }
    final previousRecordPath = _currentRecordPath;
    final ordered = Map<String, String>.fromEntries(
      next.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
    );
    final generation = _generation + 1;
    final payload = {
      'schemaVersion': 1,
      'generation': generation,
      'active': ordered,
    };
    final data = {
      ...payload,
      'sha256': sha256.convert(utf8.encode(jsonEncode(payload))).toString(),
    };
    final name = '${generation.toString().padLeft(16, '0')}-${_nonce()}';
    final temporary = File(p.join(rootPath, 'activations', '$name.part'));
    final target = p.join(rootPath, 'activations', '$name.json');
    try {
      await temporary.writeAsString(jsonEncode(data), flush: true);
      await temporary.rename(target);
      _active
        ..clear()
        ..addAll(ordered);
      _generation = generation;
      _currentRecordPath = target;
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
    // Keep the current and immediately preceding snapshot. Retention is
    // bounded; a pruning failure cannot retroactively undo a committed switch.
    try {
      final records = <File>[];
      await for (final entity in Directory(
        p.join(rootPath, 'activations'),
      ).list(followLinks: false)) {
        if (entity is File &&
            RegExp(
              r'^\d{16}-[0-9a-f]{32}\.json$',
            ).hasMatch(p.basename(entity.path))) {
          records.add(entity);
        }
      }
      for (final record in records) {
        if (record.path != target && record.path != previousRecordPath) {
          await record.delete();
        }
      }
    } on FileSystemException {
      _recoveryWarnings.add(ModelStoreErrorCode.ioFailure);
    }
  }
}

String _nonce() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

Future<Object?> _readActivationRecord(File record) async {
  const limit = 128 * 1024;
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in record.openRead(0, limit + 1)) {
    bytes.add(chunk);
    if (bytes.length > limit) throw const FormatException();
  }
  return jsonDecode(utf8.decode(bytes.takeBytes()));
}

Future<String> _canonicalDirectory(String value) async {
  if (!p.isAbsolute(value) ||
      value.contains('\u0000') ||
      await FileSystemEntity.type(value, followLinks: false) !=
          FileSystemEntityType.directory) {
    throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
  }
  return Directory(value).resolveSymbolicLinks();
}

Future<File> _checkedFile(String root, String relative) async {
  validateModelRelativePath(relative);
  var current = root;
  final parts = relative.split('/');
  for (var i = 0; i < parts.length; i++) {
    current = p.join(current, parts[i]);
    final expected = i == parts.length - 1
        ? FileSystemEntityType.file
        : FileSystemEntityType.directory;
    final type = await FileSystemEntity.type(current, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw const ModelStoreException(ModelStoreErrorCode.missingFile);
    }
    if (type != expected) {
      throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
    }
  }
  final resolved = await File(current).resolveSymbolicLinks();
  if (!p.isWithin(root, resolved) || resolved != current) {
    throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
  }
  return File(current);
}

final class _IoRequest {
  const _IoRequest(this.source, this.destination, this.manifest, this.copy);
  final String source;
  final String? destination;
  final ModelManifest manifest;
  final bool copy;
}

final class _WorkerStart {
  const _WorkerStart(this.request, this.replies, this.cancelled);
  final _IoRequest request;
  final SendPort replies;
  final bool cancelled;
}

Future<void> _runWorker(
  _IoRequest request,
  ModelInstallCancellation? cancellation,
  void Function(ModelInstallProgress)? onProgress,
) async {
  cancellation?.throwIfCancelled();
  final messages = ReceivePort();
  final finished = Completer<void>();
  final exited = Completer<void>();
  SendPort? commands;
  void cancel() => commands?.send('cancel');
  cancellation?._listeners.add(cancel);
  final subscription = messages.listen((dynamic message) {
    if (message == null) {
      if (!exited.isCompleted) exited.complete();
      if (!finished.isCompleted) {
        finished.completeError(
          const ModelStoreException(ModelStoreErrorCode.workerFailed),
        );
      }
    } else if (message is SendPort) {
      commands = message;
      if (cancellation?.isCancelled ?? false) cancel();
    } else if (message is ModelInstallProgress) {
      try {
        onProgress?.call(message);
      } catch (_) {
        /* Observers do not own installation. */
      }
    } else if (message == 'done') {
      if (!finished.isCompleted) finished.complete();
    } else if (message is ModelStoreException) {
      if (!finished.isCompleted) finished.completeError(message);
    } else {
      if (!finished.isCompleted) {
        finished.completeError(
          const ModelStoreException(ModelStoreErrorCode.workerFailed),
        );
      }
    }
  });
  finished.future.ignore();
  var spawned = false;
  try {
    await Isolate.spawn(
      _ioWorker,
      _WorkerStart(
        request,
        messages.sendPort,
        cancellation?.isCancelled ?? false,
      ),
      onExit: messages.sendPort,
      onError: messages.sendPort,
      errorsAreFatal: true,
      debugName: 'stt_tts.models',
    );
    spawned = true;
    await finished.future;
  } on ModelStoreException {
    rethrow;
  } catch (_) {
    throw const ModelStoreException(ModelStoreErrorCode.workerFailed);
  } finally {
    if (spawned) await exited.future;
    cancellation?._listeners.remove(cancel);
    await subscription.cancel();
    messages.close();
  }
}

final class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

@pragma('vm:entry-point')
Future<void> _ioWorker(_WorkerStart start) async {
  final commands = ReceivePort();
  var cancelled = start.cancelled;
  final subscription = commands.listen((message) {
    if (message == 'cancel') cancelled = true;
  });
  start.replies.send(commands.sendPort);
  void checkCancelled() {
    if (cancelled) {
      throw const ModelStoreException(ModelStoreErrorCode.cancelled);
    }
  }

  final request = start.request;
  var bytes = 0;
  var files = 0;
  final progressClock = Stopwatch()..start();
  try {
    final source = await _canonicalDirectory(request.source);
    if (source != request.source) {
      throw const ModelStoreException(ModelStoreErrorCode.invalidPath);
    }
    for (final entry in request.manifest.files) {
      checkCancelled();
      final input = await _checkedFile(source, entry.path);
      final before = await input.stat();
      if (before.size != entry.bytes) {
        throw const ModelStoreException(ModelStoreErrorCode.integrityMismatch);
      }
      RandomAccessFile? output;
      final digest = _DigestSink();
      final hash = sha256.startChunkedConversion(digest);
      var copied = 0;
      try {
        if (request.copy) {
          final target = File(
            p.joinAll([request.destination!, ...entry.path.split('/')]),
          );
          await target.parent.create(recursive: true);
          output = await target.open(mode: FileMode.writeOnly);
        }
        await for (final chunk in input.openRead(0, entry.bytes + 1)) {
          checkCancelled();
          copied += chunk.length;
          if (copied > entry.bytes) {
            throw const ModelStoreException(ModelStoreErrorCode.sourceChanged);
          }
          hash.add(chunk);
          if (output != null) await output.writeFrom(chunk);
          bytes += chunk.length;
          if (progressClock.elapsedMilliseconds >= 100) {
            start.replies.send(
              ModelInstallProgress(
                completedBytes: bytes,
                totalBytes: request.manifest.totalBytes,
                completedFiles: files,
                totalFiles: request.manifest.files.length,
              ),
            );
            progressClock.reset();
          }
        }
        hash.close();
        await output?.flush();
      } finally {
        await output?.close();
      }
      checkCancelled();
      await _checkedFile(source, entry.path);
      final after = await input.stat();
      if (before.size != after.size || before.modified != after.modified) {
        throw const ModelStoreException(ModelStoreErrorCode.sourceChanged);
      }
      if (copied != entry.bytes || digest.value.toString() != entry.sha256) {
        throw const ModelStoreException(ModelStoreErrorCode.integrityMismatch);
      }
      files++;
    }
    checkCancelled();
    if (request.copy) {
      await File(
        p.join(request.destination!, '_manifest.json'),
      ).writeAsString(request.manifest.canonicalJson, flush: true);
    }
    start.replies.send(
      ModelInstallProgress(
        completedBytes: bytes,
        totalBytes: request.manifest.totalBytes,
        completedFiles: files,
        totalFiles: request.manifest.files.length,
      ),
    );
    start.replies.send('done');
  } on ModelStoreException catch (error) {
    start.replies.send(error);
  } catch (_) {
    start.replies.send(
      const ModelStoreException(ModelStoreErrorCode.ioFailure),
    );
  } finally {
    await subscription.cancel();
    commands.close();
  }
}

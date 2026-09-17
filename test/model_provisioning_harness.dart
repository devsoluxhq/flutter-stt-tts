import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:stt_tts/models.dart';

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

Future<void> expectCode(
  FutureOr<void> Function() operation,
  ModelStoreErrorCode code,
) async {
  try {
    await operation();
  } on ModelStoreException catch (error) {
    check(error.code == code, 'Expected $code, received ${error.code}.');
    return;
  }
  throw StateError('Expected $code but the operation succeeded.');
}

Future<ModelManifest> fixture(
  Directory directory, {
  String id = 'text-test',
  String version = '1',
  String content = 'Synthetic test bytes, not an inference model.',
  int? largeBytes,
}) async {
  await directory.create(recursive: true);
  final bytes =
      largeBytes == null ? utf8.encode(content) : Uint8List(largeBytes)
        ..fillRange(0, largeBytes ?? 0, 42);
  await File(p.join(directory.path, 'model.litertlm'))
      .writeAsBytes(bytes, flush: true);
  return ModelManifest.fromJson({
    'schemaVersion': 1,
    'bundleId': id,
    'bundleVersion': version,
    'engine': 'litertlm',
    'family': 'qwen3',
    'textOnly': true,
    'files': [
      {
        'role': 'model',
        'path': 'model.litertlm',
        'bytes': bytes.length,
        'sha256': sha256.convert(bytes).toString(),
      },
    ],
    'licenses': [
      'Test fixture created by the regression harness; not a distributed model.',
    ],
    'languages': ['en'],
    'backends': ['cpu'],
    'contextTokens': 2048,
  });
}

Future<void> main() async {
  var passed = 0;
  Future<void> run(String name, Future<void> Function(Directory) action) async {
    final root = await Directory.systemTemp.createTemp('stt-tts-model-test-');
    try {
      await action(root).timeout(const Duration(seconds: 60));
      passed++;
      stdout.writeln('PASS $name');
    } finally {
      await root.delete(recursive: true);
    }
  }

  await run(
    'strict manifest rejects traversal, aliases and incompatible roles',
    (root) async {
      final manifest = await fixture(Directory(p.join(root.path, 'source')));
      for (final path in [
        '/absolute',
        '../escape',
        'nested/../escape',
        'C:/model',
        'dir\\file',
        'NUL.txt',
        'model.',
        'dir//file',
        '_manifest.json',
        'manifest.json/model',
        'mödell.litertlm',
      ]) {
        final json = manifest.toJson();
        final entry = {...manifest.files.single.toJson(), 'path': path};
        json['files'] = [entry];
        try {
          ModelManifest.fromJson(json);
          throw StateError('Unsafe path accepted: $path');
        } on ModelStoreException catch (error) {
          check(
            {
              ModelStoreErrorCode.invalidManifest,
              ModelStoreErrorCode.invalidPath,
            }.contains(error.code),
            'Wrong path error.',
          );
        }
      }
      final duplicate = manifest.toJson()
        ..['files'] = [
          manifest.files.single.toJson(),
          {
            ...manifest.files.single.toJson(),
            'role': 'resource',
            'path': 'MODEL.LITERTLM',
          },
        ];
      await expectCode(() {
        ModelManifest.fromJson(duplicate);
      }, ModelStoreErrorCode.invalidManifest);
      final wrongRole = manifest.toJson()
        ..['files'] = [
          manifest.files.single.toJson(),
          {
            ...manifest.files.single.toJson(),
            'role': 'encoder',
            'path': 'encoder.onnx',
          },
        ];
      await expectCode(() {
        ModelManifest.fromJson(wrongRole);
      }, ModelStoreErrorCode.invalidManifest);
    },
  );

  await run(
    'offline import, worker digest verification, immutable copy and lease paths',
    (root) async {
      final source = Directory(p.join(root.path, 'source'));
      final manifest = await fixture(source);
      final store = await ModelBundleStore.open(
        rootPath: p.join(root.path, 'store'),
      );
      final installed = await store.importDirectory(
        sourceDirectory: source.path,
        manifest: manifest,
      );
      final lease = await store.lease(installed);
      final copied = lease.pathForRole('model');
      check(p.isAbsolute(copied), 'Native model path is not absolute.');
      check(
        sha256.convert(await File(copied).readAsBytes()).toString() ==
            manifest.files.single.sha256,
        'Copied model differs.',
      );
      await File(p.join(source.path, 'model.litertlm'))
          .writeAsString('Changed import source.');
      check(
        sha256.convert(await File(copied).readAsBytes()).toString() ==
            manifest.files.single.sha256,
        'Installed model aliases source.',
      );
      await lease.release();
      await expectCode(() {
        lease.pathForRole('model');
      }, ModelStoreErrorCode.closed);
      await store.close();
    },
  );

  await run('incorrect digest or size rolls back staging and never activates', (
    root,
  ) async {
    final source = Directory(p.join(root.path, 'source'));
    final manifest = await fixture(source);
    final store = await ModelBundleStore.open(
      rootPath: p.join(root.path, 'store'),
    );
    final json = manifest.toJson()
      ..['files'] = [
        {...manifest.files.single.toJson(), 'sha256': '0' * 64},
      ];
    await expectCode(
      () => store.importDirectory(
        sourceDirectory: source.path,
        manifest: ModelManifest.fromJson(json),
      ),
      ModelStoreErrorCode.integrityMismatch,
    );
    check(
      (await store.installedBundles()).isEmpty,
      'Invalid bundle committed.',
    );
    check(
      await Directory(p.join(store.rootPath, 'staging')).list().isEmpty,
      'Failed stage leaked.',
    );
    final size = manifest.toJson()
      ..['files'] = [
        {
          ...manifest.files.single.toJson(),
          'bytes': manifest.files.single.bytes + 1,
        },
      ];
    await expectCode(
      () => store.importDirectory(
        sourceDirectory: source.path,
        manifest: ModelManifest.fromJson(size),
      ),
      ModelStoreErrorCode.integrityMismatch,
    );
    await store.close();
  });

  await run('source symlink cannot escape the selected directory', (
    root,
  ) async {
    final source = Directory(p.join(root.path, 'source'));
    final manifest = await fixture(source);
    final external = File(p.join(root.path, 'outside.litertlm'));
    await File(p.join(source.path, 'model.litertlm')).rename(external.path);
    await Link(p.join(source.path, 'model.litertlm')).create(external.path);
    final store = await ModelBundleStore.open(
      rootPath: p.join(root.path, 'store'),
    );
    await expectCode(
      () => store.importDirectory(
        sourceDirectory: source.path,
        manifest: manifest,
      ),
      ModelStoreErrorCode.invalidPath,
    );
    check(await external.exists(), 'Rejected source changed external data.');
    await store.close();
  });

  await run('cancellation before and during copy leaves no committed bundle', (
    root,
  ) async {
    final source = Directory(p.join(root.path, 'source'));
    final manifest = await fixture(source, largeBytes: 32 * 1024 * 1024);
    final store = await ModelBundleStore.open(
      rootPath: p.join(root.path, 'store'),
    );
    final before = ModelInstallCancellation()..cancel();
    await expectCode(
      () => store.importDirectory(
        sourceDirectory: source.path,
        manifest: manifest,
        cancellation: before,
      ),
      ModelStoreErrorCode.cancelled,
    );
    final during = ModelInstallCancellation();
    var observedProgress = false;
    await expectCode(
      () => store.importDirectory(
        sourceDirectory: source.path,
        manifest: manifest,
        cancellation: during,
        onProgress: (progress) {
          observedProgress = true;
          during.cancel();
        },
      ),
      ModelStoreErrorCode.cancelled,
    );
    check(observedProgress, 'No worker progress was observed.');
    check(
      (await store.installedBundles()).isEmpty,
      'Cancelled model became installed.',
    );
    check(
      await Directory(p.join(store.rootPath, 'staging')).list().isEmpty,
      'Cancelled stage leaked.',
    );
    await store.close();
  });

  await run('active leases block replacement, removal and store closure', (
    root,
  ) async {
    final source = Directory(p.join(root.path, 'source'));
    final manifest = await fixture(source);
    final store = await ModelBundleStore.open(
      rootPath: p.join(root.path, 'store'),
    );
    final first = await store.importDirectory(
      sourceDirectory: source.path,
      manifest: manifest,
    );
    await store.activate(first, smokeTest: (_) async {});
    final held = await store.acquire(manifest.bundleId);
    final nextManifest = await fixture(
      source,
      version: '2',
      content: 'Different synthetic test model bytes.',
    );
    final next = await store.importDirectory(
      sourceDirectory: source.path,
      manifest: nextManifest,
    );
    await expectCode(
      () => store.activate(next, smokeTest: (_) async {}),
      ModelStoreErrorCode.inUse,
    );
    await expectCode(() => store.remove(first), ModelStoreErrorCode.inUse);
    await expectCode(store.close, ModelStoreErrorCode.inUse);
    await held.release();
    await store.activate(next, smokeTest: (_) async {});
    check(
      (await store.activeBundle(manifest.bundleId))!.storageKey ==
          next.storageKey,
      'Activation did not switch version.',
    );
    await store.remove(first);
    await expectCode(() => store.remove(next), ModelStoreErrorCode.inUse);
    await store.close();
    await store.close();
  });

  await run('multi-bundle activation commits all or none after smoke test', (
    root,
  ) async {
    final store = await ModelBundleStore.open(
      rootPath: p.join(root.path, 'store'),
    );
    final installed = <InstalledModelBundle>[];
    for (final id in ['alpha', 'beta', 'gamma']) {
      final source = Directory(p.join(root.path, id));
      final manifest = await fixture(source, id: id);
      installed.add(
        await store.importDirectory(
          sourceDirectory: source.path,
          manifest: manifest,
        ),
      );
    }
    await expectCode(
      () => store.activateAll(
        installed,
        smokeTest: (_) async {
          throw StateError('Smoke failed.');
        },
      ),
      ModelStoreErrorCode.smokeTestFailed,
    );
    check(
      await store.activeBundle('alpha') == null &&
          await store.activeBundle('beta') == null,
      'Failed smoke published partial state.',
    );
    check(store.liveLeaseCount == 0, 'Smoke leases leaked.');
    await store.activateAll(
      installed,
      smokeTest: (leases) async {
        check(leases.length == 3, 'Smoke did not receive complete set.');
        check(
          leases.every(
            (lease) => File(lease.pathForRole('model')).existsSync(),
          ),
          'Smoke got missing files.',
        );
      },
    );
    check(
      await Directory(p.join(store.rootPath, 'activations')).list().length == 1,
      'Activation was not one transaction record.',
    );
    await store.close();
    final reopened = await ModelBundleStore.open(
      rootPath: p.join(root.path, 'store'),
    );
    for (final id in ['alpha', 'beta', 'gamma']) {
      check(
        await reopened.activeBundle(id) != null,
        'Committed snapshot lost $id.',
      );
    }
    await reopened.close();
  });

  await run(
    'restart removes interrupted stages and keeps previous valid snapshot',
    (root) async {
      final source = Directory(p.join(root.path, 'source'));
      final manifest = await fixture(source);
      final store = await ModelBundleStore.open(
        rootPath: p.join(root.path, 'store'),
      );
      final bundle = await store.importDirectory(
        sourceDirectory: source.path,
        manifest: manifest,
      );
      await store.activate(bundle, smokeTest: (_) async {});
      final storeRoot = store.rootPath;
      await store.close();
      await Directory(p.join(storeRoot, 'staging', 'interrupted')).create();
      await File(p.join(storeRoot, 'staging', 'interrupted', 'partial'))
          .writeAsString('Partial data');
      await File(p.join(storeRoot, 'activations', 'interrupted.part'))
          .writeAsString('Partial metadata');
      await File(
        p.join(storeRoot, 'activations', '0000000000000002-${'a' * 32}.json'),
      ).writeAsString('{corrupt');
      final recovered = await ModelBundleStore.open(rootPath: storeRoot);
      check(
        await Directory(p.join(storeRoot, 'staging')).list().isEmpty,
        'Interrupted stage survived recovery.',
      );
      check(
        (await recovered.activeBundle(manifest.bundleId))!.storageKey ==
            bundle.storageKey,
        'Previous activation was lost.',
      );
      check(
        recovered.recoveryWarnings.contains(
          ModelStoreErrorCode.integrityMismatch,
        ),
        'Corruption was silently ignored.',
      );
      await recovered.close();
    },
  );

  await run('tampered installed data is rejected before lease acquisition', (
    root,
  ) async {
    final source = Directory(p.join(root.path, 'source'));
    final manifest = await fixture(source);
    final store = await ModelBundleStore.open(
      rootPath: p.join(root.path, 'store'),
    );
    final bundle = await store.importDirectory(
      sourceDirectory: source.path,
      manifest: manifest,
    );
    await File(p.join(bundle.directoryPath, 'model.litertlm'))
        .writeAsBytes(List.filled(manifest.files.single.bytes, 0));
    await expectCode(
      () => store.lease(bundle),
      ModelStoreErrorCode.integrityMismatch,
    );
    check(store.liveLeaseCount == 0, 'Failed verification created a lease.');
    await store.close();
  });

  await run('store lock and capacity failures are recoverable', (root) async {
    final source = Directory(p.join(root.path, 'source'));
    final manifest = await fixture(source);
    final rootPath = p.join(root.path, 'store');
    final store = await ModelBundleStore.open(
      rootPath: rootPath,
      maxStoredBytes: 1,
    );
    await expectCode(
      () => ModelBundleStore.open(rootPath: rootPath),
      ModelStoreErrorCode.storeLocked,
    );
    await expectCode(
      () => store.importDirectory(
        sourceDirectory: source.path,
        manifest: manifest,
      ),
      ModelStoreErrorCode.storageLimit,
    );
    await store.close();
    final lowSpace = await ModelBundleStore.open(
      rootPath: rootPath,
      availableBytes: () async => 1,
    );
    await expectCode(
      () => lowSpace.importDirectory(
        sourceDirectory: source.path,
        manifest: manifest,
      ),
      ModelStoreErrorCode.insufficientSpace,
    );
    await lowSpace.close();
    final normal = await ModelBundleStore.open(rootPath: rootPath);
    await normal.importDirectory(
      sourceDirectory: source.path,
      manifest: manifest,
    );
    await normal.close();
  });

  await run('bounded manifest read and more than 256 phonemizer entries', (
    root,
  ) async {
    final source = Directory(p.join(root.path, 'source'));
    final initial = await fixture(source);
    final data = utf8.encode('Test resource');
    final files = <Map<String, Object?>>[
      {...initial.files.single.toJson(), 'path': 'voice.onnx'},
      {
        'role': 'tokens',
        'path': 'tokens.txt',
        'bytes': data.length,
        'sha256': sha256.convert(data).toString(),
      },
      for (var i = 0; i < 300; i++)
        {
          'role': 'phonemizer',
          'path': 'espeak-ng-data/lang/file-$i',
          'bytes': data.length,
          'sha256': sha256.convert(data).toString(),
        },
    ];
    final json = initial.toJson()
      ..['engine'] = 'sherpa-onnx-c-api'
      ..['family'] = 'piper'
      ..['files'] = files
      ..['sampleRate'] = 22050
      ..['channels'] = 1;
    json.remove('textOnly');
    json.remove('contextTokens');
    final path = p.join(source.path, 'manifest.json');
    await File(path).writeAsString(jsonEncode(json));
    final manifest = await ModelManifest.read(path);
    check(
      manifest.files.length == 302 && manifest.hasPhonemizer,
      'Full phonemizer inventory rejected.',
    );
    check(manifest.fingerprint.length == 64, 'Manifest identity missing.');
    final oversized = File(p.join(source.path, 'oversized.json'));
    await oversized.writeAsBytes(Uint8List(maxModelManifestBytes + 1));
    await expectCode(
      () => ModelManifest.read(oversized.path),
      ModelStoreErrorCode.invalidManifest,
    );
  });

  await run('activation selection is snapshotted before caller mutation', (
    root,
  ) async {
    final sourceA = Directory(p.join(root.path, 'a'));
    final sourceB = Directory(p.join(root.path, 'b'));
    final manifestA = await fixture(sourceA, id: 'selected');
    final manifestB = await fixture(sourceB, id: 'unverified');
    final store = await ModelBundleStore.open(
      rootPath: p.join(root.path, 'store'),
    );
    final a = await store.importDirectory(
      sourceDirectory: sourceA.path,
      manifest: manifestA,
    );
    final b = await store.importDirectory(
      sourceDirectory: sourceB.path,
      manifest: manifestB,
    );
    final selection = [a];
    await store.activateAll(
      selection,
      smokeTest: (leases) async {
        check(
          leases.single.bundle.storageKey == a.storageKey,
          'Wrong bundle reached smoke test.',
        );
        selection[0] = b;
      },
    );
    check(
      (await store.activeBundle('selected'))?.storageKey == a.storageKey,
      'Verified selection was replaced.',
    );
    check(
      await store.activeBundle('unverified') == null,
      'Unverified selection became active.',
    );
    await store.close();
  });

  await run('corrupt high generation cannot poison future activation', (
    root,
  ) async {
    final source = Directory(p.join(root.path, 'source'));
    final manifest = await fixture(source);
    final path = p.join(root.path, 'store');
    var store = await ModelBundleStore.open(rootPath: path);
    final bundle = await store.importDirectory(
      sourceDirectory: source.path,
      manifest: manifest,
    );
    await store.activate(bundle, smokeTest: (_) async {});
    await store.close();
    await File(p.join(path, 'activations', '9999999999999999-${'b' * 32}.json'))
        .writeAsString('{corrupt');
    await File(p.join(path, 'activations', '9999999999999998-${'c' * 32}.json'))
        .writeAsBytes(Uint8List(128 * 1024 + 1));
    store = await ModelBundleStore.open(rootPath: path);
    final current = (await store.activeBundle(manifest.bundleId))!;
    await store.activate(current, smokeTest: (_) async {});
    check(
      await Directory(p.join(path, 'activations')).list().length == 2,
      'Invalid history evicted the valid predecessor or was retained.',
    );
    await store.close();
    store = await ModelBundleStore.open(rootPath: path);
    check(
      await store.activeBundle(manifest.bundleId) != null,
      'New activation became unreadable.',
    );
    check(
      store.recoveryWarnings.isEmpty,
      'Poisoned record survived successful replacement.',
    );
    await store.close();
  });

  await run(
    'deactivation persists an empty snapshot without resurrecting models',
    (root) async {
      final source = Directory(p.join(root.path, 'source'));
      final manifest = await fixture(source);
      final path = p.join(root.path, 'store');
      var store = await ModelBundleStore.open(rootPath: path);
      final bundle = await store.importDirectory(
        sourceDirectory: source.path,
        manifest: manifest,
      );
      await store.activate(bundle, smokeTest: (_) async {});
      final held = await store.acquire(manifest.bundleId);
      await expectCode(
        () => store.deactivate(manifest.bundleId),
        ModelStoreErrorCode.inUse,
      );
      await held.release();
      await store.deactivate(manifest.bundleId);
      await store.remove(bundle);
      await store.close();
      store = await ModelBundleStore.open(rootPath: path);
      check(
        await store.activeBundle(manifest.bundleId) == null,
        'Removed model became active again.',
      );
      check(
        (await store.installedBundles()).isEmpty,
        'Removed model directory reappeared.',
      );
      await store.close();
    },
  );

  await run(
    'concurrent identical imports serialize and reuse immutable identity',
    (root) async {
      final source = Directory(p.join(root.path, 'source'));
      final manifest = await fixture(source);
      final store = await ModelBundleStore.open(
        rootPath: p.join(root.path, 'store'),
      );
      final results = await Future.wait([
        store.importDirectory(sourceDirectory: source.path, manifest: manifest),
        store.importDirectory(sourceDirectory: source.path, manifest: manifest),
      ]);
      check(
        identical(results[0], results[1]),
        'Duplicate install acquired a second identity.',
      );
      check(
        (await store.installedBundles()).length == 1,
        'Duplicate physical bundle was created.',
      );
      await store.close();
    },
  );

  await run('rejected lock symlink does not poison owner registration', (
    root,
  ) async {
    final path = p.join(root.path, 'store');
    await Directory(path).create();
    final outside = File(p.join(root.path, 'outside'));
    await outside.writeAsString('Do not modify.');
    final link = Link(p.join(path, '.store.lock'));
    await link.create(outside.path);
    await expectCode(
      () => ModelBundleStore.open(rootPath: path),
      ModelStoreErrorCode.invalidPath,
    );
    await link.delete();
    final store = await ModelBundleStore.open(rootPath: path);
    check(
      await outside.readAsString() == 'Do not modify.',
      'External lock target was changed.',
    );
    await store.close();
  });

  await run(
    'recursive activation callbacks fail promptly instead of deadlocking',
    (root) async {
      final source = Directory(p.join(root.path, 'source'));
      final manifest = await fixture(source);
      final store = await ModelBundleStore.open(
        rootPath: p.join(root.path, 'store'),
      );
      final bundle = await store.importDirectory(
        sourceDirectory: source.path,
        manifest: manifest,
      );
      await store.activate(
        bundle,
        smokeTest: (_) async {
          await expectCode(
            () => store.activeBundle(manifest.bundleId),
            ModelStoreErrorCode.reentrantOperation,
          );
        },
      );
      check(
        await store.activeBundle(manifest.bundleId) != null,
        'Handled callback misuse lost valid activation.',
      );
      await store.close();
    },
  );

  stdout.writeln(
    '$passed model provisioning groups passed against actual source.',
  );
}

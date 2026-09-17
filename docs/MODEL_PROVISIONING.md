# Offline model provisioning

The package implements local-directory import, integrity verification, immutable installation, atomic activation of a complete ASR/TTS/LLM selection, and explicit model leases. Import `package:stt_tts/models.dart` for the pure-Dart API. Import `package:stt_tts/models_flutter.dart` only when converting verified leases to `VoiceBrainConfig`.

Provisioning does not download models, invent model hashes, infer a model license, or assert that a renamed file is compatible with the selected engine. The application supplies genuine artifacts and their license references. The included manifest tool inventories the files actually present. The manifest establishes expected bytes; its trust must come from the application's distribution process or a separately authenticated source. SHA-256 integrity is not a digital signature.

## Manifest creation and supported profiles

Use `python3 tool/create_model_manifest.py --help` for the complete CLI. Supply the actual model's license/reference through `--license`; it is required. The CLI reads files in chunks, records byte lengths and SHA-256 values, detects source changes and symlinks, and writes `manifest.json` without overwriting an existing manifest unless `--replace` is explicitly supplied. Existing weights are never modified.

For example, the following command structure inventories a locally supplied Whisper export; replace the directory, model filenames, and license reference with the actual distribution's values:

```sh
python3 tool/create_model_manifest.py \
  --source /absolute/path/to/whisper-export \
  --bundle-id whisper-local --version 1.0.0 \
  --engine sherpa-onnx-c-api --family whisper \
  --file encoder=encoder.onnx --file decoder=decoder.onnx \
  --file tokens=tokens.txt --feature-dim 80 \
  --language en --license "$MODEL_LICENSE_REFERENCE"
```

For a Piper/VITS voice, declare its real output rate with `--sample-rate`, `model` and `tokens` files, and either `--file lexicon=lexicon.txt` or `--phonemizer espeak-ng-data`. The phonemizer option inventories every regular file recursively, including more than 256 files. For text reasoning choose `--engine litertlm`, an appropriate `--family`, `--file model=<actual-file>.litertlm`, and explicit `--text-only`. The text-only attestation is deployment metadata; final native/model artifact audits remain necessary.

| Family | Required singleton roles | Additional requirements |
|---|---|---|
| `whisper` | `encoder`, `decoder`, `tokens` | `sampleRate: 16000`, `channels: 1`, matching `featureDim` of 80 or 128 |
| `zipformer-transducer` | `encoder`, `decoder`, `joiner`, `tokens` | Offline transducer export, 16 kHz mono input |
| `zipformer-ctc` | `model`, `tokens` | Offline CTC export, 16 kHz mono input |
| `vits`, `piper` | `model`, `tokens` | `lexicon` or repeated `phonemizer` files; declared output rate and mono channels |
| `qwen3`, `gemma4` | `model` | `.litertlm` file, `textOnly: true`, matching runtime model type |
| `other-certified-text` | `model` | `.litertlm`, `textOnly: true`, explicit certified `ModelType` supplied to the converter |

Repeated `phonemizer`, `rule-fst`, `rule-far`, `resource`, and `license` entries are supported. Phonemizer paths must begin with `espeak-ng-data/`; preserve the upstream directory layout. Optional TTS rule files map to the actual comma-separated sherpa rule fields. The converter rejects a rule path containing a comma because that path cannot be represented unambiguously by the native configuration.

The schema remains version 1, with an explicit optional ASR `featureDim` and a larger file inventory limit. The typed parser is authoritative for semantic constraints beyond JSON Schema:

- At most 8,192 declared files, 32 GiB per file, and 128 GiB aggregate model bytes. The store can impose a smaller aggregate installed-byte budget.
- At most 8 MiB of input manifest JSON; `ModelManifest.read` parses and hashes its metadata in an isolate. Use this method for user-selected manifests rather than decoding a large JSON document on the UI isolate.
- File paths contain printable ASCII, forward-slash separators, at most 512 characters and 32 components. ASCII applies to filenames, not model text or language support.
- Absolute paths, drive/UNC paths, traversal, backslashes, control characters, Windows device names, trailing dots/spaces, reserved `manifest.json`/`_manifest.json` root components, case collisions, directory-case aliases, and file/parent collisions are rejected.
- Primary model roles are unique and must match the engine/family. ASR/TTS rates, text format, actual byte counts, and every declared hash are validated.
- Licenses, languages, backend declarations, quantization, context limits, and minimum-memory metadata are bounded and retained. These declarations do not replace real-device qualification.

## Application sequence

Choose application-support storage through the host's platform API, then pass an absolute directory to `ModelBundleStore.open`. Do not place the store in a purgeable cache. The selected import source must be separate from the store and cannot contain the store or be nested inside it.

```dart
final store = await ModelBundleStore.open(rootPath: absoluteSupportModelsPath);
final cancellation = ModelInstallCancellation();

final asrManifest = await ModelManifest.read(absoluteAsrManifestPath);
final ttsManifest = await ModelManifest.read(absoluteTtsManifestPath);
final textManifest = await ModelManifest.read(absoluteTextManifestPath);

final bundles = <InstalledModelBundle>[
  await store.importDirectory(
    sourceDirectory: absoluteAsrDirectory,
    manifest: asrManifest,
    cancellation: cancellation,
  ),
  await store.importDirectory(
    sourceDirectory: absoluteTtsDirectory,
    manifest: ttsManifest,
    cancellation: cancellation,
  ),
  await store.importDirectory(
    sourceDirectory: absoluteTextDirectory,
    manifest: textManifest,
    cancellation: cancellation,
  ),
];
```

Call `store.lease(bundle)` for each selected bundle. Each lease acquisition reads and verifies installed model bytes in a worker before returning. `pathForRole`, `pathsForRole`, and `phonemizerDataDirectory` resolve real absolute paths while the lease is held. The `.litertlm` file is not transferred in a Dart message; only bounded metadata and paths cross isolate boundaries.

Use `voiceBrainConfigFromBundles(asr: ..., tts: ..., brain: ...)` to construct the existing native facade configuration. It maps Whisper/transducer/CTC roles, ASR feature dimension, Piper/lexicon/rule resources, speaker selection, Qwen3/Gemma4 model type, declared context capacity and backend selection. CPU must be declared for the default audio path and possible LiteRT CPU fallback. This converter supports the certified CPU/GPU profiles; NPU needs a separate model/backend integration and qualification. The optional `availableMemoryBytes` argument checks the sum of declared minimum-memory requirements against a host-provided observation.

Initialize `LocalVoiceBrain` using the resulting config. Before activation, run real ASR, TTS and text smoke operations with the intended runtime artifacts, verify the reported TTS sample rate against the voice manifest, and check that cancellation/disposal acknowledge cleanup. A valid ONNX or LiteRT file header and matching SHA-256 do not prove operational compatibility.

Publish all three bundles with one call:

```dart
await store.activateAll(
  bundles,
  smokeTest: (verificationLeases) async {
    // Invoke the application's actual model-load/inference qualification here,
    // or confirm the already-held owners completed that qualification.
    await qualifySelectedModels(verificationLeases);
  },
  cancellation: cancellation,
);
```

`qualifySelectedModels` is an application callback, not a package function. The Flutter example supplies concrete native load/inference probes. Activation always awaits the required callback; it does not fabricate successful inference. `activate` is the single-bundle counterpart. Activation callbacks run inside the serialized mutation transaction and must not recursively call store APIs; a recursive call fails promptly with `reentrantOperation` instead of waiting on its own transaction. They must drain any native owner they create before completing, including when throwing. The callback's temporary leases are released afterward; retain separate application leases for owners that continue running.

For subsequent starts, `activeBundle(bundleId)` reads the selection and `acquire(bundleId)` verifies and leases it. `installedBundles()` also lists inactive versions. Keep the three leases until native cleanup is acknowledged. An initialization/disposal failure that leaves native ownership unresolved requires retaining the leases and store; uncertain shutdown does not authorize deletion.

## Transaction and recovery behavior

Imports stream through bounded file chunks in a dedicated isolate. Each source component is checked without following links, and the resolved file must remain inside the selected directory. File sizes are checked before and after copying; a streaming digest verifies the copied bytes. Source mutation detected during import fails the operation. An existing content-identical installation is verified and reused rather than overwritten.

New files go to a unique `staging` directory. The worker writes canonical `_manifest.json` metadata and flushes output files. Once all verification succeeds, the owning store renames the entire directory to a new `bundles/<bundle-id>-<manifest-digest>` identity on the same filesystem. Installed names and files are immutable through the API.

Activation uses append-only, checksummed snapshot records. `activateAll` snapshots the caller's selection before queuing work and changes the ASR/TTS/LLM selection with one new record, avoiding partial independent switches or changes to the selection during verification. A record is written and flushed as `.part`, then renamed to a new final name. The current and immediately preceding records are retained; older records are pruned after a successful commit. The preceding model directories remain installed until explicitly removed.

A restart holds the store lock before removing abandoned stages and unfinished `.part` records. Activation metadata reads are bounded to 128 KiB, and an invalid filename generation cannot control the next committed generation. Recovery reads the newest valid activation snapshot and can fall back to the preceding snapshot if the newest record is truncated or references unavailable bundles. Recovery warnings are available as sanitized `recoveryWarnings` codes. A completed but unactivated bundle remains available for inspection or later activation.

Cancellation stops copy/verification between chunks and waits for the worker to exit before staging cleanup. Cancellation observed before the commit boundary leaves the prior activation unchanged. Once the atomic commit has begun, the operation finishes that commit; a racing late cancellation is not described as rollback. If rollback cleanup itself fails, the original operational failure remains primary, an I/O recovery warning is recorded, and further mutations are blocked until the store is closed and successfully reopened.

`remove(bundle)` rejects active or leased bundles. `deactivate(bundleId)` first removes an unleased selection through another activation snapshot; its immutable files can then be removed. Switching an active version also fails while that old version has a live lease. `close()` rejects live leases and releases the store lock only after they have been released.

These guarantees cover atomic visibility and recoverable process interruption under the store's ownership contract. Portable Dart does not expose a cross-platform directory-fsync primitive, so this module does not claim universal durability across device power loss or filesystem failure. Run filesystem-specific fault-injection tests for deployed platforms and add a reviewed native directory-sync implementation if strict power-loss durability is a product requirement.

## Ownership and resource boundaries

Open one store owner per application process, on the owning isolate; pass that object to application services rather than opening the same root in another isolate. An OS advisory lock excludes cooperating processes, while an in-isolate registry rejects duplicate owners. Some OS advisory locking semantics are process-wide, so the registry does not constitute an inter-isolate ownership mechanism. All model import, verification, activation and removal operations are serialized through the store.

The source and destination must be under directories the application/user controls without concurrent hostile writers. Symlinks and escapes observed before/after reads are rejected. Standard Dart pathname I/O does not provide a portable `openat`/`O_NOFOLLOW` handle chain, so it cannot establish a security boundary against an adversary replacing directories between syscalls. Use a platform-native, handle-based importer for adversarial shared directories. The store's private application-support directory must not be externally mutated while models are leased.

The store's `maxStoredBytes` bounds declared installed model payloads plus the pending import. Supply `availableBytes` if the host can measure current filesystem free space; the importer then reserves the model bytes plus an 8 MiB metadata allowance before copying. Without that callback, write failures still roll back staging, but the package does not invent a portable free-space measurement. Neither preflight eliminates races with other applications filling the volume.

No HTTP client, cloud credential, compressed archive extractor, or model download URL is part of this module. A future downloader should produce the same staged verified bundles and must independently enforce transport/object identity, compressed-size limits if applicable, cancellation, and resumability. The shipped flow is fully offline local import.

## Executed regression coverage

`test/model_provisioning_harness.dart` executes the actual parser and store with real filesystem operations, worker isolates, and synthetic byte fixtures whose lengths and hashes are computed during the test. The fixtures are not claimed to be inference models. It covers invalid paths/roles, immutable copying, corruption rollback, symlinks, cancellation, leased-bundle protection, atomic multi-bundle activation, recovery, installed-data tampering, store locks/capacity, and large phonemizer inventories. Real model inference and target filesystem fault injection remain separate integration checks.

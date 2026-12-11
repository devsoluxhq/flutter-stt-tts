# Flutter stt-tts

A Flutter project for offline speech recognition, local text reasoning, and offline speech synthesis, with separately installed cloud brain adapters and a resident local fallback.

This repository implements the uploaded [project plan](PROJECT_PLAN.md). It contains the Dart package, direct C++/C API audio bridge, active native build integration, model provisioning, device audio plugin, a Material 3 voice example, optional cloud packages, and tests. Supply reviewed native inference artifacts and compatible model files before running the real voice application. Model weights, credentials, signing material, and native runtime distributions are not included.

## Start here

- [Build and platform setup](docs/BUILDING.md): toolchains, active platform folders, native artifacts and audit configuration.
- [Example application](example/README.md): prepare three model folders, load the models, record, receive a streamed answer, cancel, and unload.
- [Model provisioning](docs/MODEL_PROVISIONING.md): integrity checks, local import, atomic activation, leases, cancellation and storage recovery.
- [Current verification record](docs/PROJECT_VALIDATION.md): what ran for this project and what still needs a real target.
- [Optional cloud profiles](docs/CLOUD_DEPENDENCIES.md): independent dependencies, credentials and fallback behavior.

From the repository root, with Flutter 3.50.3+ (stable) / its bundled Dart 3.14.3+ and Python 3.10+ installed:

```sh
python3 tool/project.py check
python3 tool/project.py doctor --flutter /absolute/path/to/flutter/bin/flutter
flutter pub get
flutter analyze --no-pub lib test tool
```

The reviewed source toolchain is Flutter 3.50.3 / Dart 3.14.3. The doctor reports actual missing prerequisites; it does not create native artifacts or audit attestations. Source checks can run before model provisioning. See BUILDING.md before executing a native application build.

The example's native host folders can be generated without replacing its authored Dart files:

```sh
python3 tool/project.py bootstrap-example --flutter /absolute/path/to/flutter/bin/flutter
```

This helper creates only missing Android, iOS, macOS, Linux and Windows hosts and applies microphone permissions and deployment floors. Existing host customizations remain intact. Once the target's native inputs are configured, run `flutter pub get` and `flutter run -d <device-id>` from `example/`.

## Packages and public APIs

| Path | Responsibility |
|---|---|
| Root `stt_tts` package | Local inference owners, turn lifecycle, hybrid routing, streaming sentences and bounded TTS/playback queues |
| `lib/stt_tts.dart` | `LocalVoiceBrain`, `VoiceBrainConfig`, native audio/model configuration and unified execution |
| `lib/voice.dart` | Pure Dart events, playback contracts and coordinator; suitable for presentation logic and host adapters |
| `lib/brain.dart` | Pure Dart local/cloud interfaces, typed failures and router |
| `lib/models.dart` | Pure Dart manifests, verified offline imports, activation and model leases |
| `lib/models_flutter.dart` | Convert three installed model leases into a real `VoiceBrainConfig` |
| `packages/stt_tts_audio_device` | Native bounded microphone capture and sample-rate-correct PCM playback |
| `packages/stt_tts_openai` | Optional Dart FFI / Rust `async-openai` text transport |
| `packages/stt_tts_firebase_vertexai` | Requested legacy Firebase compatibility adapter |
| `app_profiles` | Independent local, OpenAI, Firebase and combined dependency/composition profiles |
| `example` | Local voice app using the actual inference and device APIs |
| `android`, `ios`, `macos`, `linux`, `windows`, `cmake` | Active standard FFI plugin build integration |
| `native/patches` | Exact upstream sherpa ownership patch, provenance and allocation-failure reproduction |
| `tool` and `test` | Source/build gates, manifest generation, tests, native fault probes and source packaging |

The earlier `lib/local_voice_brain.dart` path remains a compatibility export. Core and cloud packages do not form an all-inclusive pub workspace: each optional application resolves its own dependency graph and lockfile.

## Inference stack

Actual Flutter dependency resolution required one correction to the uploaded
development manifest: ffigen 21 is used because ffigen 22's code_assets 2.x
constraint conflicts with the pinned LiteRT-LM engine's code_assets 1.x graph.
This changes binding-generation tooling and preserves the requested engines.

The core manifest preserves the requested constraints:

```yaml
flutter_gemma: ">=1.8.3"
flutter_gemma_litertlm: "1.6.4"
```

The audio bridge calls **sherpa-onnx C API v1.13.8** directly. ASR and TTS use separate persistent owner isolates with one shared ONNX Runtime distribution. Supported layouts include Whisper ONNX, offline Zipformer transducer/CTC, and VITS/Piper ONNX. No high-level sherpa or Whisper wrapper is used.

Local reasoning registers `LiteRtLmEngine()`, selects `ModelFileType.litertlm` explicitly and loads a verified absolute model path. Model inference, token accounting and native closure belong to its worker. CPU is the initial compatibility profile. The application fixture pins `flutter_gemma` 1.8.3; the core keeps the requested lower-bound expression. Engine 1.6.4's own Gemma constraint currently limits the compatible intersection to `>=1.8.3 <2.0.0`.

The source includes no Diffusers or vision pipeline initialization. Strict absence of prohibited components inside prebuilt native runtimes still requires the source/artifact and final-app audits in BUILDING.md. Selecting CPU or setting `supportImage: false` does not alter the bytes inside a stock native library. The project retains those gates rather than assuming a binary-size saving.

## Model files and activation

Create `manifest.json` from actual model files with `python3 tool/create_model_manifest.py --help`. The tool inventories each declared file, computes byte lengths and SHA-256 values, and validates family-specific roles. `--phonemizer espeak-ng-data` includes the complete resource tree for voices that need it. It never invents model hashes or downloads weights.

The model store copies verified files into immutable managed bundle directories off the UI isolate. It rejects path traversal, symlinks, case collisions, missing files, changed contents and incompatible role sets. Multi-bundle activation publishes one snapshot after a caller-supplied smoke check; a failed check retains the previous active set. Leases protect files while inference owners use them. Local import is the implemented provisioning transport; the package does not promise an unfinished network downloader.

The example verifies three bundles, loads real ASR/TTS/Gemma owners, runs recognition/synthesis/text-generation smoke checks, and then activates the set. Its source paths must be readable by the running application; use app-accessible locations on sandboxed mobile devices. A model manifest verifies bytes against metadata, not source authenticity or compatibility by itself.

## Voice and fallback behavior

The default example is local and half duplex. It captures a bounded completed utterance as finite mono float32 PCM at 16,000 Hz. The coordinator performs STT, streams visible answer text, segments sentences, synthesizes each segment, and plays PCM at the voice model's real output sample rate.

Use `LocalVoiceBrain.transcribe`, `synthesize`, and `generate` for standalone local operations, or `respond` for the typed voice event stream. Update displayed text on `TextDeltaEvent` and reset an unfinished answer on `AnswerResetEvent`. Native output and playback requests retain their turn/answer epoch so obsolete work is discarded safely.

Cloud use requires an independently installed adapter, `VoiceBrainConfig.allowCloud: true`, and `respond(preferCloud: true)`. The core never imports a cloud SDK. Missing/invalid credentials and supported availability/authentication failures select the already loaded local worker. Provider refusals, unsupported response semantics, invalid prompts and explicit cancellation do not generate a second local answer.

Fallback starts local generation without waiting for failed cloud cleanup. It flushes queued old audio while keeping the device session open; replacement audio waits for that flush acknowledgement. Already spoken audio cannot be retracted. The <150 ms objective measures observed failure to warm-local dispatch on a qualified device; first audible response is a separate metric.

`async_openai` is the Rust import name for the optional `async-openai` crate, not a Dart dependency. The supplied Rust SDK patch bounds transport buffering and error bodies and removes automatic request retries. Its locked source and localhost tests are retained. The requested `firebase_vertexai` package is legacy; its compatible pinned adapter remains separate, with documented transport limits and a future migration profile.

## Ownership and recovery

`PcmPlayback.play` completes after actual consumption or an acknowledged flush, and `stop` retains the open device session. The host owns final audio-device disposal. ASR/TTS/Gemma handles remain in their worker owners; cancellation never frees a pointer beneath an active native call or kills its isolate to satisfy a timeout.

Await cancellation before reusing an interrupted owner. On shutdown, await brain disposal, then device disposal, then release model leases. A thrown cleanup error is not proof that native resources have been freed. The example quarantines leases and prevents reinitialization after an initialization/disposal failure whose cleanup cannot be established; it gives a restart-required message rather than permitting model replacement under a possibly live owner.

The native bridge uses RAII for acquired resources. Apply the included [pinned upstream ownership patch](native/patches/README.md) before producing sherpa native artifacts. Actual extracted upstream allocation paths now pass injected allocation failures; real model implementation faults and each target ABI still require qualification.

## Verification and distribution

Read [PROJECT_VALIDATION.md](docs/PROJECT_VALIDATION.md) for the current project checks. The earlier [review findings](docs/REVIEW_FINDINGS.md) and [reference validation](docs/VALIDATION.md) are retained as historical engineering evidence. Test fakes are confined to test/probe source and never selected by the example's runtime loader.

Full device certification still includes actual model/backend accuracy, target linking and signing, audio routes/permissions, memory/thermal behavior, interruption timing, cloud staging behavior and native binary composition. No model weights or ready-certified inference libraries can be inferred from passing source tests.

Create a deterministic source handoff with:

```sh
python3 tool/project.py archive --output ../stt-tts-project.zip
```

The ZIP includes source checksums, required SDK patch provenance and lockfiles, and excludes downloaded runtimes/models, build caches, credentials and signing files. `publish_to: none` remains in place until the package metadata and release inputs are established. Third-party license notices are retained separately.

## License

`stt_tts` and its packages are released under the [MIT License](LICENSE). Third-party components keep their own licenses: sherpa-onnx, ONNX Runtime, LiteRT-LM and the Gemma packages, the cloud SDKs, and any models you provision.

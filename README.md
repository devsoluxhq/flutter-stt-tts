# stt_tts

Offline speech-to-text, local reasoning and text-to-speech for Flutter. The
plugin binds the sherpa-onnx C API directly for speech and runs a `.litertlm`
language model through LiteRT-LM. An optional cloud text model can be plugged
in, and the router falls back to the already loaded local model when the cloud
is unavailable.

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

> [!IMPORTANT]
> **Pre-release.** Version 1.0.0 is not yet published on pub.dev. The Dart
> contracts, the model store and the turn coordination are covered by tests.
> No Android, iOS, macOS, Linux or Windows app has yet been built and run with
> real inference artifacts. See [Project status](#project-status) before you
> depend on it.

## What it does

`stt_tts` runs a complete voice turn on the device:

1. **Speech recognition.** Whisper and offline Zipformer (transducer or CTC)
   models run through a C++17 bridge to the
   [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) **v1.13.8** C API. It
   uses no high-level speech wrapper.
2. **Local reasoning.** A text-only `.litertlm` model runs through
   [`flutter_gemma`](https://pub.dev/packages/flutter_gemma) and its LiteRT-LM
   engine (`flutter_gemma_litertlm` 1.6.4), selected explicitly with
   `ModelFileType.litertlm`.
3. **Speech synthesis.** VITS/Piper voices run through the same bridge.
   Synthesis proceeds sentence by sentence, and the audio plays at the voice
   model's own sample rate.

Applications that need a cloud model implement the `CloudBrain` interface or use
one of the optional adapters in this repository. If the cloud brain is
unavailable or rejects its credentials, the turn continues on the warm local
model, and the audio session stays open.

## Features

- **Persistent native owners.** Speech recognition, synthesis and the local
  model each live in their own worker isolate, which owns its native handles.
  Cancellation never frees memory beneath an active native call.
- **Typed voice events.** `respond` streams `TranscriptEvent`, `TextDeltaEvent`,
  `AnswerResetEvent`, `AudioQueuedEvent`, `BrainRouteEvent` and
  `TurnCompletedEvent`. Response epochs discard audio from superseded answers.
- **Bounded streaming.** Sentence segmentation, synthesis and playback queues
  have explicit limits. Playback completes on actual consumption, not on
  enqueue.
- **Verified offline models.** Manifests carry SHA-256 inventories. Imports are
  copied into immutable bundles off the UI isolate. Multi-bundle activation is
  atomic and follows a smoke test, and leases protect files that are in use.
  Interrupted imports recover on the next open.
- **Hybrid routing without cloud dependencies.** The core never imports a cloud
  SDK. Cloud support is an injected `CloudBrain`, composed by the application.
- **Fail-closed native builds.** Platform builds stop unless the reviewed
  sherpa-onnx and ONNX Runtime artifacts and a native-input audit report are
  supplied. The package never substitutes a test backend in an application.

## Libraries

| Import | Contents |
|---|---|
| `package:stt_tts/stt_tts.dart` | `LocalVoiceBrain`, `VoiceBrainConfig`, native ASR/TTS configuration and the full public surface |
| `package:stt_tts/voice.dart` | Pure Dart voice events, `PcmPlayback`, `SpeechEngine` and the turn coordinator, for UI logic and custom audio adapters |
| `package:stt_tts/brain.dart` | Pure Dart `LocalTextBrain` and `CloudBrain` contracts, typed failures and the `BrainRouter` |
| `package:stt_tts/models.dart` | Pure Dart model manifests, verified imports, activation and leases |
| `package:stt_tts/models_flutter.dart` | `voiceBrainConfigFromBundles`, which turns three leased bundles into a `VoiceBrainConfig` |

## Platform support

| Platform | Minimum | Architecture | Native build route |
|---|---|---|---|
| Android | API 26 (compile SDK 36 or later) | arm64-v8a | Gradle and CMake 3.22.1 |
| iOS | 16.0 | arm64 (device and simulator slices) | Swift Package Manager or CocoaPods |
| macOS | 13.0 | arm64 | Swift Package Manager or CocoaPods |
| Linux | Not yet established | x64, arm64 | CMake |
| Windows | Not yet established | x64 | CMake |

The integration is implemented for all five platforms, but the verification so
far is limited:

- Dart unit, contract, widget and harness tests pass on macOS.
- The example's Android Kotlin/Java host compiles.
- `flutter build apk`, `flutter build ios --no-codesign` and
  `flutter build macos` stop at the intended native-input gates, because no
  audited artifacts are provisioned.
- Linux and Windows builds have not been run.
- No platform has run real speech recognition, synthesis or local inference.

The details are in [docs/PROJECT_VALIDATION.md](docs/PROJECT_VALIDATION.md).

## Requirements

- Flutter **3.50.3** or later on the stable channel, with its bundled Dart
  **3.14.3** or later.
- Python **3.10** or later. Platform builds run the native-input audit
  (`tool/audit_native_artifacts.py`).
- The usual platform toolchains: Android SDK, the exact reviewed NDK and CMake
  3.22.1; Xcode; CMake, Ninja, GTK and the ALSA headers on Linux; MSVC on
  Windows.
- Reviewed sherpa-onnx v1.13.8 and ONNX Runtime artifacts for each target. Each
  target also needs a native-input audit report (schema 2) that covers them
  and the LiteRT-LM runtime. See [docs/BUILDING.md](docs/BUILDING.md).
- Three local model bundles: speech recognition, a voice, and a text
  `.litertlm` model, each described by a `manifest.json`. See
  [docs/MODEL_PROVISIONING.md](docs/MODEL_PROVISIONING.md).

## Installation

`stt_tts` is not yet published on pub.dev. The native build reads its artifacts
from inside the plugin directory: `native/prebuilt/<platform>/<abi>/` for
Android, Linux and Windows, and `ios/stt_tts/Frameworks/` or
`macos/stt_tts/Frameworks/` for Apple platforms. For that reason, use a local
checkout as a path dependency:

```sh
git clone https://github.com/devsoluxhq/flutter-stt-tts.git
```

```yaml
dependencies:
  stt_tts:
    path: ../flutter-stt-tts
```

Then provision the native inputs and the host configuration for each target, as
[docs/BUILDING.md](docs/BUILDING.md) describes. In summary:

- **Android.** Set the Gradle properties `sttTtsCompileSdk` (36 or later),
  `sttTtsNdkVersion`, `sttTtsNativeAuditRoot` and `sttTtsNativeAuditManifest`.
- **iOS and macOS.** Export `STT_TTS_NATIVE_AUDIT_ROOT` and
  `STT_TTS_NATIVE_AUDIT_MANIFEST`. The CocoaPods route also needs
  `STT_TTS_HOMEPAGE`, `STT_TTS_AUTHOR_NAME` and `STT_TTS_AUTHOR_EMAIL`. Set
  the Runner's Release and Profile **Strip Style** to Non-Global Symbols.
  Otherwise archived apps lose the bridge exports.
- **Linux and Windows.** Set the CMake cache variables
  `STT_TTS_NATIVE_AUDIT_ROOT` and `STT_TTS_NATIVE_AUDIT_MANIFEST`.

Without these inputs, every native build stops with an explicit error. This is
by design: the gates are part of the plugin, not a setup bug.

## Quick start

The following function imports three model folders into the verified store,
starts the local workers and runs one voice turn. `playback` is your audio
output. The repository's `stt_tts_audio_device` package provides a native
implementation of `PcmPlayback`, `NativeAudioDevice`, which also captures the
microphone.

```dart
import 'dart:io';
import 'dart:typed_data';

import 'package:stt_tts/models_flutter.dart';
import 'package:stt_tts/stt_tts.dart';

/// Runs one local voice turn and returns the transcript and the spoken answer.
///
/// [storeRoot] is an absolute, app-writable directory. [modelFolders] holds
/// the speech recognition, voice and `.litertlm` model folders, in that order,
/// each with a `manifest.json`. [utterance] is mono float32 PCM at 16 kHz.
Future<(String, String)> runVoiceTurn({
  required String storeRoot,
  required List<String> modelFolders,
  required PcmPlayback playback,
  required Float32List utterance,
}) async {
  final store = await ModelBundleStore.open(rootPath: storeRoot);
  final leases = <ModelBundleLease>[];
  LocalVoiceBrain? brain;
  var transcript = '';
  final answer = StringBuffer();
  try {
    for (final folder in modelFolders) {
      final manifest = await ModelManifest.read(
        '$folder${Platform.pathSeparator}manifest.json',
      );
      final bundle = await store.importDirectory(
        sourceDirectory: folder,
        manifest: manifest,
      );
      leases.add(await store.lease(bundle));
    }

    final config = voiceBrainConfigFromBundles(
      asr: leases[0],
      tts: leases[1],
      brain: leases[2],
    );
    brain = await LocalVoiceBrain.initialize(
      config: config,
      playback: playback,
    );

    await for (final event in brain.respond(utterance)) {
      switch (event) {
        case TranscriptEvent(:final text):
          transcript = text;
        case TextDeltaEvent(:final delta):
          answer.write(delta);
        case AnswerResetEvent():
          // A failed cloud answer is being replaced by the local one.
          answer.clear();
        case BrainRouteEvent() || AudioQueuedEvent() || TurnCompletedEvent():
          break;
      }
    }
  } finally {
    // Stop the workers first, then release the files they were using.
    await brain?.dispose();
    for (final lease in leases) {
      await lease.release();
    }
    await store.close();
  }
  return (transcript, answer.toString());
}
```

Create a model manifest from the actual files with
`python3 tool/create_model_manifest.py --help`. The tool computes sizes and
SHA-256 hashes and validates the roles that each model family requires. It never
downloads weights or invents hashes.

`LocalVoiceBrain` also exposes the individual stages, without the turn
coordinator:

```dart
/// Answers a spoken question and returns the synthesized reply.
Future<Float32List> answerAloud(LocalVoiceBrain brain, Float32List pcm) async {
  final question = await brain.transcribe(pcm);
  final reply = StringBuffer();
  await for (final delta in brain.generate(question)) {
    reply.write(delta);
  }
  // Mono PCM at brain.ttsSampleRate.
  return brain.synthesize(reply.toString());
}
```

`brain.cancel()` stops the running turn or stage. Await it before you reuse the
brain.

## Cloud routing and fallback

The core contains no cloud SDK. To use a cloud model:

1. Implement `CloudBrain` from `package:stt_tts/brain.dart`, or compose one of
   the optional adapters under [`packages/`](packages/): the OpenAI adapter
   (Dart FFI to a Rust transport) or the legacy Firebase Vertex AI adapter.
   These adapters are not published packages.
2. Pass it to `LocalVoiceBrain.initialize(cloud: ...)` with
   `VoiceBrainConfig(allowCloud: true, ...)`.
3. Call `respond(pcm, preferCloud: true)`.

Missing or invalid credentials and supported availability or authentication
failures switch to the local model. Provider refusals, invalid prompts and
explicit cancellation do not produce a second local answer. When a partly
streamed cloud answer is replaced, `AnswerResetEvent` tells the UI to clear it.
Queued audio is flushed, but speech that has already played cannot be recalled.
[docs/CLOUD_DEPENDENCIES.md](docs/CLOUD_DEPENDENCIES.md) describes the
independent dependency profiles under [`app_profiles/`](app_profiles/).

## Lifecycle and disposal

- Call `LocalVoiceBrain.initialize` on the Flutter root isolate, after the
  models are provisioned.
- Await `cancel()` before you reuse an interrupted brain.
- On shutdown, dispose in this order: `brain.dispose()`, then your audio device,
  then the model leases, then `store.close()`.
- A thrown cleanup error does not prove that the native resources were freed.
  If initialization or disposal fails, do not load other models in the same
  process. The example app asks for a restart instead.

## Example app

[`example/`](example/) is a Material 3 app that runs the real pipeline. It
imports and verifies three model folders, runs recognition, synthesis and
generation smoke checks before it activates them, and then offers
push-to-talk with streamed answers, cancellation and unloading. Read
[example/README.md](example/README.md) first: the app needs the native inputs
and model files described above.

## Documentation

- [docs/BUILDING.md](docs/BUILDING.md): toolchains, native artifacts, audit
  reports and per-platform host configuration.
- [docs/MODEL_PROVISIONING.md](docs/MODEL_PROVISIONING.md): manifests,
  verified import, activation, leases and recovery.
- [docs/CLOUD_DEPENDENCIES.md](docs/CLOUD_DEPENDENCIES.md): optional cloud
  profiles, credentials and fallback semantics.
- [native/NATIVE_CONTRACT.md](native/NATIVE_CONTRACT.md) and
  [native/patches/README.md](native/patches/README.md): the C ABI, ownership
  rules and the pinned sherpa-onnx hardening patch.
- [docs/PROJECT_VALIDATION.md](docs/PROJECT_VALIDATION.md): what has been
  verified, and what still needs real targets.
- [PROJECT_PLAN.md](PROJECT_PLAN.md): the architecture and implementation plan.

## Project status

The source is complete for the five platforms, but these items are open
before a stable release:

- **Native qualification.** No target has been built and run with real
  sherpa-onnx, ONNX Runtime and LiteRT-LM artifacts. Accuracy, latency, memory,
  audio routes and app size have not been measured on a device.
- **Distribution model.** Artifacts are read from inside the plugin directory,
  so a hosted pub.dev install would need them inside the Pub cache. Today, a
  local checkout is the supported route.
- **Discontinued dependencies.** `flutter_gemma` and `flutter_gemma_litertlm`
  are discontinued on pub.dev in favor of `flutter_edge_ai`. A migration is
  under evaluation in
  [docs/proposals/flutter_edge_ai_migration.md](docs/proposals/flutter_edge_ai_migration.md).
- **Optional adapters.** The legacy Firebase adapter depends on
  `firebase_vertexai`, which is discontinued in favor of `firebase_ai`.

## Contributing

Issues and pull requests are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md)
for the local checks that a change has to pass. Never attach model weights,
credentials or native binaries to an issue or a pull request.

## License

`stt_tts` and the packages in this repository are released under the
[MIT License](LICENSE). Third-party components keep their own licenses. These
include sherpa-onnx, ONNX Runtime, LiteRT-LM, the `flutter_gemma` packages, the
vendored `async-openai` crate, the cloud SDKs and any models you provision.

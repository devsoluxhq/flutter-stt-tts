# Changelog

## 1.0.0 — unreleased

Initial release of `stt_tts`. This version is not yet published on pub.dev.
Publication is on hold until native targets are qualified with real inference
artifacts and the discontinued Gemma dependencies are resolved.

### Capabilities

- Direct sherpa-onnx 1.13.8 C API speech recognition (Whisper, offline
  Zipformer transducer/CTC) and synthesis (VITS/Piper) through a C++17 bridge,
  with persistent native owners and explicit RAII cleanup.
- Local reasoning through `flutter_gemma >=1.8.3` and `flutter_gemma_litertlm`
  1.6.4, using `LiteRtLmEngine()` and an explicit text `.litertlm` selection.
- Hybrid routing with warm local fallback, response epochs, cancellation,
  sentence segmentation, and bounded synthesis and playback coordination.
- Verified local model imports: manifests, SHA-256 inventories, leases, atomic
  activation, cancellation and recovery.
- Optional OpenAI and legacy Firebase adapters in independent packages and
  application composition profiles. The core imports no cloud SDK.
- Native device audio for Android, iOS, macOS, Windows and Linux, and a
  responsive Material 3 example app with real model initialization paths.

### Platforms and toolchain

- FFI plugin integration for Android (API 26, arm64-v8a), iOS 16.0, macOS 13.0
  (arm64), Linux (x64, arm64) and Windows (x64).
- Requires Flutter 3.50.3 or later (stable) with its bundled Dart 3.14.3 or
  later.
- iOS and macOS support both Swift Package Manager and CocoaPods.

### Known limitations

- No target has been built and run with real sherpa-onnx, ONNX Runtime or
  LiteRT-LM artifacts. Native builds stop at the native-input gates until
  audited artifacts are supplied.
- Native artifacts are read from inside the plugin directory, so a local
  checkout used as a path dependency is the supported install route.
- `flutter_gemma`, `flutter_gemma_litertlm` and `firebase_vertexai` are
  discontinued upstream.

See [PROJECT_VALIDATION.md](docs/PROJECT_VALIDATION.md) for the executed checks
and the remaining native, model and device qualification.

### Development history

The initial source project (September 2026):

- Implement direct sherpa-onnx 1.13.8 C API STT/TTS bindings, persistent native
  owners and explicit RAII cleanup.
- Integrate `flutter_gemma >=1.8.3` with `flutter_gemma_litertlm 1.6.4`,
  `LiteRtLmEngine()` and explicit text `.litertlm` selection.
- Add hybrid routing, warm-local fallback, response epochs, cancellation,
  sentence segmentation and bounded TTS/playback coordination.
- Keep OpenAI and legacy Firebase adapters in independent optional packages
  and application composition profiles.
- Add verified local model imports, manifests, SHA-256 inventories, leases,
  atomic activation, cancellation and recovery.
- Add native Android, iOS, macOS, Windows and Linux device-audio implementations
  and a responsive Flutter example with real model initialization paths.
- Activate platform build integration, source/bootstrap/archive helpers,
  native artifact checks and reproducible CI configuration.
- Correct the binding-generator dependency to ffigen 21 for the mandated
  LiteRT-LM dependency graph; harden the pinned upstream sherpa allocation paths.

Changes before the first release (December 2026):

- License the project under the MIT License. Add `LICENSE` to the root and to
  each package under `packages/`, declare `MIT` in the Apple podspecs, and stop
  requiring the `STT_TTS_LICENSE_SPDX` integration variable.
- Raise the toolchain baseline to Flutter 3.50.3 stable and its bundled Dart
  3.14.3. All packages, the example and the profiles now declare
  `sdk: ^3.14.3` and `flutter: '>=3.50.3'`, migrated with `dart migrate`.
- Migrate the example from the deprecated `package:flutter/material.dart` to
  the standalone `material_ui` package (`^1.13.0`).
- Raise the example Android host to AGP 9.3.1, Gradle 9.5.0 and Kotlin 2.4.20,
  as required by Flutter 3.50's new build-tool minimums.
- Update `crypto` to `^3.0.8` and the legacy Firebase adapter's `http` to
  `^1.7.0`. Refresh transitive lockfile entries within the existing reviewed
  pins; `flutter_gemma` 1.8.3, `flutter_gemma_litertlm` 1.6.4, the Firebase
  stack and ffigen 21 are unchanged.
- Reformat Dart sources for the 3.14 language version, and align the CI Flutter
  pin, the contract-test graph, `tool/project.py` and the docs with the new
  baseline.
- Add Swift Package Manager support to `stt_tts` and `stt_tts_audio_device`
  for iOS and macOS, keeping the CocoaPods podspecs. The `stt_tts` package runs
  the existing Apple native-input verifier at package resolution and, through a
  local build-tool plugin, before every build. Apple artifacts move to
  `ios/stt_tts/Frameworks/` and `macos/stt_tts/Frameworks/`, and the shared
  forwarding sources to `<platform>/stt_tts/Sources/stt_tts/`.
- Add Swift Package Manager support to the optional `stt_tts_openai` adapter
  for iOS and macOS, keeping its CocoaPods podspecs. The Swift package runs the
  adapter's Apple verifier at package resolution, links exactly the libraries
  and frameworks of the verified `.link.json` plus the retained bridge
  functions, and reruns the verifier before every build through a local
  build-tool plugin. That build check also rejects a cached manifest evaluation
  whose link settings no longer match the inputs. The adapter's XCFramework and
  sidecars move to `<platform>/stt_tts_openai/Frameworks/` for both routes.
- Set `STRIP_STYLE = non-global` on the example's iOS and macOS Runner Release
  and Profile configurations. Archives (`flutter build ipa`, Xcode archive)
  otherwise strip the `stt_tts_*` exports that `DynamicLibrary.process()`
  resolves, and the archived app fails its bridge lookup.
  `tool/project.py bootstrap-example` applies the same setting to newly
  generated iOS and macOS hosts. Other host apps need it with either the
  CocoaPods or the Swift Package Manager route; see `docs/BUILDING.md`.
- Update `rustls` in the optional OpenAI adapter's `native/Cargo.lock` from
  0.23.45 to 0.23.48, fixing GHSA-c8m5-c952-6cm4, GHSA-h2v8-394m-p7vv,
  GHSA-vp88-798v-h67f and GHSA-w44r-93j7-qv28. TLS handshakes now offer the
  post-quantum `X25519MLKEM768` key exchange first.
- Prepare the public repository: rewrite the README, add pub.dev metadata
  (`repository`, `issue_tracker`, `topics`), a `.pubignore` that keeps the
  optional packages, application profiles, documentation sources and
  maintainer tooling out of the package archive, contribution guidelines and a
  release and publishing skill.

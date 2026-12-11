# Changelog

## Unreleased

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

## 1.0.0 — initial source project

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

See [PROJECT_VALIDATION.md](docs/PROJECT_VALIDATION.md) for executed checks and
remaining native/model/device qualification. This source version has not been
published as a certified native runtime or signed application distribution.

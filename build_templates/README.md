# Native build templates for stt-tts 1.0.0

The working project already activates the standard compatibility route in root `android/`, `ios/`, `macos/`, `linux/`, `windows/`, and `cmake/`. Do not copy these templates over those active files. Follow `../docs/BUILDING.md` for setup and source checks. This directory retains the reviewed baseline and the optional native-assets migration reference.

These are implementation templates, not compiled native distributions. They fail with a concrete error until the pinned, checksummed native artifacts and reviewed text/audio inventory described in `../docs/build_specifications.md` are supplied. No audio model or native runtime binary is included in this project-plan package. This hybrid revision retains version 1.0.0.

The `compatibility/` tree is the standard FFI binding alternative requested for CMake and CocoaPods; its Apple directories also carry the equivalent Swift Package Manager packages. Copy its `cmake/`, `android/`, `ios/`, `macos/`, `windows/`, and `linux/` directories into the package root when selecting that route. Its Dart loader uses an explicit dynamic library on Android/Windows/Linux and process symbols on Apple platforms. The package's `flutter.plugin.platforms` declaration must select `ffiPlugin: true` for those platforms.

The `native_assets/` tree is an alternative build-hook template. Copy its `build.dart` to `hook/build.dart` only when migrating the audio bindings to generated `@Native` functions using asset ID `package:stt_tts/src/native/audio_bindings.g.dart`. It requires one self-contained dynamic audio binary per target, built with one statically linked sherpa C API and one statically linked ONNX Runtime. Its artifact contract differs from the compatibility build. Do not enable both audio packaging routes in one package. `flutter_gemma_litertlm` continues to own its independent LiteRT code assets in either route.

For the optional hook, add these direct dependencies alongside the package's existing dependencies:

```yaml
dependencies:
  code_assets: ^1.2.0
  hooks: ^2.0.0
  crypto: ^3.0.8
```

These constraints match `flutter_gemma` 1.8.3 and `flutter_gemma_litertlm` 1.6.4. Do not substitute `code_assets` 2.x without upgrading and validating the entire dependency set. The selected Gemma packages require at least Dart 3.12 and Flutter 3.44; the project baseline is Dart 3.14.3 and Flutter 3.50.3.

The hook reads its release inputs from `native/artifacts/<target>/artifact.json`. Its exact contract is `native_assets/artifact.schema.json`. The compatibility build reads `native/prebuilt/<platform>/<architecture>/artifacts.json`; its contract is `compatibility/artifacts.schema.json`. A real release job must generate checksums from the built artifacts. A schema is supplied instead of invented checksums or download URLs.

Compatibility Apple builds additionally require `ios/stt_tts/Frameworks/artifacts.json` or `macos/stt_tts/Frameworks/artifacts.json`, two verified static XCFrameworks, and release metadata environment variables described in the build specification. Use the host application's selected Android Gradle Plugin, compile SDK 36 or later, and NDK versions; the Gradle template fails if no version has been pinned for the NDK.

All routes now require a Python 3.10+ build-host interpreter and a real `native-inputs` report matching `../docs/native_audit.schema.json`. Preserve `tool/audit_native_artifacts.py` in the package root. CMake reads `STT_TTS_NATIVE_AUDIT_ROOT` and `STT_TTS_NATIVE_AUDIT_MANIFEST` cache variables; Android reads and forwards `sttTtsNativeAuditRoot` and `sttTtsNativeAuditManifest` Gradle properties. CocoaPods, the Swift packages and the dormant hook use the corresponding uppercase environment variables, plus optional `STT_TTS_AUDIT_PYTHON` (and `STT_TTS_RUBY` for the Swift packages). The checker verifies the complete staged native inventory, hashes and reviewed component graph. Native input reports use the same target names across both routes: Android `android-arm64-v8a`, Apple `ios`/`macos`, and the documented Windows/Linux architecture names. The hook independently validates its slice-specific artifact identity. Generate a separate `final-app` report after packaging. Run the checker as an independent release CI preflight even when build-hook caches are reused; keep audited staging inputs immutable during compilation. Apple guards run again before compilation (a CocoaPods script phase, or the Swift package's build-tool plugin), and CMake tracks added or removed inventory files. No audit evidence is fabricated in the kit.

The guard does not strip a prebuilt LiteRT library. The source closure and prebuilt artifacts must already meet the reviewed text/audio profile. CMake dead-section removal, Apple dead stripping and Gradle resource rules cannot establish that requirement by themselves; retain the reduced upstream build/fork decision in the release plan. Cloud packages are selected in separate adapter/host dependency graphs. Runtime feature flags cannot prevent an included native SDK or build hook from participating in compilation.

Nineteen audit-gate Python regression tests pass. Audit reports use schema 2 with explicit native source/runtime versions; thin archives, external symlinks, and unreviewed Windows import libraries are rejected. The JSON schemas parse successfully. Build guards were reviewed structurally; CMake, Ruby, Gradle and Dart execution remain target-CI work. The project's separately reported native shim checks are unchanged. These templates still need real Android, Apple, Linux, and Windows build runners. The build specification defines the release gates.

# stt-tts 1.0.0 — native build specifications

The working project now has active standard FFI folders at its root. Follow
[BUILDING.md](BUILDING.md) for their setup; the compatibility templates below
remain provenance and migration references and should not be copied over the
active implementation. Runtime artifact and audit requirements still apply.

The supplied build files are reviewable implementation templates. They need real native artifacts, selected release metadata, and platform CI before they can be called production builds. The templates stop on missing artifacts, mismatched targets or versions, changed checksums, unreviewed C headers, and absent text/audio audit evidence. They do not download unpinned binaries or ship fake artifact URLs. The hybrid revision retains package version **1.0.0** and keeps cloud transport dependencies outside the core native audio graph.

## Selected packaging and version contract

For a new Flutter C binding, prefer `package_ffi`, build hooks, and generated `@Native` bindings. This is Flutter's recommendation since 3.38. The standard FFI compatibility route supplied here uses the requested CMake and CocoaPods files and the reference Dart library loader. It is a deliberate compatibility implementation, while the separate dormant hook demonstrates the recommended next packaging route. Enable exactly one audio packaging route. [Flutter FFI guidance](https://docs.flutter.dev/platform-integration/bind-native-code), [Flutter legacy FFI guidance](https://docs.flutter.dev/platform-integration/legacy-ffi-plugin).

| Component | Release contract |
|---|---|
| Project / Dart package | `stt-tts` / `stt_tts`, version `1.0.0` |
| Dart / Flutter | At least Dart 3.14.3 / Flutter 3.50.3 stable (project baseline; the selected Gemma packages themselves need Dart 3.12 / Flutter 3.44); record the exact tested SDK in CI |
| `flutter_gemma` | Requested public lower bound `>=1.8.3`; release and example lockfile must resolve the reviewed version 1.8.3 until an upgrade is tested |
| `flutter_gemma_litertlm` | 1.6.4 for the reviewed baseline; this package owns the LiteRT-LM native distribution |
| Sherpa native source | Exact tag `v1.13.8`; archive the resolved commit in the release bill of materials |
| Sherpa C API header | SHA-256 `2a1b95084be8fd1deb3228fcad2fd3f7f0258b64582f7402281ec174c7b7f4ce` for the reviewed tag's full C header |
| Shim | C++17, C ABI version 1, `STT_TTS_AUDIO_BUILD` when compiling its exported functions |
| ONNX Runtime | 1.28.2 is the inspected upstream desktop CPU candidate; record the reviewed exact version per target in the manifest and establish mobile/model compatibility before finalizing those pins |
| Optional audio hook dependencies | `hooks: ^2.0.0`, `code_assets: ^1.2.0`, `crypto: ^3.0.6`; compatible with the reviewed Gemma package constraints |
| Artifact audit tooling | Python 3.10 or later on the build host; no Python runtime is shipped in the application |

Do not install the Dart `sherpa_onnx` plugin, a Rust `sherpa-onnx` crate, `whisper-rs`, or another wrapper. The shim includes `sherpa-onnx/c-api/c-api.h` directly and links the native C API. The shared audio runtime serves both recognition and speech synthesis; its recognizer and synthesizer still have distinct model sessions and allocations. LiteRT remains a separate runtime for the LLM. [Sherpa C API build documentation](https://k2-fsa.github.io/sherpa/onnx/c-api/index.html).

## Platform release matrix

These operating-system baselines are product support decisions, not claims about the minimum supported by every upstream dependency. All rows remain release candidates until their artifacts and device tests pass.

| Platform | Initial architecture | Product baseline | Audio packaging in compatibility mode |
|---|---|---|---|
| Android | `arm64-v8a` | API 26 | Shim `.so`, C API `.so`, one ORT `.so`; NDK shared C++ runtime owned by the Android build |
| iOS device | `arm64` | iOS 16 | Shim object plus static Sherpa and ORT XCFramework slices |
| iOS simulator | `arm64` | iOS 16 SDK deployment target | Separate simulator XCFramework slice; simulator tests do not qualify device performance |
| macOS | `arm64` | macOS 13 | Shim object plus static Sherpa and ORT XCFramework slices |
| Windows | `x64` | Validated supported Windows release | Shim DLL, C API DLL, one ORT DLL; matching MSVC runtime |
| Linux | `x64`, `arm64` | Distribution and glibc floor established by CI | Shim `.so`, C API `.so`, one ORT `.so` |

The selected LiteRT package's native bundle contains Android arm64, iOS arm64 device/simulator, macOS arm64, Windows x64, and Linux x64/arm64 artifacts. Do not advertise Android x86/32-bit, Windows arm64, Intel macOS, Intel iOS simulator, or web in the full three-engine pipeline without adding and testing compatible engine artifacts. The OS platform label on a package is not an architecture guarantee. [LiteRT engine package 1.6.4](https://pub.dev/packages/flutter_gemma_litertlm/versions/1.6.4).

## Native audio artifact production

Build from the reviewed Sherpa tag and a matching, explicitly selected ORT distribution. Use the following verified Sherpa options in the native release job, adding the real toolchain and target settings for each platform:

```cmake
-DCMAKE_BUILD_TYPE=Release
-DBUILD_SHARED_LIBS=ON
-DSHERPA_ONNX_ENABLE_C_API=ON
-DSHERPA_ONNX_ENABLE_TTS=ON
-DSHERPA_ONNX_ENABLE_PYTHON=OFF
-DSHERPA_ONNX_ENABLE_TESTS=OFF
-DSHERPA_ONNX_ENABLE_CHECK=OFF
-DSHERPA_ONNX_ENABLE_PORTAUDIO=OFF
-DSHERPA_ONNX_ENABLE_JNI=OFF
-DSHERPA_ONNX_ENABLE_WEBSOCKET=OFF
-DSHERPA_ONNX_ENABLE_GPU=OFF
-DSHERPA_ONNX_ENABLE_DIRECTML=OFF
-DSHERPA_ONNX_ENABLE_WASM=OFF
-DSHERPA_ONNX_ENABLE_BINARY=OFF
-DSHERPA_ONNX_ENABLE_SPEAKER_DIARIZATION=OFF
-DSHERPA_ONNX_BUILD_C_API_EXAMPLES=OFF
-DSHERPA_ONNX_USE_PRE_INSTALLED_ONNXRUNTIME_IF_AVAILABLE=ON
```

These options come from the pinned native build configuration; treat an unused or unknown CMake argument as a release error. For the shared compatibility route, build and stage the `sherpa-onnx-c-api` target and its actual link dependencies. Do not package `sherpa-onnx-cxx-api`, command-line programs, examples, tests, Java/JNI wrappers, or PortAudio. On Windows select `SHERPA_ONNX_USE_STATIC_CRT=OFF` and compile compatible release artifacts with `/MD`; a separate compatible debug set may be needed for debug CRT builds. The package shim catches C++ exceptions, so do not compile it with exceptions disabled. [Sherpa v1.13.8 CMake configuration](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/CMakeLists.txt).

The preinstalled-runtime option is a preference, not proof that the intended runtime was selected. The release job must inspect the configure log and link map, reject a fallback download, and archive the chosen ORT source/artifact version and digest. Build ASR and TTS against that same runtime. Keep the actual runtime SONAME filenames in the manifest; do not rename a versioned `.so` and assume its dependent loader references change with the filename.

The inspected v1.13.8 desktop CPU build files select ONNX Runtime 1.28.2. This is a reproducible starting candidate, not a device/model qualification result. The artifacts' `provenance` records the full sherpa source commit, applied patch revisions, and compiler/toolchain identity. The native contract identifies upstream constructor/result allocation paths that require an RAII hardening patch before production certification; archive the reviewed patch and its regression evidence with those artifacts. [Pinned desktop ORT selection](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/cmake/onnxruntime-linux-x86_64.cmake), [Native lifecycle and hardening contract](../native/NATIVE_CONTRACT.md).

For Apple static XCFrameworks or the self-contained build-hook alternative, use static native inputs and resolve the complete speech dependency graph during artifact construction. `SherpaOnnxC.xcframework` is a project-built aggregate of the C API, sherpa core, and required speech frontend libraries, excluding ORT; `OnnxRuntime.xcframework` owns ORT exactly once. These are artifact contract names, not claimed upstream downloads. Use the upstream static link information as the starting point, preserve archive ordering, and validate the final link map. VITS/Piper can require eSpeak and phonemization components and their data; they are speech dependencies. [Sherpa static C API linkage](https://k2-fsa.github.io/sherpa/onnx/c-api/index.html).

The official build does not expose verified switches that isolate only Whisper, Zipformer, and VITS implementation families. Exported C API functions can keep additional audio tasks alive in a shared library. A deeper family-level reduction needs a reviewed source patch and model regression tests. Do not invent `SHERPA_ENABLE_ONLY_WHISPER` or equivalent flags.

## Compatibility file and artifact contracts

Copy the contents of `build_templates/compatibility/` into the project root without overwriting implementation sources. Keep the chosen package FFI platform declaration aligned with these files:

| Build entry | Required release inputs |
|---|---|
| `windows/CMakeLists.txt` | `native/prebuilt/windows/x64/artifacts.json`, exact C header, C API/ORT DLLs and their matching import libraries |
| `linux/CMakeLists.txt` | `native/prebuilt/linux/x64/artifacts.json` or `linux/arm64/artifacts.json`, C header and shared runtimes |
| `android/CMakeLists.txt` | `native/prebuilt/android/arm64-v8a/artifacts.json`, C header and shared runtimes |
| `ios/stt_tts.podspec`, `ios/stt_tts/Package.swift` | `ios/stt_tts/Frameworks/artifacts.json`, `SherpaOnnxC.xcframework`, `OnnxRuntime.xcframework`, sidecar pinned C header |
| `macos/stt_tts.podspec`, `macos/stt_tts/Package.swift` | Equivalent macOS files under `macos/stt_tts/Frameworks/` |

The common CMake helper validates the schema identity, target, version, every consumed file digest, real-path containment, and the known header digest before compiling. All audio routes also require the artifact manifest and audit inventory to agree on the exact ONNX Runtime version. The shared C API artifact must contain its non-system speech dependencies except ORT. If the actual build emits another required non-system library, either incorporate it into the documented aggregate or revise the artifact contract and bundling rule explicitly. Do not discover and copy arbitrary DLLs with a wildcard.

The hybrid revision additionally invokes `tool/audit_native_artifacts.py` before accepting the native inputs. Windows/Linux CMake callers provide `STT_TTS_NATIVE_AUDIT_ROOT` and `STT_TTS_NATIVE_AUDIT_MANIFEST` cache variables. Android callers set `sttTtsNativeAuditRoot` and `sttTtsNativeAuditManifest` Gradle properties; the Gradle template forwards the resolved absolute paths to CMake. Apple builds use environment variables `STT_TTS_NATIVE_AUDIT_ROOT` and `STT_TTS_NATIVE_AUDIT_MANIFEST`, with optional `STT_TTS_AUDIT_PYTHON` for an explicit interpreter. The optional build hook uses the same environment variables. The manifest must have `stage: native-inputs`. Its target is shared across audio packaging routes and optional cloud adapters: `android-arm64-v8a`, `ios`, `macos`, `windows-x64`, `linux-x64`, or `linux-arm64`. Apple input reports cover complete XCFramework/slice sets. The hook still validates its architecture and simulator-specific `artifact.json` identity, then maps that identity to the shared input-audit target. This allows an OpenAI adapter and the audio hook to consume one complete input report.

For ELF artifacts, both the shim and the prebuilt C API must resolve neighboring dependencies in the final installation, normally with an audited `$ORIGIN` runpath. The CMake template supplies this for the shim only. Windows bundles exactly the C API DLL and ORT DLL declared by its manifest beside the shim through `stt_tts_bundled_libraries`. Runtime loader search paths must resolve the installed bundle without a developer SDK or `PATH` workaround.

The Android Gradle file uses the host's selected Android Gradle Plugin. Set the exact `sttTtsNdkVersion` and integer `sttTtsCompileSdk` properties in the host's `gradle.properties`; the template requires compile SDK 36 or later because the pinned Gemma 1.8.3 plugin itself compiles against SDK 36. Compile SDK and the product's minimum runtime API 26 are different requirements. The native artifacts must have been produced with a compatible NDK and C++ runtime. The plugin imports CMake shared libraries once; do not also add the same files to `jniLibs` or mask duplication with `pickFirst`. A separate application recording adapter requests microphone permission and owns the audio session; this inference-only Android manifest needs no microphone permission. Inspect the final merged host manifest for transitive network permissions. Offline inference means the selected turn performs no network request after model provisioning; it does not promise that the entire dependency graph contributes no `INTERNET` permission.

Use an Android toolchain and packaging setup that supports 16 KB page sizes, and check every native dependency, including LiteRT and the C++ runtime. Setting alignment on the shim cannot repair a prebuilt dependency. Test ELF load alignment, APK alignment, and an actual 16 KB environment; the official Android guidance covers these checks. [Android 16 KB native library guidance](https://developer.android.com/guide/practices/page-sizes).

The Apple pod helper verifies every file under its artifact directory, rejects symlinks escaping that directory, compiles the shared shim source once through its `stt_tts/Sources/stt_tts` forwarding file, and derives explicit linker retention arguments for the shim's public C functions. Its supported arm64 XCFramework slices must contain regular static archives; marking the pod `static_framework` does not convert a vendored dynamic library. A `before_compile` script repeats the same verification for every Xcode build, including builds that reuse a previously generated Pods project. This prevents static archive omission while avoiding global force-loading of the native dependency graph. Export visibility and `used` attributes remain required on the shim. The Apple library loader resolves process symbols. `vendored_frameworks`, static framework packaging, and deployment settings follow the CocoaPods specification syntax. [CocoaPods podspec reference](https://guides.cocoapods.org/syntax/podspec.html).

The Swift package in `<platform>/stt_tts/` is the Swift Package Manager form of the same route. It follows Flutter's plugin layout (`Package.swift`, `Sources/stt_tts`, a `FlutterFramework` dependency and the `stt-tts` library product). It compiles the same forwarding source, exposes the shared C header through a forwarding header in `include/`, and links the two XCFrameworks as local binary targets. Its manifest calls the pod helper's verifier with no spec before declaring the package, so package resolution fails closed. Xcode caches evaluated manifests across builds, build directories and `flutter clean`, and re-evaluates only when the manifest, its path or the environment changes. The local `SttTtsVerifyNativeInputs` build-tool plugin therefore runs the verifier as a prebuild command before every build, as the pod's `before_compile` phase does. Local package plugins run without Xcode's plugin-trust prompt. The manifest derives the same `-u` retention arguments from the shared header and compiles with hidden default visibility. Swift Package Manager links the target as an object file, so `used` exports survive dead stripping either way. SwiftPM forbids header search paths and binary targets outside the package root; the artifact directory is therefore below the package, and the CocoaPods route uses the same directory. [Flutter Swift Package Manager guide for plugin authors](https://docs.flutter.dev/packages-and-plugins/swift-package-manager/for-plugin-authors).

Before invoking the compatibility podspecs or Swift packages, supply a chosen project `LICENSE` and these real metadata values: `STT_TTS_HOMEPAGE`, `STT_TTS_AUTHOR_NAME`, `STT_TTS_AUTHOR_EMAIL`, and `STT_TTS_LICENSE_SPDX`. The templates intentionally provide no invented repository address, author email, or license decision. They are for local Flutter integration and need publication linting after those values and the distribution strategy are finalized. Keep `publish_to: none` until release qualification.

## Modern build-hook alternative

The dormant hook uses the APIs present in the selected engine package's own build hook: `build`, `input.config.buildCodeAssets`, `input.config.code`, `CodeAsset`, `DynamicLoadingBundled`, and `output.dependencies`. It selects the exact OS/architecture/Apple SDK tuple and rejects unsupported tuples. It verifies the actual binary's SHA-256 before staging a copy in the hook output directory. Dart's hook protocol reports code assets to the build system and tracks consumed files for cache invalidation. [Dart hook documentation](https://dart.dev/tools/hooks).

This alternative requires one self-contained dynamic audio binary per target. It contains the shim, sherpa C API, required speech frontends, and one ORT linked statically with hidden internal symbols. This is a different release artifact from the compatibility shim plus shared dependencies. The final binary must depend only on reviewed system libraries and the platform C++ runtime. The manifest's `self_contained_audio` declaration is a release-contract assertion; the hook cannot prove it from the JSON alone. Verify it using native dependency inspection before signing the artifact.

Generate audio bindings with asset ID `package:stt_tts/src/native/audio_bindings.g.dart`, replace the compatibility loader with those generated bindings, and remove the audio FFI plugin platform build declarations before enabling `hook/build.dart`. The generated `@Native` calls resolve through the managed code asset. A bare `DynamicLibrary.open('libstt_tts_audio.dylib')` is not a portable substitute after Flutter has packaged Apple frameworks. Use consistent dynamic library filenames across device/simulator slices and reserve sufficient Mach-O load-command padding for framework rewriting. [Flutter code asset naming and resolution](https://docs.flutter.dev/platform-integration/bind-native-code).

## Text/audio-only size requirements

The package directly declares the core Gemma API and LiteRT-LM engine for LLM use. The exact engine also depends on `flutter_gemma_embeddings`; its stock runtime exposes embedding support and ships accelerator companions. These transitive capabilities are not optional merely because this plugin never invokes them. Do not add image-generation, Diffusers, vision-only, MediaPipe, RAG/vector-store, or alternative ONNX engine packages. Do not bundle example applications, web scripts, demonstration images, or unused model assets in the native app. Load only validated `.litertlm` text models and the selected speech model assets. Generic tensor operations used by speech are not evidence of computer-vision functionality.

These dependency choices do not prove that an upstream multimodal runtime contains no vision code. The reviewed LiteRT engine owns a prebuilt runtime and GPU/NPU companion assets; selecting the CPU backend or disabling image input does not automatically change what its build hook bundles. Its native-v0.16.0 hook also has platform-specific companion handling, including an upstream macOS companion staging procedure. Validate that procedure from the exact dependency revision in the example host app; the audio podspec must not duplicate or replace LiteRT ownership. [LiteRT package 1.6.4 source archive](https://pub.dev/api/archives/flutter_gemma_litertlm-1.6.4.tar.gz).

Strict absence of vision components inside the final LiteRT library therefore remains an artifact audit gate. If the stock artifact fails it, produce a text-only native build and a versioned engine integration that consumes it, or block the 1.0.0 release under the strict constraint. There is no verified universal vision-stripping CMake switch in the supplied templates. Do not claim a 35–50 MB reduction before measuring otherwise identical release builds. Engine GPU/NPU dependencies can also account for substantial size unrelated to vision.

`--gc-sections`, `-dead_strip`, `/OPT:REF`, R8 and Dart tree shaking only remove code in the graphs they control. They cannot rewrite the interior of a prebuilt shared library. Gradle `packaging.excludes` must not remove a still-referenced runtime, and CocoaPods must not force-load all archives. Produce the reduced upstream native graph first, preserving the C ABI symbols required by `flutter_gemma_litertlm` 1.6.4, then use a pinned engine fork or maintained upstream packaging option to consume it. Record the fork commit and native hashes while retaining the requested dependency baseline. An application `dependency_overrides` entry is an explicit deployment choice, not a transitive feature that a published plugin can enforce.

After the selected ONNX speech model set is fixed, consider a CPU ORT build with `--include_ops_by_config` generated from the union of required model operators. Keep ONNX model loading for the requested `.onnx` format. A basic `--minimal_build` omits ONNX-format loading and is incompatible with that requirement unless a separately tested conversion strategy is adopted. Reduced kernel sets must be rebuilt whenever supported models change. [ONNX Runtime custom build options](https://onnxruntime.ai/docs/build/custom.html).

## Optional cloud adapter build boundaries

Keep provider dependencies in separately selected adapter packages and import them only from the corresponding application entrypoint. A Dart runtime flag selects among adapters that are already compiled; it cannot make an unresolved package import legal or suppress a plugin's native build hook. Pub resolves a package dependency graph before application tree shaking. Conditional imports select supported compilation environments, not whether an arbitrary package happens to be installed. Consequently the core `stt_tts` manifest contains neither cloud provider SDK, and the offline host manifest omits the adapter packages entirely. [Dart dependency management](https://dart.dev/tools/pub/dependencies), [Dart conditional imports](https://dart.dev/tools/pub/create-packages#conditionally-importing-and-exporting-library-files).

Compile and audit three deployment profiles independently: offline core, selected OpenAI transport adapter, and selected Firebase adapter. The optional provider owns its transport lifecycle and build dependencies. If an `async_openai` Rust adapter is selected, Cargo owns that crate and its feature graph; it must not be added as a fictitious Dart optional dependency. Its native FFI surface accepts/returns text and bounded errors only. Restrict the selected crate's features to the actually supported text request APIs and TLS transport, based on its reviewed `Cargo.toml`; no unverified feature flag is supplied here. Firebase's SDK belongs only to the Firebase adapter graph. Retain the migration decision from legacy `firebase_vertexai` to supported Firebase AI APIs in the provider specification.


The optional OpenAI platform scripts enforce native inventory membership themselves; a matching `.sha256` sidecar alone is insufficient. CMake requires `STT_TTS_NATIVE_AUDIT_TOOL` in addition to the shared root/manifest variables, pointing to the selected core package's `tool/audit_native_artifacts.py`. Android forwards `sttTtsNativeAuditTool`, `sttTtsNativeAuditRoot`, and `sttTtsNativeAuditManifest` host properties. The Android packaging shim requests 16 KB ELF alignment; the separately compiled Rust library and every transitive native input must satisfy it independently. The DLL/SO artifact contract allows only reviewed system loader dependencies; if Rust CI emits another non-system shared dependency, revise the exact inventory and bundling rule before release rather than relying on a developer's library search path.

For Apple, the optional adapter consumes `ios/Frameworks/stt_tts_openai.xcframework` or `macos/Frameworks/stt_tts_openai.xcframework`, below the corresponding podspec directory. CocoaPods file patterns cannot traverse `..`; the previous parent-directory vendored-framework pattern is removed. Each supported slice is a regular static archive. The sibling `.files.json` binds every framework file to its hash. A sibling `.link.json`, following `packages/stt_tts_openai/cmake/apple_link.schema.json`, records `schema: 1`, `platform`, `linkage: static`, and unique `libraries`/`frameworks` name arrays obtained from the reviewed Rust target's actual static-link requirements. Retain `cargo rustc --release --features openai -- --print native-static-libs` output and the final app link map as evidence; do not guess system link flags. The pod helper emits only those requirements, keeps the FFI functions at the final app link via `user_target_xcconfig`, and reruns artifact/audit checks before compilation. These narrowly scoped retention flags are necessary because runtime symbol lookup cannot pull an unreferenced static archive member into the executable. Supply the adapter's chosen `LICENSE` and the same real project metadata variables as the core; the upstream SDK's MIT notice is a separate third-party notice. Apple uses `STT_TTS_NATIVE_AUDIT_TOOL`, `STT_TTS_NATIVE_AUDIT_ROOT`, and `STT_TTS_NATIVE_AUDIT_MANIFEST`, plus optional `STT_TTS_AUDIT_PYTHON`.

Generate and retain `dart pub deps --json`/the host lockfile for every profile, plus `cargo tree -e features` for a selected Rust adapter, the Gradle dependency report where applicable, and `Podfile.lock` on Apple. The offline profile must compile, link and initialize successfully with the cloud adapters physically absent from its dependency graph. Test compile-time omission separately from a build whose cloud flag is false. The native-input audit covers selected cloud native libraries as well as audio and LiteRT; text-only SDK behavior does not by itself certify their compiled native dependencies.

The runtime router never changes the build graph. A cloud failure stops that provider's request, preserves the audio device and native speech contexts, and dispatches text to the resident local worker. Network cleanup can run asynchronously; destruction of active sherpa or LiteRT contexts must remain in their owning worker after inference drains. See the [native fallback and lifetime contract](../native/NATIVE_CONTRACT.md).

## Enforced native audit evidence

`docs/native_audit.schema.json` defines the evidence contract. Its schema is separate from the existing artifact checksum manifests: those identify package inputs, while this report binds a reviewed source/dependency closure to all bytes in a curated native staging directory. A CI job or release engineer produces the report from actual build outputs. No successful report is supplied with this reference, because no real native release bundle has been built or certified here.

The report contains `schema: 2`, `project_version: 1.0.0`, `profile: text-audio-only`, the exact `target`, and `stage: native-inputs` or `final-app`. `review` records the reviewer and source revision, attests a complete inventory and text/audio source closure, and requires no unresolved findings. `evidence` binds five categories to files by SHA-256: the native build graph, link map, loader dependency listing, symbol inventory, and resolved package lock. `linked_targets` lists the actual linked target closure; `dart_packages` records the full resolved package set. `native_packages` records the exact native source/runtime versions, requiring sherpa-onnx 1.13.8 and nonempty reviewed ONNX Runtime and LiteRT-LM identities; modified source builds retain their patch/revision provenance in the evidence. Every native binary/archive has an exact relative path, SHA-256, and component inventory in `binaries`.

Keep the audit root limited to the complete staged native bundle and its evidence. The validator scans that complete root, recognizes ELF/PE/Mach-O/static archives and native file suffixes, resolves internal symlinks, rejects paths escaping the root and noncanonical cross-platform paths, rejects thin archives whose external object members are not bound by an archive hash, and requires the discovered set to match the reviewed binary inventory. It verifies every digest, the target/stage/version contract, required evidence categories, explicit known visual components, and excluded high-level engine dependencies. CMake additionally requires the consumed sherpa and ORT libraries, including Windows import libraries, to appear in the verified inventory. An internally symlinked SONAME alias is allowed, with exactly one inventory owner for its real file. Apple verifies the consumed framework binaries; the alternative hook verifies its consumed audio artifact. CMake and the hook register verified files as build dependencies. CMake also watches inventory directory membership so newly inserted native files trigger a fresh check. The hook verifies the staged copy again after copying, preventing changed source bytes from being registered under a stale digest. Independently invoke the audit checker as a mandatory CI preflight for every release build, even when Flutter/hook caches are reused; a cache hit is not a new release audit. Keep staging directories immutable during build, and invalidate cached hook work when changing external audit configuration.

Run the same validator on an independently produced `final-app` report after packaging. Include the actual signed or packaged application bytes and all embedded native outputs in the controlled release evidence workflow. Extract APK/AAB/IPA containers into the final audit root before checking their native contents; pass the final target's report to the validator. Ordinary Flutter rendering code, platform UI frameworks, shader resources and generic tensor kernels are not speech-plugin vision tasks. Classify by source/component purpose; do not ban every occurrence of words such as `image`, `render` or `conv`.

Example command structure, with paths set to the real CI outputs:

```sh
python3 tool/audit_native_artifacts.py \
  --root "$STT_TTS_NATIVE_AUDIT_ROOT" \
  --manifest "$STT_TTS_NATIVE_AUDIT_MANIFEST" \
  --stage native-inputs \
  --target linux-x64
```

The validator verifies consistency with the supplied evidence; it cannot establish that an incomplete or dishonest review is correct, inspect removed debug symbols, or infer every statically embedded capability from a filename. The release pipeline must generate complete inventories from the actual source and link graph, protect/sign its provenance using the project's CI controls, and perform a source review. A clean text search or the existence of a JSON assertion is not sufficient evidence of strict visual exclusion. This is why the stock LiteRT binary remains unqualified until that review or a reduced build succeeds.

## Build acceptance evidence

1. Record exact Flutter/Dart, CMake, C/C++ compiler, Android NDK/AGP, Apple SDK/Xcode, Windows CRT, and Linux glibc baseline versions. Validate dependency resolution with the reviewed Gemma versions; do not use an unbounded `flutter_gemma` lower bound as a reproducibility claim.
2. Produce source provenance, artifact and model SHA-256 values, third-party notices, actual link maps, dependency inventories, exported shim symbol lists, and stripped/unstripped size reports for each target. Detect a duplicate ORT or LiteRT copy in the final app.
3. Build a release example application on every supported target and load all public FFI symbols. Exercise one ASR and one TTS model plus one `.litertlm` text model from application storage. Verify that no network access is needed after provisioning.
4. Run the example on clean devices/VMs without developer runtimes on their search path. Check microphone/playback adapters separately, model path access, application signing/notarization as applicable, and Android 16 KB operation.
5. Compare release artifact sizes against an empty Flutter host with matching SDK/ABI/toolchain. Report app download size, installed size, each native runtime's contribution, and downloaded model storage separately. Set numeric budgets from this measured baseline.
6. Apply the strict vision exclusion gate to the native LLM artifact and model content. If audit evidence is absent or excluded components remain, label the result a development build and keep the production release blocked.
7. Compile offline, OpenAI and Firebase host variants with the intended provider dependency graph; verify omitted adapters contribute neither Dart imports nor provider native runtimes. Capture the matching input and final-app audits for every supported target.
8. Exercise cloud rejection and interruption while TTS is active. Confirm the ASR/TTS model handles remain live through fallback, stale-epoch buffers are released once, the device audio session stays open, and disposal drains active native calls before destruction.

The JSON schemas in this package were parsed successfully. Nineteen Python audit-gate tests passed for accepted evidence, internal SONAME aliases, and rejection of changed bytes, unlisted libraries, embedded visual targets, incomplete evidence, unresolved findings, wrong stage/target, unchecked runtime inputs, escaping file/directory symlinks, duplicate aliases, noncanonical paths, thin archives, changed Gemma/sherpa pins, missing runtime identities, and obsolete audit schemas. Fixtures are synthetic and certify the gate's behavior only. Ruby and CMake executables were absent in this workspace, so those new guard integrations have not been executed or syntax-checked by their native interpreters. The Dart build hook and Gradle guard also require their target build runners. The native shim has its own separately reported compiler checks. No platform build, native artifact bundling, CocoaPods install, model inference result or real text/audio certification is asserted by these templates.

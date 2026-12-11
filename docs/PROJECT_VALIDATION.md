# stt-tts 1.0.0 — project implementation and validation

Date: 17 September 2026. This record covers the active project created from the
uploaded `stt-tts-1.0.0-project-plan(1).md`. The original reviewed source and
uploaded plan were preserved. The current project contains implemented source,
tests, a Flutter example, and active platform build integration. It is not a
signed application or a certified distribution of native inference runtimes.

## Delivered implementation

| Component | Implemented behavior |
|---|---|
| Core `stt_tts` 1.0.0 | Direct sherpa C API bridge, independent ASR/TTS owners, local Gemma worker, lifecycle state machine, typed failures, hybrid routing, sentence segmentation and bounded playback coordination |
| Local reasoning | `LiteRtLmEngine()`, explicit `ModelFileType.litertlm`, verified absolute model paths and the required Gemma/LiteRT-LM dependency constraints |
| Model store | Typed manifests, local file import, streamed SHA-256 verification in a worker isolate, immutable installation, leases, cancellation, atomic activation of a complete selection and recovery |
| Model inventory tool | Generates manifests from actual model bytes; checks paths, roles, limits and complete phonemizer resource inventories |
| Device audio package | Direct Android AudioRecord/AudioTrack, Apple AVAudioEngine, Windows WinMM and Linux ALSA adapters; bounded 16 kHz capture and model-rate playback |
| Example app | Material 3 UI, three model sources, actual initialization smoke checks, push-to-talk, transcript/reply streaming, cancellation, unloading and lifecycle handling |
| Optional providers | Independent OpenAI Rust/Dart and legacy Firebase package graphs; local-only core has no imports of those providers |
| Platform setup | Active Android/iOS/macOS/Linux/Windows integration and genuine Flutter-generated example hosts with microphone permissions and deployment floors |
| Reproducibility | Source checks, native audit gates, exact upstream patch provenance, pinned CI source, lockfiles and deterministic source archiving |

## Toolchain and dependency correction

The actual Flutter SDK used for source resolution, analysis and widget tests is:

- Flutter **3.47.2**, framework commit
  `d3b14c876900e553bc736ca19295fc09e3853e8e`.
- Matching engine commit
  `a804b261645ef8c13eb3d5c44a5c2fb0340c5539`.
- Matching Dart **3.13.2**.

The framework was obtained from the official tagged source and paired with its
matching tool/engine artifacts. No Flutter SDK API stubs were used. Core and
example dependency resolution succeeded with `flutter_gemma` **1.8.3**,
`flutter_gemma_litertlm` **1.6.4**, `ffigen` **21.0.0**,
`code_assets` **1.2.1**, and `crypto` **3.0.7**.

Actual Pub resolution exposed a conflict in the supplied development manifest:
ffigen 22 requires code_assets 2.x, while the pinned LiteRT-LM engine requires
code_assets 1.x. The project now uses ffigen 21 and its actual generator API.
This correction preserves the requested inference dependencies. The core keeps
`flutter_gemma: ">=1.8.3"`; the example and application profiles pin the reviewed
1.8.3 baseline, and actual application lockfiles are included.

## Executed checks for the new project

| Check | Result | What it establishes |
|---|---|---|
| Active project/source check | Passed | Package identity, five active FFI platform declarations, expected source paths, schema parsing and core/provider import separation |
| Python tooling regressions | **44 passed** | 19 native-audit, 11 host/bootstrap/archive, 9 model-inventory and 5 exact-patch tests |
| Actual Flutter host generation | Passed | Android, iOS, macOS, Windows and Linux example scaffolds generated from the reviewed SDK; authored app files preserved |
| Independent production-graph resolution and Flutter analysis | **All 9 graphs resolve; zero analyzer issues** | Core, example, audio-device, OpenAI, Firebase and the four application profiles; actual Gemma/LiteRT-LM/Firebase/ffigen APIs and independent package contexts |
| Compile-time provider separation | Passed | Real local-only package configuration contains neither cloud adapter nor Firebase SDK; OpenAI/Firebase/combined configurations contain the selected adapters only |
| Genuine Flutter source tests | **44 passed** | 5 pipeline wrappers covering 49 existing behavior groups, 7 additional sentence tests, 15 audio channel tests, and 17 example controller/widget/render tests |
| Model-store regression harness | **17 groups passed** | Real filesystem/isolate code, content verification, rollback, leases, activation, metadata bounds, mutation/race recovery and reentrancy rejection |
| Model-store strict pure-Dart analysis | No issues found | Actual manifest/store implementation and regression harness |
| OpenAI Dart worker | **14 cases passed** | Actual worker under its real resolved package configuration, using a strict-warning C fake ABI; no provider request |
| Firebase credentials and responses | **10 + 15 groups passed** | Actual structural validator and pinned SDK response parser under the real resolved Firebase graph; rerun after final lint fixes |
| Portable desktop audio tests | **9 groups passed** | Real desktop owner/queue code under ASan/UBSan with controlled backend fixtures |
| Linux ALSA integration | **3 groups passed** | Real ALSA null-PCM runtime; state and playback/capture ownership behavior without a physical microphone |
| ALSA compilation check | Passed | Strict compilation against official ALSA development headers; full Flutter/GTK application linking remains separate |
| Actual example rendering | Visually checked | Real Flutter widgets with genuine Roboto and Material Icons; initial desktop screen and mobile layout tests |
| CI workflow static validation | Passed | Three jobs; workflow parsed and all 14 shell steps passed `bash -n`; GitHub Actions itself was not executed |
| Upstream sherpa allocation reproduction | **5 leaking original paths reproduced; 26 patched allocation-failure boundaries passed** | Extracted exact upstream function bodies, matching complete C header, controlled model implementations and explicit allocation accounting; also passed ASan/UBSan |

Counts refer to their named suites. A wrapper test that executes an existing
regression harness does not create another independent real-device scenario.
The initial example rendering is saved at
[`images/example-initial-screen.png`](images/example-initial-screen.png).

The nine package graphs have their own actual Pub lockfiles. OpenAI and the
four profiles resolved from the official packages already present in the local
Pub cache; Firebase completed its normal online resolution. No dependency
override, fabricated SDK API, missing-import bypass or cloud package was added
to the local-only graph to obtain these results.

The desktop tests exercise actual device-owner code and the real ALSA null
runtime. They do not establish physical device support, audible playback, or
Windows/mobile native compilation. Android/Apple source received an independent
review; it found and corrected Apple engine-detach registration and a failure
semaphore imbalance. Dart channel tests use Flutter's method-channel mocks.

## Flutter 3.50.3 / Dart 3.14.3 toolchain upgrade (11 December 2026)

The 17 September record above is retained as historical evidence. The
toolchain was then upgraded to Flutter **3.50.3** stable, framework commit
`493b58a7f990b9f69491a0116208c713946ece77`, engine commit
`95122026668d749d712dbdb069255e7385e5029f`, bundled Dart **3.14.3**.

- All nine manifests declare `sdk: ^3.14.3` and `flutter: '>=3.50.3'`; the
  language migration used `dart migrate` (3.12 → 3.13 → 3.14).
- Reviewed pins are unchanged: `flutter_gemma` 1.8.3 in the example and
  profiles (and held at 1.8.3 in the three package lockfiles),
  `flutter_gemma_litertlm` 1.6.4, the legacy Firebase stack and ffigen 21.
  `crypto` is `^3.0.8`, `http` is `^1.7.0`, and other lockfile changes are
  transitive updates within existing constraints.
- The example imports `package:material_ui/material_ui.dart` (`material_ui`
  ^1.13.0) because Flutter 3.50 deprecates `package:flutter/material.dart`.
- The example Android host uses AGP 9.3.1, Gradle 9.5.0 and Kotlin 2.4.20, above
  the Flutter 3.50 minimums of AGP 9.1.1, Gradle 9.3.1 and KGP 2.4.10.

| Check (macOS arm64 host) | Result |
|---|---|
| `tool/project.py check` | Passed |
| Python tooling regressions | 43 passed, 1 error: `test_rejects_parent_directory_case_aliases` needs a case-sensitive filesystem; the host uses case-insensitive APFS. CI runs on Ubuntu. |
| `flutter analyze --fatal-infos --fatal-warnings` in all nine graphs | No issues |
| `dart fix --dry-run` in all nine graphs | Nothing to fix |
| `dart format --set-exit-if-changed` on first-party Dart | Clean after reformatting for the 3.14 language version |
| Genuine Flutter source tests | **44 passed** (5 pipeline, 7 sentence, 15 audio, 17 example) |
| Router, coordinator, sentence and model-store harnesses | 13 + 5 + 5 + 13 + 13 + 17 groups passed |
| Firebase credentials and responses | 10 + 15 groups passed |
| OpenAI Dart worker (macOS fake ABI) | 14 cases passed |
| Example Android Kotlin/Java compilation (AGP 9.3.1, KGP 2.4.20, Gradle 9.5.0) | Passed with placeholder native-audit Gradle properties; no APK was produced |
| `flutter build apk`, `flutter build macos`, `flutter build ios --no-codesign` | Stopped at the intended native-input gates (no audited NDK, Frameworks or native-input reports provisioned) |
| Linux FFI probe, ALSA tests, Linux/Windows builds, Rust tests | Not run on this host |

Flutter 3.50 reported that `stt_tts` and `stt_tts_audio_device` did not yet
support Swift Package Manager on iOS/macOS, and warned that this will become an
error in a future Flutter release. The next section records the follow-up.

### Swift Package Manager support (11 December 2026)

Both plugins now carry Swift packages in Flutter's plugin layout and keep their
CocoaPods podspecs. The `stt_tts` artifact root moved to
`<platform>/stt_tts/Frameworks/` for both routes. Results on macOS (Xcode
27.2, Swift 6.4.2, Flutter 3.50.3):

| Check | Result |
|---|---|
| `flutter build macos --debug`, `flutter build ios --no-codesign --debug` in `example/` | No Swift Package Manager warning; both fail closed at package resolution with the verifier's missing-`artifacts.json` message |
| `stt_tts_audio_device` Swift package against Flutter's engine frameworks (iOS Simulator, macOS) | Compiled, no warnings |
| `stt_tts` Swift package, synthetic test-only fixtures (stub XCFrameworks, the pinned C header, a synthetic schema-2 audit report), macOS app link through Xcode | Built; all 17 bridge functions exported (debug) |
| Same fixtures, `generic/platform=iOS` and iOS Simulator | Built; the prebuild verifier ran; no warnings |
| Missing audit environment; changed archive byte; unlisted file | Each build failed with the verifier's message, including incremental builds that reused a cached manifest |
| CocoaPods podspec evaluated (`pod ipc spec`) against the same synthetic inputs | New `stt_tts/...` source, framework and header paths; gate passed |
| `tool/project.py check`, Python tooling, contract tests, `flutter analyze` (core, audio device) | Passed (Python: the known case-insensitive-filesystem error only) |

The synthetic fixtures certify the gate and build wiring only; they are not
release evidence and are not in the repository. Xcode caches evaluated package
manifests across builds, build directories and `flutter clean`. A manifest-only
check therefore did not detect a changed archive; the build-tool plugin does.
Not run: a full CocoaPods install and build with Swift Package Manager disabled,
a real audited artifact set, the OpenAI adapter (recorded in the next section),
and an archived (`flutter build ipa`) release export check.

### OpenAI adapter Swift Package Manager support (11 December 2026)

`stt_tts_openai` now carries Swift packages in Flutter's plugin layout and keeps
its CocoaPods podspecs. Its XCFramework and sidecars moved to
`<platform>/stt_tts_openai/Frameworks/` for both routes. Results on macOS
(Xcode 27.2, Swift 6.4.2, Flutter 3.50.3) with a scratch Flutter app (Swift
Package Manager on) that depends on a scratch copy of the adapter. The copy
drops the `stt_tts` path dependency, which would pull in the core's own gate.
The test-only fixtures were stub static XCFrameworks built from
`test/fake_openai.c` (iOS device, arm64 simulator, macOS), `.files.json` and
`.link.json` sidecars (`z`, `Security`), a synthetic schema-2 audit report
checked by the real `tool/audit_native_artifacts.py`, and an absolute
`Frameworks` symlink into that audit root.

| Check | Result |
|---|---|
| `flutter build macos --debug`, `flutter build ios --simulator --debug` without the audit environment | Failed at package resolution with the verifier's message |
| macOS debug and release, iOS simulator (arm64) debug, iOS device `--no-codesign` debug and release | Built; the prebuild verifier ran; the six bridge functions are in the export trie (the debug dylib in debug, the executable after dead stripping in release); `Security` and `libz` linked; no warnings from the adapter's targets |
| Incremental builds with the cached manifest: changed archive byte, unlisted XCFramework file, changed but valid `.link.json` (macOS and iOS simulator); unlisted native file in the audit root, new function in the header (macOS) | Each failed in the build-tool plugin; Flutter showed the verifier's message as an Xcode error |
| `flutter clean`, then build after a `.link.json` change | Manifest still cached; the plugin rejected the stale link settings |
| Changed build environment after a `.link.json` change | Manifest re-evaluated; the new framework was linked |
| Flutter's rsync copy route (path dependency directory named differently) | Built with the absolute `Frameworks` symlink; a plain directory copy failed closed (absent from the reviewed inventory) |
| x86_64 links: `flutter build ios --simulator`, universal `flutter build macos --release` | Failed on the retained symbols (no Intel slice); built after the host app excluded x86_64 |
| CocoaPods podspecs evaluated (`pod ipc spec`) against the same inputs | `stt_tts_openai/Frameworks/...` vendored path, `z`/`Security`, the same `-u` flags and the `before_compile` phase; without the framework, the new missing-input message |
| `tool/project.py check`; `flutter analyze --fatal-infos --fatal-warnings` in `packages/stt_tts_openai`; OpenAI worker probe (macOS fake ABI) | Passed; no issues; 14 cases passed |
| Python tooling | 51 tests, 1 error: the known case-insensitive-filesystem test |

The fixtures certify the gate and build wiring only; they are not release
evidence and are not in the repository. Not run: the real Rust XCFramework and
its audit, the adapter in the `openai` or `combined` profile together with the
core's gate, a full CocoaPods install and build, and an archived release export.

### Public repository preparation (11 December 2026)

The repository was prepared for public visibility. pub.dev publication is on
hold, and the root pubspec keeps `publish_to: none` (see
`.agents/skills/flutter-release-and-publishing/SKILL.md`). The only source
change is one doc comment in `lib/src/audio_native.dart` that dartdoc read as a
reference.

| Check (macOS arm64 host, Flutter 3.50.3 / Dart 3.14.3) | Result |
|---|---|
| `tool/project.py check` | Passed |
| Python tooling | 51 tests, 1 error: the known case-insensitive-filesystem test |
| `flutter pub get` and `flutter analyze --no-pub --fatal-infos --fatal-warnings` in all nine roots | Resolved; no issues |
| `dart format --set-exit-if-changed` on first-party Dart | Clean |
| Genuine Flutter source tests | **44 passed** |
| Router, race, revision, coordinator, sentence and model-store harnesses | 13 + 5 + 5 + 13 + 13 + 17 groups passed |
| Firebase credentials and responses | 10 + 15 groups passed |
| OpenAI Dart worker (macOS fake ABI) | 14 cases passed |
| `dart doc --dry-run` for the root package | 0 warnings, 0 errors |
| README Dart snippets, analyzed in a temporary package with a path dependency | No issues |
| Gitleaks over all history and the tree | One reviewed false positive: the readable `AIza…` placeholder in the Firebase adapter's credential tests |
| Trivy (Pub and Cargo lockfiles) | Pub lockfiles clean. The OpenAI adapter's `native/Cargo.lock` has `rustls` 0.23.45 with one medium and three low advisories, fixed in 0.23.46. The vendored upstream `async-openai/Cargo.lock`, which this build does not use, lists older `openssl`, `quinn-proto` and `rustls` versions. |
| `flutter pub publish --dry-run` in a temporary worktree without `publish_to: none` | No errors. `.pubignore` limits the archive to 211 files (385 KB compressed). Two validator warnings remain on the protected Gemma pins (no upper bound on `flutter_gemma`; a single allowed version of `flutter_gemma_litertlm`). A third warning reflected the temporary worktree's uncommitted pubspec change. |
| Native builds, device and inference tests | Not run: no audited native inputs or models are provisioned |

### OpenAI adapter `rustls` update (11 December 2026)

`packages/stt_tts_openai/native/Cargo.lock` moves `rustls` from 0.23.45 to
0.23.48 (`cargo update -p rustls --precise 0.23.48`). No other locked package
changed. 0.23.46 fixes GHSA-c8m5-c952-6cm4, GHSA-h2v8-394m-p7vv,
GHSA-vp88-798v-h67f and GHSA-w44r-93j7-qv28. 0.23.48 changes the default
key-exchange order: with the aws-lc-rs provider that this build uses, the client
now offers `X25519MLKEM768` first, and P-384 before X25519 for classical key
exchange. The adapter calls no deprecated `ring` provider or QUIC API.

| Check (Rust 1.98.1, macOS arm64) | Result |
|---|---|
| `cargo fmt --package stt_tts_openai --check` | Clean |
| `cargo tree --locked --no-default-features` | One line: no dependencies without the `openai` feature |
| `cargo check --locked --features openai --all-targets` | Passed, no warnings |
| `cargo test --locked --features openai` | **15 passed** |
| Trivy on `native/Cargo.lock` | No vulnerabilities |

The tests use plaintext loopback HTTP, so they do not exercise a TLS
handshake. The new key-exchange order is not verified against a real provider.
The vendored upstream `async-openai/Cargo.lock` is unchanged and unused by the
build.

## Genuine Flutter source tests and native scope

`tool/test_flutter_contracts.py` creates a separate minimal dependency graph
containing the genuine Flutter SDK/test engine. It maps imports to the actual
project source and executes the pipeline, device channel, controller, widget
and render tests. No application implementation or Flutter API is replaced.
Providers/devices are injected only where the tests explicitly use fakes.

This arrangement avoids triggering inference runtime download/build hooks for
tests that need no inference library. The real production pubspecs and native
build gates remain intact. Production dependency resolution and analysis are
separate checks. A source-test pass is not a real Gemma, sherpa or microphone
integration result.

The ffigen 21 configuration has been corrected against the real package API.
Binding regeneration itself still requires libclang and was not executed here.
The checked bridge ABI and its explicit Dart bindings remain the runtime source;
generator API analysis alone is not ABI certification on each platform.

## sherpa C API ownership hardening

The new project includes an exact patch for the acquired-resource paths used by
the bridge. It covers recognizer/TTS construction, ASR result construction and
both TTS result-return paths. It transfers each allocation into an owner before
later allocations or constructors can throw. Successful C API behavior and ABI
remain unchanged.

The allocation probe compiles the actual extracted upstream function bodies
against the complete v1.13.8 C header. It injects allocation failure at each
observed boundary and tracks outstanding allocations. The original source
leaked in each of the five probed paths; the patched paths returned all tracked
allocations in both failure and success cases. ASan/UBSan passed in a separate
native process. LeakSanitizer was unavailable under the environment's process
tracing restrictions; explicit allocation counters were active.

This is evidence for those functions, not a full upstream build or a test of
real model implementation allocation behavior. Build the complete patched
runtime and repeat real-model sanitizer tests before distributing it.

| Input | SHA-256 |
|---|---|
| Original v1.13.8 `c-api.cc` | `f4644434e82f95b55d0282b3bb3b661256ae93e209173e0e9ac773a8682b5992` |
| Complete v1.13.8 `c-api.h` | `2a1b95084be8fd1deb3228fcad2fd3f7f0258b64582f7402281ec174c7b7f4ce` |
| Project ownership patch | `498123d443f83b4a98fbf6491ad773786b26d9495f57f250a239a891b09a3de0` |
| Patched `c-api.cc` | `18ef70bcdffd209ce9b8dd8a7c03323253fbcc49f4081a639fd785df20e66013` |

The patch helper rejects mismatched source, modified patches, symlink targets
and fuzzy application. See [the patch documentation](../native/patches/README.md)
for provenance and reproduction commands.

## Retained baseline evidence

[VALIDATION.md](VALIDATION.md) records the preceding review checkpoint. Its
results include 23 router groups, 13 coordinator groups, 13 sentence groups,
11 real-Dart/fake-sherpa FFI groups, 10 Firebase credential groups, 15 actual
Firebase parser groups, 14 OpenAI Dart worker cases and 15 real Rust/localhost
HTTP transport tests. The optional Rust component was compiled in release mode
on Linux and exercised through its actual exports during that review.

Those counts retain their stated runtime and fixture scope. The historical
Rust check was not repeated merely to relabel it as new; its reviewed transport
source and Cargo lockfile are unchanged. No test used a paid provider request
or a real cloud account.

## Reproduction

After installing the reviewed Flutter SDK, from the project root:

```sh
python3 tool/project.py check
python3 -m unittest discover -s tool -p 'test_*.py' -v
flutter pub get
flutter analyze --no-pub lib test tool
python3 tool/test_flutter_contracts.py --flutter /absolute/path/to/flutter/bin/flutter
dart test/model_provisioning_harness.dart
```

Run independent package/profile resolution and analysis in each corresponding
directory. [BUILDING.md](BUILDING.md), each package README, and
[the workflow](../.github/workflows/validate.yml) provide the exact additional
commands and native fixture requirements. Direct `dart file.dart` harness
execution is intentional: invoking dependency build hooks is a different check.

## Requirements before running or releasing native inference

Provide the compatible `.onnx` speech bundles, complete phonemizer resources
where needed, and a qualified text `.litertlm` model. Create manifests from
actual bytes and license information. The example imports the files, holds
leases, executes actual inference smoke checks and activates the complete set;
it contains no test response substitution.

Provide reviewed native sherpa/ORT and LiteRT-LM artifacts for the selected ABI,
their complete dependency closure and the required native-input audit. The
source gates intentionally reject missing or unreviewed inputs. Stock engine
libraries cannot be declared vision-free by disabling image inputs or selecting
CPU; final binary composition still needs source/build and packaged-app review.

Android, iOS, macOS, Windows and full Linux Flutter applications have not been
built, signed, installed or tested on physical devices in this environment.
Real model inference, target-specific audio routes, interruptions, background
behavior, real-provider authentication, TLS trust, memory/thermal behavior,
speech accuracy and final app size remain target qualification work.

The <150 ms goal applies to observed cloud failure-to-warm-local dispatch on a
qualified target, not cold model loading or first audible speech. Device p95,
time-to-first-audio and the claimed 35–50 MB binary saving have not been measured.
Already played cloud speech cannot be retracted; replacement clears unplayed
audio and preserves the device session.

The legacy Firebase adapter retains documented SDK transport limitations.
Passing its source and parser checks does not establish full HTTP abort or a
bound on every allocation inside that upstream transport. Strict transport
requirements need the qualified SDK patch/migration described in its README.

The project is MIT-licensed and its pub.dev metadata is set. `publish_to: none`
remains while publication is on hold for native qualification, the hosted
distribution model and the discontinued Gemma dependencies. No model weights,
credentials, signing files, downloaded runtime distributions, or fabricated
audit attestations are in the source ZIP.

# Building the stt-tts project

This directory is the working `stt_tts` 1.0.0 Flutter package. The standard FFI platform integration is active in `android/`, `ios/`, `macos/`, `linux/`, `windows/`, and `cmake/`. Do not copy the compatibility templates over those files. The alternate `build_templates/native_assets/` hook remains a migration reference and is not active.

Source analysis, contract tests, and native fault probes can run without model weights or certified inference runtimes. Running the example with real speech and local reasoning additionally requires the reviewed sherpa/ORT and LiteRT artifacts, a valid native-input audit, and verified local models. The build fails explicitly when those inputs are missing; it never generates a passing audit report or substitutes a test backend in an application.

## 1. Toolchain and source checks

The project requires Python 3.10+, Flutter 3.50.3+ (stable), and the Dart 3.14.3+ SDK bundled with it. The CI source pin is Flutter **3.50.3**, commit `493b58a7f990b9f69491a0116208c713946ece77`, with engine revision `95122026668d749d712dbdb069255e7385e5029f` and its matching Dart **3.14.3**. Flutter 3.50 requires the example's Android host to use at least AGP 9.1.1, Gradle 9.3.1 and Kotlin Gradle Plugin 2.4.10; the example uses the SDK template defaults AGP 9.3.1, Gradle 9.5.0 and Kotlin 2.4.20. The inspected package baseline remains `flutter_gemma` 1.8.3 and `flutter_gemma_litertlm` 1.6.4; a later Flutter SDK does not authorize moving those runtime pins.

Use an installed matching Flutter SDK, or reproduce the official source checkout:

```sh
git clone --branch 3.50.3 --depth 1 https://github.com/flutter/flutter.git ../flutter-sdk
git -C ../flutter-sdk rev-parse HEAD
../flutter-sdk/bin/flutter --version
```

Check that `rev-parse` prints the reviewed commit above. Flutter's first startup obtains its matching Dart/tool artifacts; the host still needs the normal target-specific system prerequisites. Add that SDK's `bin` directory to your shell's PATH, or pass the explicit Flutter executable to the project helper. A source checkout and CLI initialization do not certify native inference artifacts.

From the project root:

```sh
python3 tool/project.py check
python3 -m unittest discover -s tool -p 'test_*.py' -v
python3 tool/project.py doctor --flutter /absolute/path/to/flutter/bin/flutter
flutter pub get
flutter analyze --no-pub lib test tool
```

`check` verifies the active platform files, shared native source paths, core package identity, exact LiteRT-LM pin, JSON syntax, example entrypoint, and absence of optional-provider/high-level speech imports in the core. It does not interpret CMake, CocoaPods, Gradle, or native binaries. `doctor` reports found tools and remaining release inputs. A missing Flutter installation returns exit code 2; other failed prerequisites return a concrete error.

Resolve and analyze optional packages independently from their own directories. The root analyzer intentionally excludes their separate package contexts:

```sh
cd packages/stt_tts_openai
flutter pub get
flutter analyze --no-pub
```

Apply the same commands to `packages/stt_tts_firebase_vertexai`, `packages/stt_tts_audio_device`, `example`, and any chosen `app_profiles/` composition. Keep actual application lockfiles and the optional Rust adapter's reviewed `Cargo.lock` under source control. Do not treat the root library's lower-bound Gemma constraint as an exact application lock.

## 2. Generate or inspect the example hosts

The authored example Dart source, pubspec, tests, and README are independent of Flutter's generated native host scaffolding. To generate missing hosts safely:

```sh
python3 tool/project.py bootstrap-example --flutter /absolute/path/to/flutter/bin/flutter
```

To generate only one host:

```sh
python3 tool/project.py bootstrap-example --platforms=linux --flutter /absolute/path/to/flutter/bin/flutter
```

The helper invokes `flutter create --no-pub --empty` in a temporary directory, then copies only missing platform directories. Existing platforms and authored `example/lib/`, `example/pubspec.yaml`, tests, and README remain intact. A failed Flutter command leaves the existing example untouched. If you intentionally need to regenerate a customized platform later, move it aside yourself before invoking the helper.

The generated hosts receive these required settings:

| Host | Applied settings |
|---|---|
| Android | `RECORD_AUDIO` permission and application minimum API 26 |
| iOS | `NSMicrophoneUsageDescription`, deployment target iOS 16, and `STRIP_STYLE = non-global` on the Runner target's Release and Profile configurations |
| macOS | Microphone usage description, audio-input sandbox entitlement in debug/release, deployment target macOS 13, and `STRIP_STYLE = non-global` on the Runner target's Release and Profile configurations |
| Linux / Windows | Flutter desktop scaffolding with audit environment variables forwarded into CMake before plugins are added |

The Apple strip style keeps the bridge exports in archived apps; see [iOS and macOS](#ios-and-macos). The helper fails if a generated Xcode project lacks exactly one Runner Release and one Runner Profile configuration.

A provisioned project may already include the generated hosts. The helper then reports `unchanged`. Read `example/README.md` for model configuration and application behavior. Its default composition uses local inference; microphone permission still requires the normal operating-system user decision.

## 3. Provision the native audio inputs

Use the precise build/source requirements in [build_specifications.md](build_specifications.md) and the lifetime/patch requirements in [native/NATIVE_CONTRACT.md](../native/NATIVE_CONTRACT.md). The native source is sherpa-onnx **v1.13.8**, linked directly through the C API. Apply the included ownership hardening patch to the exact upstream source before compiling artifacts:

```sh
python3 tool/apply_sherpa_hardening.py --source /absolute/sherpa-onnx --check
python3 tool/apply_sherpa_hardening.py --source /absolute/sherpa-onnx
```

The helper verifies the original source, patch, and resulting source hashes, rejects fuzzy/mismatched input, and replaces the C API source atomically. Retain those hashes and the patch in artifact provenance. [Patch documentation](../native/patches/README.md) includes the reproducible allocation-failure probe against the actual upstream function bodies. Build and review the complete native dependency closure with one compatible ONNX Runtime. No high-level sherpa or whisper package is involved.

The active compatibility entrypoints expect:

| Platform | Default artifact location |
|---|---|
| Android arm64 | `native/prebuilt/android/arm64-v8a/artifacts.json` |
| Linux x64 / arm64 | `native/prebuilt/linux/x64/artifacts.json` or `linux/arm64/artifacts.json` |
| Windows x64 | `native/prebuilt/windows/x64/artifacts.json` |
| iOS | `ios/stt_tts/Frameworks/artifacts.json`, plus reviewed static Sherpa/ORT XCFrameworks |
| macOS arm64 | Equivalent files in `macos/stt_tts/Frameworks/` |

The manifest schemas are under `build_templates/compatibility/`. Generate real checksums from the reviewed outputs. Runtime files, headers, Windows import libraries, source provenance, and all required speech frontends must agree with those contracts. Every C API header is checked against SHA-256 `2a1b95084be8fd1deb3228fcad2fd3f7f0258b64582f7402281ec174c7b7f4ce`.

The input audit root must contain the complete staged native input closure, including the selected LiteRT runtime and any selected cloud native provider. Required consumed runtime paths must resolve inside that root. Stage actual inputs inside the common controlled root; an unrelated copy of the same filename is insufficient. The audit may cover other reviewed files in that complete closure. Keep the directory immutable throughout compilation.

Create the audit report from actual source/build review, following [native_audit.schema.json](native_audit.schema.json). The report uses schema 2, `stage: native-inputs`, reviewed Gemma pins, explicit native runtime identities, five hashed evidence categories, and a complete binary inventory. The checker rejects missing evidence, changed bytes, path escapes, thin archives, known excluded visual components, and inconsistent inventories. It verifies the supplied evidence, not the truth of an unaudited claim.

Run the mandatory independent preflight before each release build:

```sh
python3 tool/project.py verify-inputs \
  --audit-root /absolute/path/to/reviewed-native-inputs \
  --manifest /absolute/path/to/reviewed-native-inputs/audit.json \
  --target linux-x64
```

Input-audit target identifiers are `android-arm64-v8a`, `ios`, `macos`, `windows-x64`, `linux-x64`, and `linux-arm64`. Apple input reports cover the selected XCFramework/slice set. A separate final-app report is required after packaging.

The engine's stock native distribution is not automatically qualified as free of embedded vision capabilities. Enforce the source/component audit and, if needed, use the reviewed reduced engine build described in the build specification. Disabling image inputs, choosing CPU, or stripping symbols does not establish binary composition.

## 4. Pass target build configuration

### Android

Install the selected Android SDK, CMake 3.22.1, and the exact NDK used for the approved native artifacts. The pinned Gemma Android source compiles against SDK 36; the project requires compile SDK 36 or later. The product's minimum runtime API is 26, with arm64 as the initial ABI.

Set these host Gradle properties in `example/android/gradle.properties` or supply their equivalent `-P` values to the Gradle invocation:

- `sttTtsCompileSdk`: the selected installed compile SDK integer, at least 36.
- `sttTtsNdkVersion`: the exact reviewed NDK version.
- `sttTtsNativeAuditRoot`: absolute controlled native-input directory.
- `sttTtsNativeAuditManifest`: absolute schema-2 audit report path.
- `sttTtsNativeAuditTool`: absolute path to `tool/audit_native_artifacts.py` when the native OpenAI adapter is selected.

The compiler shim's 16 KB alignment setting cannot repair an imported `.so`. Verify every native library's ELF/APK alignment and execute a real 16 KB device test. Do not duplicate imported CMake libraries in `jniLibs`, use `pickFirst` to hide a conflict, or strip a required dependency through packaging exclusions.

### Linux and Windows

The host CMake configuration must set cache variables `STT_TTS_NATIVE_AUDIT_ROOT` and `STT_TTS_NATIVE_AUDIT_MANIFEST` before Flutter adds the plugin subdirectories. An OpenAI build also sets `STT_TTS_NATIVE_AUDIT_TOOL`. The bootstrap helper already forwards these from environment variables in newly generated desktop hosts. For an existing customized host, add the following before `include(flutter/generated_plugins.cmake)`:

```cmake
foreach(setting IN ITEMS STT_TTS_NATIVE_AUDIT_ROOT STT_TTS_NATIVE_AUDIT_MANIFEST STT_TTS_NATIVE_AUDIT_TOOL)
  if(DEFINED ENV{${setting}} AND NOT "$ENV{${setting}}" STREQUAL "")
    set(${setting} "$ENV{${setting}}" CACHE PATH "Reviewed stt_tts release input" FORCE)
  endif()
endforeach()
```

Use x64 Windows with the reviewed MSVC runtime. Linux supports x64 and arm64 after their native artifacts pass validation. Linux device capture/playback requires ALSA development headers and runtime (`libasound2-dev` on Ubuntu), in addition to Flutter's normal GTK/Clang/CMake/Ninja development tools. Establish and test the deployment glibc floor; a successful build on a newer workstation is not a compatibility proof.

### iOS and macOS

Use Xcode and Python 3.10+. Both plugins support Swift Package Manager, which Flutter enables by default, and keep their CocoaPods podspecs for projects that turn it off. Supply `STT_TTS_NATIVE_AUDIT_ROOT` and `STT_TTS_NATIVE_AUDIT_MANIFEST`; optionally set `STT_TTS_AUDIT_PYTHON` to an absolute interpreter path. The optional OpenAI adapter supports both routes as well and additionally requires `STT_TTS_NATIVE_AUDIT_TOOL`.

Both Apple routes link the same audited inputs under `ios/stt_tts/Frameworks/` or `macos/stt_tts/Frameworks/` and run the same verifier, `cmake/apple_pod_support.rb`. CocoaPods runs it at `pod install` and in a `before_compile` script phase. The Swift package (`<platform>/stt_tts/Package.swift`) runs it when Xcode loads the package and again before every build through its local `SttTtsVerifyNativeInputs` build-tool plugin. Xcode caches evaluated manifests across builds and build directories, so the build-tool plugin is the per-build check. The verifier needs only the Ruby standard library; the Swift package uses `/usr/bin/ruby` unless `STT_TTS_RUBY` names an interpreter. Flutter attaches the plugin's package through a symlink, through a direct package reference in a plugin's own `example/` project, or, when a path dependency's directory name differs from the package name, through an rsync copy under `build/<platform>/SourcePackages/`. The verifier requires every framework binary to resolve inside the audit root, so when the plugin may be copied, provision `<platform>/stt_tts/Frameworks` as an absolute symlink to the staged directory inside the audit root. A relative symlink or a plain directory copy then fails closed.

The OpenAI adapter follows the same pattern with its own verifier, `packages/stt_tts_openai/cmake/apple_support.rb`. Both of its routes link `packages/stt_tts_openai/<platform>/stt_tts_openai/Frameworks/stt_tts_openai.xcframework`, checked against the sibling `.files.json` and `.link.json` and the native audit. Its Swift package (`packages/stt_tts_openai/<platform>/stt_tts_openai/Package.swift`) runs the verifier at package resolution and links exactly the libraries and frameworks the verified `.link.json` lists, plus the `-u` retention flags for the functions in the adapter header. Its `SttTtsOpenAiVerifyNativeInputs` build-tool plugin reruns the verifier before every build and also fails the build when the cached manifest evaluation links other libraries, frameworks or retained functions than the current inputs require. Xcode re-evaluates the manifest only when the manifest or the build environment changes, so after replacing `.link.json` remove Swift Package Manager's manifest cache (`~/Library/Caches/org.swift.swiftpm/manifests`), as you would rerun `pod install` for CocoaPods. The audit must list every framework archive at its resolved path: stage the XCFramework and its sidecars inside the audit root and provision `<platform>/stt_tts_openai/Frameworks` as an absolute symlink to that directory. The adapter's slices are arm64 only (iOS device, iOS simulator, macOS), so a host build that also links x86_64 (Flutter's command-line simulator builds and universal macOS release builds) fails on the retained symbols; exclude x86_64 in the host app (`EXCLUDED_ARCHS[sdk=iphonesimulator*] = x86_64` for the simulator, `EXCLUDED_ARCHS = x86_64` for macOS).

The project is licensed under the MIT License: the root `LICENSE`, which the Apple verifier requires, and the same file in each package under `packages/`. Before native Apple integration (CocoaPods or Swift Package Manager), supply the real metadata values `STT_TTS_HOMEPAGE`, `STT_TTS_AUTHOR_NAME` and `STT_TTS_AUTHOR_EMAIL`. These are explicit release/integration inputs, not fabricated publication coordinates. The source project and its non-native checks do not require these values. The OpenAI adapter's MIT `LICENSE` is separate from its upstream third-party notice.

The active Apple helpers require regular static arm64 speech archives, retain FFI symbols at the final application link, and rerun the checks before compilation. iOS device and simulator are distinct slices. Engine 1.6.4's macOS companion staging requires the verified upstream procedure or reviewed engine packaging fork described in the build specification; the audio pod must not duplicate those engine assets.

Archived Apple apps also need a host setting that the plugin does not set. Dart resolves the bridge through process symbols (`DynamicLibrary.process()` in `lib/src/audio_native.dart`; the OpenAI adapter does the same), so every `stt_tts_*` function in `native/include/stt_tts_audio.h` must stay in the app executable's export trie. `flutter build ios` and `flutter build macos` run `xcodebuild build`, which does not strip. An archive does: `flutter build ipa`, Xcode's Product > Archive and `xcodebuild archive` strip the installed executable using the app target's Strip Style. Xcode's default for an application, All Symbols (`STRIP_STYLE = all`), removes the bridge exports, and the archived app then fails its first bridge lookup. Set the Runner target's Release and Profile configurations to Non-Global Symbols (`STRIP_STYLE = non-global`; in Xcode, Runner target > Build Settings > Strip Style), as Flutter's C interop guide instructs for [iOS](https://docs.flutter.dev/platform-integration/ios/c-interop#ios-stripping-symbols) and [macOS](https://docs.flutter.dev/platform-integration/macos/c-interop#macos-stripping-symbols). Xcode then strips with `-x`, which removes only local symbols. A Swift package cannot change the host app's build settings, so this is a host requirement for both the CocoaPods and the Swift Package Manager route. The example's iOS and macOS Runner projects carry it, and `tool/project.py bootstrap-example` applies it to newly generated hosts; set it in every other host app. To check an archive, run `xcrun dyld_info -exports` on the archived executable (`Runner.app/Runner` on iOS, `<App>.app/Contents/MacOS/<App>` on macOS) and confirm that it lists every bridge function.

Once target inputs, host configuration, and local models are ready, run `flutter pub get` and `flutter run -d <device-id>` from `example/`. A native build failure identifying an absent audit/artifact is an unmet release input; do not disable the gate to turn it into a runtime crash.

## 5. Contract and native fault tests

Use the genuine Flutter test engine for the pipeline wrappers, sentence tests,
audio method-channel tests, example controller, widgets, and rendered-screen
checks:

```sh
python3 tool/test_flutter_contracts.py --groups pipeline,audio,example
```

Pass `--flutter /absolute/path/to/flutter/bin/flutter` when Flutter is not on
PATH. The helper resolves a separate minimal Flutter package under
`build/flutter_contract_tests`, then maps its package URIs to the actual project
source files. It runs `flutter test --no-pub` with that graph; it does not replace
Flutter APIs or project implementations. Audio tests use Flutter's explicit
method-channel mocks, and pipeline tests use controlled brain/audio owners.
Native inference downloads, inference runtime loading, and production native
plugin registration are outside this graph. The generated
`VALIDATION_SCOPE.json` records the exact framework revision and selected groups.
This engine-backed contract check complements, rather than replaces, analysis
of each actual production package graph in section 6.

The following direct Dart harnesses additionally exercise the actual
router/coordinator/segmenter and model-store code. The model harness uses bounded
fixture files to test integrity, cancellation, atomic activation/recovery, and
leases; it does not run model inference. Run these from the project root after
resolving its dependencies:

```sh
dart test/brain_router_harness.dart
dart test/brain_router_race_harness.dart
dart test/brain_router_revision_harness.dart
dart test/voice_coordinator_harness.dart
dart test/sentence_regression_harness.dart
dart test/model_provisioning_harness.dart
```

These commands are focused reproductions. The first five overlap the genuine
Flutter source-contract suites, so CI runs only the model-store harness after
those suites instead of immediately repeating the same pipeline checks.

Invoke these scripts with `dart` directly. `dart run` or an ordinary
`flutter test` inside the full inference dependency graph can invoke native code
asset hooks and download runtime files. Those are different checks with
additional native prerequisites. The source-mapping helper above deliberately
uses a separate, genuine Flutter graph without those inference hooks.

The Linux FFI probe compiles the real C++ bridge against a fake sherpa
implementation, then exercises the actual Dart workers. It verifies ABI and
ownership behavior, not model quality or ORT inference:

```sh
python3 tool/project.py fetch-sherpa-header
python3 tool/run_native_ffi_probe.py \
  --sherpa-include build/validation/include \
  --packages .dart_tool/package_config.json
```

The header fetch obtains only the exact upstream C header over HTTPS, with a
bounded download and fixed checksum. A supplied mismatched header is rejected.
Offline users can provide the same verified header or another verified include
directory. Test binaries stay under `build/` and are never selected by platform
loaders in an application.

The upstream ownership probe checks the exact source, patch, and patched-result
hashes, compiles the relevant real C API function bodies with controlled native
stand-ins, reproduces the original allocation defect, and verifies its fix:

```sh
curl --fail --show-error --location --proto '=https' --proto-redir '=https' \
  --max-time 60 --max-filesize 4194304 \
  https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v1.13.8/sherpa-onnx/c-api/c-api.cc \
  --output build/validation/c-api.cc
python3 tool/run_sherpa_allocation_probe.py \
  --source-file build/validation/c-api.cc \
  --header-root build/validation/include --sanitizers
```

This probe uses allocation counters plus AddressSanitizer and
UndefinedBehaviorSanitizer. Its intentional failing-baseline allocation run
disables LeakSanitizer. It does not compile the complete ONNX/sherpa runtime or
substitute for real-model leak qualification. The workflow downloads the source
with a bounded Python reader and verifies its provenance before this check.

After independently resolving the optional package manifests, run the OpenAI
Dart worker/FFI contract against its explicit test ABI and Firebase validation
against its actual pinned pure-Dart parser:

```sh
mkdir -p build/validation
cc -std=c11 -shared -fPIC -O1 -Wall -Wextra -Werror \
  packages/stt_tts_openai/test/fake_openai.c \
  -o build/validation/libstt_openai_fake.so
dart --packages=packages/stt_tts_openai/.dart_tool/package_config.json \
  packages/stt_tts_openai/test/worker_probe.dart \
  "$PWD/build/validation/libstt_openai_fake.so"
dart --packages=packages/stt_tts_firebase_vertexai/.dart_tool/package_config.json \
  packages/stt_tts_firebase_vertexai/test/credential_validation_harness.dart
dart --packages=packages/stt_tts_firebase_vertexai/.dart_tool/package_config.json \
  packages/stt_tts_firebase_vertexai/test/response_validation_harness.dart
```

The fake OpenAI ABI validates the Dart worker boundary; the separate Rust tests
validate the actual optional transport against localhost. Neither uses a real
cloud credential or paid request. Desktop actor/PCM sanitizer tests and actual
ALSA null-device integration commands are documented in
[the audio-device native README](../packages/stt_tts_audio_device/native/README.md).
The null device proves ALSA state sequencing, not physical microphone/speaker
behavior or resampler quality.

## 6. CI and source handoff

`.github/workflows/validate.yml` pins the official Flutter source tag/commit and
GitHub Action commits. To reproduce its actual dependency-resolution and source
analysis stage from the project root, use Bash:

```bash
packages=(
  . example
  packages/stt_tts_audio_device
  packages/stt_tts_openai
  packages/stt_tts_firebase_vertexai
  app_profiles/local_only app_profiles/openai
  app_profiles/firebase_vertexai app_profiles/combined
)
for package in "${packages[@]}"; do
  (cd "$package" && flutter pub get)
done
for package in "${packages[@]}"; do
  (cd "$package" && flutter analyze --no-pub)
done
```

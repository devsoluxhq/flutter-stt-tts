# Proposal: migrate local reasoning from `flutter_gemma` to `flutter_edge_ai`

Status: **research only, not authorized**. Nothing in this document changes a
pin, lockfile, gate or source file. Checked on **2026-12-11** with Flutter
3.50.3 / Dart 3.14.3. Claims marked **[unverified]** were not proven by
reading package source, pub.dev metadata or a resolution probe.

Evidence method:

- pub.dev metadata from `https://pub.dev/api/packages/<name>` and
  `.../publisher`.
- Package sources read from the Pub cache (`~/.pub-cache/hosted/pub.dev/…`).
- Three throwaway resolution probes in a temporary directory outside the
  repository, using `flutter pub get` only. No build hook, `flutter run`, `flutter test` or
  `flutter build` was executed, and no native archive was downloaded.
- HTTP `HEAD` checks of the GitHub release URLs (status only, no body).

## 1. Summary and recommendation

- The successor set is **`flutter_edge_ai` 2.8.0**, **`flutter_edge_ai_litertlm`
  1.23.1**, and a new transitive runtime package, **`litertlm_dart` 0.20.2**.
  The LiteRT-LM native distribution and its build hook now live in
  `litertlm_dart`. `flutter_edge_ai_litertlm` has no hook. All three packages
  have the same publisher (`sashadenisov.dev`) and the same MIT licence as
  the discontinued packages.
- The engine no longer depends on an embeddings package. The resolved graph
  drops `flutter_gemma_embeddings` and `dart_sentencepiece_tokenizer`.
- The API seam survives almost unchanged. `FlutterEdgeAi.initialize`,
  `LiteRtLmEngine`, `createModel(spec, RuntimeConfig)`, `ModelFileType.litertlm`,
  `fromFile(...).install()`, `sizeInTokens`, `stopGeneration` and `close` all
  exist. These changes are required:
  - the package and import names change;
  - `RuntimeConfig` is now imported from `package:flutter_edge_ai/engine.dart`;
  - `GemmaLogLevel` becomes `EdgeAiLogLevel`;
  - `createChat` is deprecated (2.6.0), so use `openChat`;
  - `isThinking` becomes `enableThinking` (2.1.0).
- The successor allows `code_assets` 1.x **and** 2.x (`>=1.2.0 <3.0.0`). The
  probes verified both outcomes:
  - With `ffigen ^23.0.0`, resolution picks `code_assets` 2.2.0. This
    includes the pinned Firebase stack (`firebase_vertexai` 2.2.0 /
    `firebase_ai` 3.2.0).
  - With the current `ffigen ^21.0.0`, resolution picks `code_assets` 1.2.1.

  The ffigen upgrade can therefore be a separate, later step. ffigen 22
  rewrote the Dart config API, and `tool/ffigen.dart` uses the removed
  `include:` callbacks.
- The migration **does not resolve the strict vision-free release gate**. The
  successor still ships stock multimodal LiteRT-LM builds and has no text-only
  build option. It also raises two platform floors that conflict with this
  repository's baseline:
  - macOS 14.0, required by the `flutter_edge_ai_litertlm` plugin shell; the
    repository uses 13.0.
  - Android `minSdk 30`, as documented by the successor; the repository uses 26.

**Recommendation:** migrate, but only as a separately authorized and gated
change, after the owner decides the questions in §9. Pin all three packages
exactly. `litertlm_dart` must be pinned directly, because the adapter's
`^0.20.1+1` range lets the native bundle change without an adapter release.
Do the engine swap first and keep `ffigen ^21.0.0`, then move ffigen in a
follow-up.

Staying on the discontinued pins remains possible today, with growing costs
(§7.2). Do not start migration work until the owner approves the macOS,
Android, fork and audit-schema decisions.

## 2. Successor packages

| Package | Latest (published) | Replaces | Publisher | Dart / Flutter floor | Key dependencies | Platforms / notes |
|---|---|---|---|---|---|---|
| `flutter_edge_ai` | 2.8.0 (2026-11-28) | `flutter_gemma` (pub.dev `replacedBy`) | `sashadenisov.dev` | `>=3.12.0 <4.0.0` / `>=3.44.0` | `hooks ^2.0.0`, `code_assets >=1.2.0 <3.0.0`, `path_provider`, `shared_preferences`, `background_downloader ^9.5.6`, `genai_primitives` (publisher `labs.flutter.dev`), `large_file_handler`, `mutex`, `crypto` | Plugin on Android, iOS, macOS, Linux, Windows and web. Android `compileSdk 36`, `minSdkVersion 24`, namespace still `dev.flutterberlin.flutter_gemma`. SwiftPM: iOS 15.0, macOS 10.15. Its hook registers no bundle (`_bundles` empty), as in 1.8.3. |
| `flutter_edge_ai_litertlm` | 1.23.1 (2026-12-07); `1.24.0-dev.20261205` prerelease (2026-12-08) exists | `flutter_gemma_litertlm` (rename stated in 1.8.6 description) | `sashadenisov.dev` | `>=3.12.0 <4.0.0` / `>=3.44.0` | `flutter_edge_ai >=2.7.0 <2.9.0`, `litertlm_dart ^0.20.1+1`, `ffi`, `mutex`, `crypto`, `path_provider` | No hook. Declares a macOS `ffiPlugin` whose `Package.swift` and podspec require **macOS 14.0** and deliver no library. |
| `litertlm_dart` (new, transitive) | 0.20.2 (2026-12-10); `0.21.0-dev.*` prereleases exist | Runtime and hook formerly inside `flutter_gemma_litertlm` (adapter 1.21.0 moved them) | `sashadenisov.dev` | `>=3.12.0 <4.0.0` (pure Dart) | `hooks ^2.0.0`, `code_assets >=1.2.0 <3.0.0`, `ffi`, `yaml`, `mutex`, `crypto` | Owns `hook/build.dart`, native bundle `native-v0.20.2`, native build scripts and patches (`native/litert_lm/`), and a 53,514-line `NOTICES` file. |
| `flutter_edge_ai_embeddings` | 2.3.3 (2026-11-20) | `flutter_gemma_embeddings` | `sashadenisov.dev` | as above | `flutter_edge_ai ^2.3.0`, `dart_sentencepiece_tokenizer` | **Not needed.** The engine dropped this dependency in 1.8.0. |

Other packages from the same publisher exist and must stay out of the graph:
`flutter_edge_ai_mediapipe` 1.3.1, `_onnx` 0.10.1, `_speech` 0.7.3, `_rag` 1.3.0,
`_agent` 0.4.4, `_llama` 0.2.0, `_builtin_ai` 0.4.3, `_sqlite` 2.3.0, `_any`
0.2.0 and `_diagnostics` 0.6.1. pub.dev has no `flutter_edge_ai_diffusers` or
`flutter_edge_ai_platform_interface`.

Archive SHA-256 values (pub API `archive_sha256`; they match the probe lockfile):

```text
flutter_edge_ai-2.8.0.tar.gz            20e01689d07e499977c4b11a05d7dcf139985bd5f86751fd5f25b94506b0fb11
flutter_edge_ai_litertlm-1.23.1.tar.gz  4dddf70a61737fccef20c5a33e7b32ce48318579a13ea44ef0c36f13e0cbd5e1
litertlm_dart-0.20.2.tar.gz             bd88b97dcd20995b53411126bb4b301c90d5f2e2c48110fbed2cdd4e4b0ee291
litertlm_dart-0.20.1+1.tar.gz (floor)   1f4317e12b0fff63d00c15564990bccd1b18ed8a4fab64fda83b351e4753c320
```

The pub API still reports the reviewed archives with the SHA-256 values
recorded in `docs/gemma_notes.md`:

- `flutter_gemma` 1.8.3: `35708ea9…481e`
- `flutter_gemma_litertlm` 1.6.4: `4b119e35…8a34b`

None of the old or new versions are retracted.

**Resolution probes.** Each probe pinned `flutter_edge_ai` 2.8.0 and
`flutter_edge_ai_litertlm` 1.23.1, and each resolved on Flutter 3.50.3:

| Probe | Emulates | Notable resolved versions |
|---|---|---|
| `edgeai-probe` | Engine with `ffigen ^23.0.0` | `litertlm_dart` 0.20.2, `code_assets` 2.2.0, `ffigen` 23.0.0 |
| `edgeai-probe/ffigen21` | Core dependencies with `ffigen ^21.0.0` | `code_assets` 1.2.1, `ffigen` 21.0.0 |
| `edgeai-probe/combined` | Combined profile: pinned Firebase stack, `ffigen ^23` | Firebase pins unchanged, `code_assets` 2.2.0 |
| `edgeai-probe/local_only` | `app_profiles/local_only` | See below |

Compared with `app_profiles/local_only/pubspec.lock`, the `local_only` probe:

- removes `flutter_gemma`, `flutter_gemma_litertlm`, `flutter_gemma_embeddings`
  and `dart_sentencepiece_tokenizer`;
- adds `flutter_edge_ai`, `flutter_edge_ai_litertlm` and `litertlm_dart`;
- also moves `code_assets` 1.2.1 → 2.2.0, `objective_c` 9.5.0 → 9.6.4 and
  `shared_preferences_foundation` 2.5.7 → 2.6.2. The legacy `code_assets ^1`
  cap was holding these back.

## 3. API mapping

The current first-party importers are `lib/src/gemma_brain.dart` (three
imports) and `lib/models_flutter.dart` (import and re-export of `ModelType`
and `PreferredBackend`). No example, profile or adapter source imports
`package:flutter_gemma` directly.

Path abbreviations used in this table:

- `EA` = `flutter_edge_ai-2.8.0`
- `EL` = `flutter_edge_ai_litertlm-1.23.1`
- `LD` = `litertlm_dart-0.20.2`
- `FG` = `flutter_gemma-1.8.3`
- `GL` = `flutter_gemma_litertlm-1.6.4`

| Current use (legacy location) | Successor equivalent (location) | Notes |
|---|---|---|
| `import 'package:flutter_gemma/flutter_gemma.dart'` | `import 'package:flutter_edge_ai/flutter_edge_ai.dart'` (`EA/lib/flutter_edge_ai.dart`) | Every export now has an explicit `show` list. The barrel also exports a new `ModelFamily` interface. This repository has its own `ModelFamily` enum (`lib/src/models/manifest.dart:48`), so an unqualified import of both is ambiguous. Today's `show ModelType, PreferredBackend` avoids that. |
| `import 'package:flutter_gemma/core/registry/runtime_config.dart'` (`FG/lib/core/registry/runtime_config.dart`) | `RuntimeConfig` exported by `package:flutter_edge_ai/engine.dart` (`EA/lib/engine.dart:21`; class at `EA/lib/src/registry/runtime_config.dart:11`) | The old path no longer exists, and `lib/src` is declared non-public. `engine.dart` is documented as the engine-package SPI, so using it from an app is still a version-sensitive seam. Fields used today (`maxTokens`, `modelPath`, `preferredBackend`, `supportImage`, `supportAudio`, `enableSpeculativeDecoding`, `maxConcurrentSessions`) are unchanged. New optional fields: `multimodalOrder`, `activationDataType`. |
| `import 'package:flutter_gemma_litertlm/flutter_gemma_litertlm.dart'` | `import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart'` | Conditional export of `src/litert_lm_engine.dart`. |
| `FlutterGemma.initialize(inferenceEngines: const [LiteRtLmEngine()])` (`FG/lib/core/api/flutter_gemma.dart:137`) | `FlutterEdgeAi.initialize(inferenceEngines: const [LiteRtLmEngine()])` (`EA/lib/src/api/flutter_edge_ai.dart:169`) | Same behaviour. It still restores the persisted active-model identity and still auto-registers the engine's Hugging Face manifest resolver, but performs no network access at registration. New parameter: `embeddingTokenizers`. RAG parameters (`vectorStore`, `filterSchema`) are removed. |
| `LiteRtLmEngine()` (`GL/lib/src/litert_lm_engine.dart:99`) | `const LiteRtLmEngine({backendFallback = true, nativeLogLevel, thinkingTokenBudget})` (`EL/lib/src/litert_lm_engine.dart:52`) | `backendFallback: false` makes exactly one load attempt. With `PreferredBackend.cpu` there is nothing to fall back to. |
| `engine.createModel(spec, RuntimeConfig(...))` in the worker (`GL/…/litert_lm_engine.dart:124`) | Same signature (`EL/lib/src/litert_lm_engine.dart:149`) | Still a "pure factory" returning a bare `InferenceModel` that the caller owns. Changes: the backend list now comes from the bundle header (`readEngineBundle`), and the vision and audio encoders load only when `supportImage`/`supportAudio` are set. The context floor is still 1024 (`LD/lib/src/api/engine.dart:59`). It uses `path_provider` for its cache dir, as before. Its NPU host uses `rootBundle` and a `MethodChannel`, which matters only for `PreferredBackend.npu`; `voiceBrainConfigFromBundles` rejects NPU. |
| `ModelFileType.litertlm` (`FG/lib/core/model.dart:17`) | Same (`EA/lib/src/model.dart:41`) | Engine routing is still `spec.fileType == ModelFileType.litertlm`. |
| `ModelType.qwen3` / `.gemma4` | Same (`EA/lib/src/model.dart:27` / `:17`) | `ModelType` now `implements ModelFamily`. |
| `PreferredBackend.{cpu,gpu,npu}` | Same (`EA/lib/src/domain/platform_types.dart:32`) | — |
| `FlutterGemma.installModel(modelType:, fileType:).fromFile(path).install()` (`FG/…/flutter_gemma.dart:278`) | `FlutterEdgeAi.installModel(...).fromFile(path).install({bool activate = true})` (`EA/lib/src/api/flutter_edge_ai.dart:324`; builder `EA/lib/src/api/inference_installation_builder.dart:127`, `:334`) | `fromFile` still registers the external path without copying (`EA/lib/src/handlers/file_source_handler.dart:12-14`). Since 2.2.1 a `fromFile` model is active again after restart, and uninstalling never deletes the app's file. **New:** `install(activate: false)` returns a spec without persisting it as the active model, which suits the worker-owned design. **[unverified]** whether `activate: false` behaves identically for `fromFile` on every platform. |
| `installation.spec` | `InferenceInstallation.spec` (`EA/…/inference_installation_builder.dart:770-771`) | `InferenceModelSpec` remains a plain value type, so it can still be sent to the worker isolate. |
| `FlutterGemma.logLevel = GemmaLogLevel.none` (`FG/…/flutter_gemma.dart:102`) | `FlutterEdgeAi.logLevel = EdgeAiLogLevel.none` (`EA/…/flutter_edge_ai.dart:136`; enum at `EA/lib/src/utils/edge_ai_log.dart:16`) | `lib/fix_data.yaml` covers this rename and three others. Some notices print in every build regardless of level. Example: a once-per-chat "reasoning was hidden" note (`EA/lib/src/chat.dart:229`). It prints only a character count. |
| `model.activeBackend`, `model.maxTokens` | Same (`EA/lib/src/interface.dart:281`, `:292`) | The FFI model reports `engine.maxNumTokens`, the actual context. |
| `model.createChat(... isThinking: false ...)` (`FG/lib/flutter_gemma_interface.dart:348`, `isThinking` at `:359`) | `model.openChat(... enableThinking: false ...)` (`EA/lib/src/interface.dart:672`) | `createChat` still exists, but is `@Deprecated` until 3.0.0 (`:583`). It would fail `flutter analyze --fatal-infos`. `openChat` opens an independent session that the caller must close; the adapter already closes it in `finally`. The context-rotation path closes before reopening (`EA/lib/src/chat.dart:1512`), so `maxConcurrentSessions: 1` holds. |
| `chat.session.sizeInTokens(text)` | Same (`EA/lib/src/chat.dart:51`; FFI `EL/lib/src/adapter/ffi_inference_model.dart:1280`) | Uses the native tokenizer, with the same conservative 2-characters-per-token fallback. It is still a **synchronous** FFI call on the calling isolate, under a mutex (`LD/lib/src/ffi/litert_lm_client.dart:5127`). The persistent worker isolate remains justified. |
| `chat.addQueryChunk(Message.text(text:, isUser: true))` | Same (`EA/lib/src/chat.dart:242`; `EA/lib/src/message.dart:90`) | Qwen3's ` /no_think` is still appended with thinking off (2.7.0 note). |
| `chat.generateChatResponseAsync()` → `TextResponse.token` | Same (`EA/lib/src/chat.dart:698`; `EA/lib/src/model_response.dart:8-9`) | Thought-channel text is a `ThinkingResponse` for every model type (2.1.0), which the adapter already discards. A `context_full` turn now fails with `ContextLimitException`. Cancelling the subscription also stops generation. |
| `chat.stopGeneration()` | Same (`EA/lib/src/chat.dart:1604` → `EL/…/ffi_inference_model.dart:1324`) | The text ends cleanly with what was generated, even when native sends no end event; the code notes that iOS sends none after a cancel (`EL/lib/src/reported_engine_turn.dart:16`). |
| `chat.close()` | Same (`EA/lib/src/chat.dart:1609` → `EL/…/ffi_inference_model.dart:1361`) | Idempotent. |
| `model.close()` | Same (`EL/…/ffi_inference_model.dart:837`) | Idempotent, and a second call waits for the teardown. A turn cut short by a close ends with `LiteRtLmSessionClosedError`, a `StateError` (`EL/lib/src/adapter/turn_errors.dart:13`, since 1.20.0). The adapter stops before it closes, so this path is not normally hit. |
| `ToolChoice.none`, `tools: const []` | Same (`EA/lib/src/tool.dart:25`) | Since 1.22.0, `none` opens the conversation without tools. |
| Error types | Legacy: `BackendInitException` (`GL/lib/src/ffi/backend_preference.dart:64`). Successor: `BackendInitException` (`EL/lib/src/litert_lm_load_errors.dart:38`), `LiteRtLmBundleException` (re-exported from `litertlm_dart`), `LiteRtLmEngineCreateException`, `NpuDispatchUnavailableException`, `LiteRtLmSessionClosedError`, `ContextLimitException` (`EA/lib/src/interface.dart:1076`) | `_asBrainError` maps every foreign error to `inferenceFailed`, so nothing breaks at compile time. Optional improvements: map `ContextLimitException` to `contextExceeded`, and `LiteRtLmBundleException` to `invalidConfiguration`. |
| Sampling defaults | Legacy `createChat` defaulted `randomSeed` to 1 (`FG/lib/flutter_gemma_interface.dart:350`) | Since 2.2.0, unset sampling comes from the model file, then its family. The adapter sets temperature, topK and topP explicitly. `randomSeed` becomes unset (engine default). **[unverified]** effect on determinism. |
| `models_flutter.dart` re-export `show ModelType, PreferredBackend` | Re-export from `package:flutter_edge_ai/flutter_edge_ai.dart` | Changes the public type identity of `GemmaBrainConfig.modelType`/`preferredBackend` for `stt_tts` consumers. `local_voice_brain.dart` exports `gemma_brain.dart`. |

No other `flutter_gemma` or LiteRT-LM symbol is used. The cancellation
contract `GemmaBrain` relies on (stop, then drain to the end of the stream,
then close) is preserved, and is more robust on iOS.

## 4. Native build hook and code-assets impact

Comparison of the hook that owns LiteRT-LM:

| Aspect | Legacy `flutter_gemma_litertlm` 1.6.4 (`GL/hook/build.dart`) | Successor `litertlm_dart` 0.20.2 (`LD/hook/build.dart`) |
|---|---|---|
| Native release | `native-v0.16.0`: LiteRT-LM `924e79c9`, LiteRT `0ff28117` | `native-v0.20.2` (`LD/lib/src/runtime/native_release.dart`): LiteRT-LM v0.20.2 `5a1cfa11`, LiteRT `28e1e805`, ML Drift `1b18771f`, plus a project patch set (`native/litert_lm/patch_c_api.sh` sections up to 42, `native/litert_lm/patches/*.patch`) |
| Builder | Maintainer builds | Hook comments: "Linux and Windows: CI run 48376074283; Apple and Android: local builds (NDK r29)" **[unverified]** |
| Download URL | `https://github.com/DenisovAV/flutter_gemma/releases/download/native-v0.16.0/…`. The repository was renamed (GitHub API: "Moved Permanently"). The `android_arm64` asset still answered HTTP 200 through redirects on 2026-12-11. | `https://github.com/DenisovAV/flutter_edge_ai/releases/download/native-v0.20.2/…`. HTTP 200 on 2026-12-11. |
| Targets (archives) | 7: `linux_x86_64`, `linux_arm64`, `windows_x86_64`, `macos_arm64`, `ios_arm64`, `ios_sim_arm64`, `android_arm64` | Same 7 |
| Unsupported targets | Same as successor | Windows arm64, Android x86_64/armv7, Intel macOS and the Intel iOS simulator are **skipped without error**. The build succeeds and the app fails at first load. |
| Selection | OS + architecture + iOS SDK, mapped to a directory name | Same, then: (1) a complete package-relative override `native/litert_lm/prebuilt/<dir>/` (an incomplete one now fails the build); (2) the per-user cache `<cache>/litertlm_dart/native/native-v0.20.2/<dir>`; (3) download, SHA-256 check against the hook map, atomic extract |
| Cached directory | Not re-hashed | Not re-hashed; only the main library's presence is checked. The repository's audit gate must keep hashing the staged bytes. |
| Apple contents | `LiteRtLm`, `StreamProxy`, plus companions: `GemmaModelConstraintProvider`, `LiteRtMetalAccelerator`, `LiteRtTopKMetalSampler`. On macOS the companions are skipped and need a host Podfile staging block. The example's Podfile has none. | Only `LiteRtLm` and `StreamProxy`. The Metal accelerator is linked into `libLiteRtLm`; tool-call constraints are built with LLGuidance; no Google prebuilt constraint provider ships. |
| Android contents | `LiteRtLm`, `StreamProxy`, GPU/OpenCL companions, plus the Qualcomm dispatch and 10 QNN runtime libraries, **registered by default** | `LiteRtLm` (OpenCL accelerator and sampler linked in) and `StreamProxy`. The Qualcomm, Google Tensor and MediaTek NPU stacks only ship with `hooks.user_defines.litertlm_dart` opt-ins (`qualcomm_npu`, `google_tensor_npu`, `mediatek_npu`). |
| Linux/Windows contents | `LiteRt`, WebGPU accelerator, Dawn, samplers, constraint provider; Windows adds DXC and the Intel NPU stack (`LiteRtDispatch`, OpenVINO, TBB) | `LiteRt`, WebGPU accelerator and Dawn (built from LiteRT source since 0.20.0); Windows adds DXC and the Intel NPU stack in **every** Windows x64 build, now on OpenVINO **2026.5.0 rc1** |
| Dangerous opt-ins | — | `gpu_artisan: true` bundles Google's prebuilt LiteRT-LM. It must never be set. |
| Other side effects | — | On macOS targets the hook writes a no-op stager into `~/Library/Caches/flutter_gemma/macos_arm64/`. It also reads the workspace `pubspec.yaml` and fails if a define remains under the old `flutter_edge_ai_litertlm` key. This repository has no `user_defines`. |
| `code_assets` | `^1.2.0` | `>=1.2.0 <3.0.0` |

Native archive SHA-256 values for `native-v0.20.2`, as declared in
`LD/hook/build.dart`. The archives themselves were **not** downloaded or
re-hashed here **[unverified against the served bytes]**:

```text
litertlm-linux_x86_64.tar.gz    6ed62f668096b59f8cf11c7dccf207f2d7b98d88368e09bcc219ec282df87e27
litertlm-linux_arm64.tar.gz     3a3315fbe9e549fadc644642fec46271ac33ec7a3c96c9f3e316de948ddd7201
litertlm-windows_x86_64.tar.gz  fcfe630ee9b89bac26139a5f54141b8b9b825fc75f020317f83d1cd5cec00143
litertlm-macos_arm64.tar.gz     0cb3448eb74600b42eba921605f01cdc0279cc431e67afdaf1b520f0ab7cbf32
litertlm-ios_arm64.tar.gz       90a42ad65687e2dfae26865f371848ea5eb1c89675e2d78c598323dddccd1f6b
litertlm-ios_sim_arm64.tar.gz   57cdf9f0c145793f9d811f7efdeb225a952d5bcd73fa49e5482259c420f60c11
litertlm-android_arm64.tar.gz   ee4ff012eaeaf329ffa03a446c71c499b7cbef44bcb442c0f8709e5255a7a209
```

**ffigen:**

- ffigen 22.0.0, 22.1.0 and 23.0.0 require `code_assets ^2.0.0`.
- `native_toolchain_c` needs `code_assets` 2.x from 0.19.4 onwards.

The successor allows 2.x, so ffigen 22+ becomes resolvable; the probe
resolved ffigen 23.0.0. That upgrade is not free:

- ffigen 22 replaced the callback-style Dart config (`include:`, `rename`,
  and others) with a `Visitor`/AST API. `tool/ffigen.dart` uses `include:`
  callbacks.
- ffigen 23 deprecates the YAML config.

The regenerated `audio_bindings` must be diffed and reviewed.

**Vision-free requirement** (`docs/build_specifications.md` §"Strict absence
…"). The successor is still a stock multimodal runtime:

- `build_android.sh` builds upstream `//c:libLiteRtLm`.
- The README documents vision and audio encoders and EmbeddingGemma 2 image
  towers.
- No text-only hook option exists.
- The Windows OpenVINO stack ships in every build. Its `NOTICES` entries
  include OpenCV and Mask R-CNN attributions (`LD/NOTICES` lines
  40730–42017). The audit's `FORBIDDEN` list contains `opencv`. **[unverified]**
  whether those components are compiled into the shipped DLLs.

Two things improve: fewer default companions, and in-package, versioned
native build scripts plus patches that a reviewed text-only rebuild could
start from. **[unverified]** whether LiteRT-LM v0.20.2 can be built without
its vision executors. A text-only artifact still needs one of:

- a pinned fork or path copy of `litertlm_dart`, whose override directory is
  package-relative, so in the Pub cache unless forked;
- a release blocked under the strict constraint.

## 5. Repository gates impact

| Gate / artifact | Current expectation | Required change after migration |
|---|---|---|
| `tool/project.py check` (lines 98-99) | Regex `^  flutter_gemma_litertlm: "1.6.4"` | Replace it with exact checks for `flutter_edge_ai_litertlm: "1.23.1"` and, if approved, `litertlm_dart: "0.20.2"`, plus the decided `flutter_edge_ai` literal. Consider adding successor engine and capability packages (`flutter_edge_ai_mediapipe`, `_onnx`, `_speech`, `_rag`, `_agent`, `_llama`, `_builtin_ai`, `_embeddings`) to the core-forbidden list. No `tool/test_project.py` case asserts the pin. |
| `tool/audit_native_artifacts.py` (lines 155-162) | `dart_packages` must contain `flutter_gemma == 1.8.3` and `flutter_gemma_litertlm == 1.6.4`; excludes `flutter_gemma_mediapipe`, `_onnx`, `_diffusers` | New required pins (`flutter_edge_ai`, `flutter_edge_ai_litertlm`, `litertlm_dart`). Extend the exclusion list to the successor names above and keep the legacy names. `native_packages.litert-lm` should identify `native-v0.20.2` (free-form string today). |
| `docs/native_audit.schema.json` (`dart_packages` required keys and `const` values, lines 101-113) | `schema: 2`, consts 1.8.3 / 1.6.4 | Owner decision: edit the consts in schema 2, or introduce `schema: 3`. The checker rejects obsolete schemas, so reports already produced would become invalid either way. |
| `tool/test_audit_native_artifacts.py` (fixture lines 31-34; `test_rejects_moved_gemma_baseline` at 90-92) | Fixture with the legacy names and `native-v0.16.0-fixture` | Update the fixture, rename the test, and add a negative case for an unpinned `litertlm_dart`. |
| `docs/gemma_notes.md` archive SHA-256 identities | `flutter_gemma` 1.8.3 / `_litertlm` 1.6.4 | Add a new dated evidence section with the archive SHA-256 values in §2, the native archive SHA-256 values in §4 (after they are verified against downloaded bytes), and the API seam in §3. Do not rewrite the historical record. |
| `example/pubspec.yaml`, `app_profiles/{local_only,openai,firebase_vertexai,combined}/pubspec.yaml` | `flutter_gemma: "1.8.3"` | `flutter_edge_ai: "2.8.0"`, or remove the direct pin if the core pins exactly (owner decision). Refresh all eight tracked lockfiles and review every transitive change (§6). |
| Apple hosts (another agent is editing these; coordinate) | macOS 13.0 in `example/macos/Podfile`, `Runner.xcodeproj`, `tool/project.py configure_host_permissions` | `flutter_edge_ai_litertlm` requires macOS 14.0. **[unverified, not executed]** CocoaPods and SwiftPM are expected to refuse a 13.0 host. |
| Android | Product `minSdk 26`; template `compileSdk >= 36` (`build_templates/compatibility/android/build.gradle:13` names `flutter_gemma 1.8.3`) | `compileSdk 36` is unchanged. The successor docs require `minSdk 30` for LiteRT. **[unverified]** whether the binaries actually fail on API 26–29. The legacy docs state no minSdk. The merged manifest gains many `uses-native-library required="false"` entries (Google Tensor, MediaTek NeuroPilot); review them in the final-app audit. |
| `.github/workflows/validate.yml` | No Gemma-specific step. It runs `tool/project.py check`, the unit tests, and `flutter pub get`/`analyze` in nine roots. | It fails until the gates and fixtures above are updated. Resolution itself succeeded in the probes. No native hook runs in this workflow. |
| Docs that name the pins | README.md (≈55-72), `docs/BUILDING.md` (9, 31, 41, 95, 114), `docs/build_specifications.md` (17-19, 24, 42, 96, 106, 114-120), `docs/CLOUD_DEPENDENCIES.md` (42-43, 70), `docs/PROJECT_VALIDATION.md`, `PROJECT_PLAN.md` (17, 54-55, 65, 82, 112, 168-177, 240-242, 292), `CHANGELOG.md`, `app_profiles/README.md`, `build_templates/README.md` (9, 20), `AGENTS.md`, `.agents/skills/flutter-dependency-and-runtime-standards/SKILL.md` (protected-pins table) | Update them in the migration change. Add dated validation records. |

## 6. Changelog review

| Interval | Source | Availability | Relevant entries |
|---|---|---|---|
| `flutter_gemma` 1.8.3 → 1.11.4 → `flutter_edge_ai` 2.8.0 | `EA/CHANGELOG.md` (1.8.4 … 2.8.0) | `flutter_gemma` 1.11.4's own CHANGELOG contains only the "Moved to" line. The entries for 1.8.4–1.11.3 were read from the successor's CHANGELOG; the individual `flutter_gemma` 1.8.4–1.11.3 archives were **not** inspected **[unverified that they match]**. `flutter_edge_ai` 0.0.1-dev.1 (2026-07-13) has no entry and is not on the path. | 1.9.0: embedding tokenizers registered via `initialize`. 1.11.4: rename, plus `dart fix`. 2.0.0: RAG split out, aliases removed. 2.1.0: **`isThinking` → `enableThinking`**; `ThinkingResponse` for every model type. 2.1.2: `code_assets` 2.x allowed. 2.2.0: **unset sampling comes from the model file** (no greedy default). 2.2.1: `fromFile` models persist; uninstall keeps the app's files; `isClosed`. 2.3.0: **internals move to `lib/src`; engines import `engine.dart`**. 2.5.0: deprecated members removed; `openModel`. 2.6.0: **`createChat`/`createSession` deprecated**; `ContextLimitException`; engine SPI owns sessions. 2.7.0: `/no_think` handling; per-role resolvers. 2.8.0: breaking only for `implements SpeechRecognizer/Synthesizer`, which is not used here. |
| `flutter_gemma_litertlm` 1.6.4 → 1.8.6 → `flutter_edge_ai_litertlm` 1.23.1 | `EL/CHANGELOG.md` (1.7.0 … 1.23.1) | `flutter_gemma_litertlm` 1.8.6's own CHANGELOG has one line. The successor's CHANGELOG carries 1.7.0–1.8.6. | 1.7.0/1.7.1: LiteRT-LM 0.17, tool-call crash fix. 1.8.0: **16 KB page-size Play fix (#529, details [unverified])**; embeddings dependency dropped. 1.8.1: **"a chat stopped mid-reply answered every later message with nothing" (#325)**. 1.8.2: Mali GPU crash fix. 1.10.0: **Qualcomm NPU opt-in** (QNN no longer bundled). 1.12.0: sampling from the bundle. 1.14.0: **backends follow the file**; `LiteRtLmBundleException`; `backendFallback`. 1.15.0: stopped turns rewound in place. 1.18.0: a second `libLiteRtLm` in the app is refused. 1.19.0: **macOS 14 required**. 1.19.1: native library loads off the calling isolate. 1.20.0: **close mid-turn ends with `StateError`**; C API 1.0. 1.21.0: **runtime and hook move to `litertlm_dart`**; `user_defines` key renamed. 1.22.0: macOS needs no companions; `ToolChoice.none` takes effect. 1.23.0/1.23.1: `litertlm_dart` 0.20.1 → `^0.20.1+1`; media refused without an encoder. |
| `litertlm_dart` 0.19.1+1 → 0.20.2 | `LD/CHANGELOG.md` | 0.0.1-dev.1/0.1.x have no entries; they are not on the adapter's path. | 0.19.1+2: unset `maxNumTokens` defaults to the bundle or 4096 (the adapter always sets it). 0.20.0: **LLGuidance replaces Google's prebuilt constraint provider**; breaking `SpeculativeDecodingConfig`; a define under the old key fails the build; Windows Intel GPU prefill slower. 0.20.1: Intel NPU on **OpenVINO 2026.5.0 rc1**. 0.20.1+1: "0.20.x is one compatibility line". 0.20.2: LiteRT-LM 0.20.2; GPU caches rebuild once; CPU conversation switch no longer copies the KV cache. |
| Upstream LiteRT-LM v0.16 → v0.20.2 and LiteRT | Upstream release notes | **Not reviewed** (not fetched) **[unverified]** | Required before any native audit; the patch set too. |
| Transitive packages that move | `code_assets` 1.2.1 → 2.2.0, `objective_c` 9.5.0 → 9.6.4, `shared_preferences_foundation` 2.5.7 → 2.6.2 (local_only emulation) | **Not reviewed** | Required by the project skill before lockfiles change. |

## 7. Risks

### 7.1 Migrating

1. **Strict vision-free gate stays open.** See §4. The migration changes the
   binary inventory but not its multimodal nature. A reduced artifact needs a
   pinned `litertlm_dart` fork or path copy. That conflicts with the
   project skill's "never use … forks" rule unless the owner authorizes it, as
   `docs/build_specifications.md` anticipates.
2. **Platform floor changes.**
   - macOS 13.0 → 14.0 is required by the plugin shell.
   - Android `minSdk 30` is documented; the project uses 26.
   - The architecture matrix is unchanged: Android arm64; iOS arm64 device
     and simulator; macOS arm64; Linux x64/arm64; Windows x64.
3. **Version drift and churn.**
   - `flutter_edge_ai_litertlm` had 36 releases (prerelease included) between 2026-10-03 and
     2026-12-08.
   - `litertlm_dart` 0.20.2 was published the day before this check.
   - The adapter's caret range lets the native library change with no adapter
     release. The 1.23.1 README still names `native-v0.20.1-a`; resolution
     gives `native-v0.20.2`.
   - Breaking 0.21 and 1.24 prereleases exist.

   Pin `litertlm_dart` exactly.
4. **Behavioural changes to qualify on devices:**
   - sampling and seed defaults;
   - backend choice read from the bundle (new `LiteRtLmBundleException` load
     refusals);
   - `ContextLimitException` on `context_full`;
   - Qwen3 `/no_think` and thinking-channel handling;
   - `StateError` on close mid-turn;
   - GPU float32 activation for Gemma 4 above 2,048 tokens (GPU only);
   - always-printed notices;
   - "Another package's `libLiteRtLm` … is refused at load". This matches the
     single-owner rule, but must be checked against the audio plugin.
5. **Binary composition changes.**
   - Apple and Android lose companion libraries; the Apple `libLiteRtLm` now
     contains the Metal accelerator.
   - The Android default drops the QNN runtime.
   - Windows always ships an OpenVINO **release candidate**.
   - A new `NOTICES` file must be carried into app notices.
   - `gpu_artisan` must stay off.
6. **Supply chain is unchanged.** The same single maintainer builds the native
   archives and serves them from GitHub releases, with SHA-256 checks in the
   hook. `litertlm_dart` is a 0.x package in the critical path.
7. **Public API of `stt_tts`.** The `ModelType`/`PreferredBackend` identity
   changes for consumers. AGENTS.md keeps version 1.0.0, so the CHANGELOG
   must state the change.
8. **Licence.** MIT is unchanged: the LICENSE files are byte-identical across
   all five packages. LiteRT/LiteRT-LM are Apache-2.0. Third-party notices
   from `litertlm_dart` apply. Qualcomm QNN redistribution terms apply only if
   `qualcomm_npu` is enabled.

### 7.2 Alternative: stay on the pinned discontinued packages

This keeps `flutter_gemma` 1.8.3 / `flutter_gemma_litertlm` 1.6.4 /
`flutter_gemma_embeddings` 2.1.1 / ffigen 21. It needs no code change, and
the reviewed evidence stays valid. Risks:

- **No upstream fixes.** Examples: the #325 stop issue, the Mali crash, the
  16 KB page-size fix, the QNN opt-in, robust iOS end-after-cancel handling.
  Whether the legacy 1.6.4 stream terminates on iOS after `stopGeneration`
  was **[unverified]**. The adapter's drain-to-end cancellation depends on it.
- **Native archive availability** depends on GitHub's redirect from the
  renamed `flutter_gemma` repository. It worked on 2026-12-11 and is not
  guaranteed. Mitigation, which needs download authorization: mirror the
  seven `native-v0.16.0` archives into controlled storage and verify them
  against the 1.6.4 hook's SHA-256 map.
- **The `code_assets ^1` cap** holds ffigen at 21, `objective_c` at 9.5.0,
  `shared_preferences_foundation` at 2.5.7 and `native_toolchain_c` at
  0.19.3. It blocks any future dependency that requires `code_assets` 2.x.
  `flutter_edge_ai` 2.1.2 notes that "other native plugins now require" it.
- **Legacy host setup.** macOS needs a Podfile companion staging block that
  the example lacks. **[unverified]** whether CPU-only text generation needs it.
- **Android QNN runtime.** The legacy build registers the 10-library QNN
  runtime by default, which adds size and a licence review.
- **Unmaintained hook.** Future Flutter or hooks-runner changes may break it,
  with no upstream fix.

## 8. Proposed plan (after owner approval)

Work on `main` in small commits, per AGENTS.md. Do any exploratory spike in a
scratch copy outside the repository.

1. **Decide (§9) and record** the approvals in the CHANGELOG/validation docs.
2. **Dependencies.** In the core `pubspec.yaml`, replace both Gemma entries
   with the decided `flutter_edge_ai` constraint,
   `flutter_edge_ai_litertlm: "1.23.1"` and `litertlm_dart: "0.20.2"`. Keep
   `ffigen: ^21.0.0`. Update the example and the four profiles. Run
   `flutter pub get` in all nine roots. Review the lockfile diffs and every
   changed package's changelog. Never use `dependency_overrides`.
3. **Code.**
   - Update the imports in `lib/src/gemma_brain.dart`.
   - Use `FlutterEdgeAi`, `EdgeAiLogLevel` and `openChat(enableThinking: false)`.
   - Optionally use `install(activate: false)`.
   - Optionally map `ContextLimitException` and `LiteRtLmBundleException`.
   - Update the `lib/models_flutter.dart` re-export and the
     `lib/src/local_voice_brain.dart` comment.
   - Run `dart fix --dry-run` and
     `flutter analyze --fatal-infos --fatal-warnings`.
4. **Gates.**
   - `tool/project.py` regexes and forbidden list.
   - `tool/audit_native_artifacts.py` pins and exclusions.
   - `docs/native_audit.schema.json` (schema decision).
   - `tool/test_audit_native_artifacts.py`.
   - Run `python3 tool/project.py check` and the unit tests.
5. **Hosts.** Apply the decided macOS deployment target and Android minSdk:
   example, `tool/project.py configure_host_permissions`, templates, docs.
   Coordinate the Apple changes with the concurrent SwiftPM work.
6. **Native evidence (authorized download only).**
   - Fetch the seven `native-v0.20.2` archives and verify them against §4.
   - Produce the inventory, link maps and symbol lists.
   - Run the vision review and a `native-inputs` report from real evidence.
   - If the stock artifact fails, decide between a reviewed text-only rebuild
     from `litertlm_dart`'s own build scripts (pinned fork) and keeping the
     release blocked.
7. **Verification.** Run the project skill's full matrix:
   `tool/test_flutter_contracts.py` and the `dart test/*_harness.dart`
   commands; never a plain `flutter test` in inference graphs. Then run device
   qualification per target: load, generate, cancel/barge-in (iOS included),
   context limit, dispose acknowledgement, memory and latency against the
   legacy baseline.
8. **Docs.** Add a new dated section to `docs/gemma_notes.md` (or a successor
   notes file), and update PROJECT_VALIDATION, CHANGELOG Unreleased, README,
   BUILDING, build_specifications, CLOUD_DEPENDENCIES, PROJECT_PLAN, AGENTS.md
   and the project skill's protected-pins table.
9. **Follow-up, separate:** ffigen 21 → 23. Rewrite `tool/ffigen.dart` for the
   Visitor API, regenerate and review the bindings, and re-run the native FFI
   probe.

## 9. Open decisions for the owner

1. Authorize the migration, or keep the pinned discontinued stack (§7.2).
2. The new core constraint literal. The old requested literal was
   `flutter_gemma: ">=1.8.3"`. Options: exact `"2.8.0"`, or `">=2.8.0"`,
   which is effectively `<2.9.0` through the adapter.
3. Add a direct exact `litertlm_dart: "0.20.2"` pin to freeze the native
   bundle. This is recommended.
4. Raise the macOS minimum to 14.0, or drop macOS from the local-LLM matrix.
5. Raise Android `minSdk` to 30, or qualify API 26–29 explicitly.
6. Accept the OpenVINO 2026.5.0 rc1 Intel NPU stack in every Windows x64
   build, or exclude Windows from the local-LLM matrix.
7. The vision-free gate: authorize a pinned `litertlm_dart` fork with an
   audited text-only native build, or keep the 1.0.0 release blocked under
   the strict constraint.
8. The audit schema: edit schema 2's consts, or introduce schema 3.
9. The timing of the ffigen 23 upgrade (recommended: after the engine swap).
10. Whether to use `install(activate: false)` and `backendFallback: false`
    (the latter matters for the GPU profile only).
11. Authorization to download the native archives for evidence (§8 step 6).

## 10. Sources

pub.dev API (retrieved 2026-12-11):

- https://pub.dev/api/packages/flutter_edge_ai
- https://pub.dev/api/packages/flutter_edge_ai_litertlm
- https://pub.dev/api/packages/litertlm_dart
- https://pub.dev/api/packages/flutter_edge_ai_embeddings
- https://pub.dev/api/packages/flutter_edge_ai_mediapipe
- https://pub.dev/api/packages/flutter_edge_ai_onnx
- https://pub.dev/api/packages/flutter_gemma
- https://pub.dev/api/packages/flutter_gemma_litertlm
- https://pub.dev/api/packages/flutter_gemma_embeddings
- https://pub.dev/api/packages/ffigen
- https://pub.dev/api/packages/code_assets
- https://pub.dev/api/packages/native_toolchain_c
- https://pub.dev/api/packages/objective_c
- https://pub.dev/api/packages/shared_preferences_foundation
- `…/<name>/publisher` for each package above
- https://pub.dev/api/packages/flutter_edge_ai/score

GitHub (status checks only, 2026-12-11):

- https://api.github.com/repos/DenisovAV/flutter_gemma (answers "Moved Permanently")
- https://github.com/DenisovAV/flutter_gemma/releases/download/native-v0.16.0/litertlm-android_arm64.tar.gz
- https://github.com/DenisovAV/flutter_edge_ai/releases/download/native-v0.20.2/litertlm-android_arm64.tar.gz
- Repository: https://github.com/DenisovAV/flutter_edge_ai

Package sources (Pub cache, `~/.pub-cache/hosted/pub.dev/`):

- `flutter_edge_ai-2.8.0/`: `pubspec.yaml`, `CHANGELOG.md`, `README.md`,
  `lib/flutter_edge_ai.dart`, `lib/engine.dart`, `lib/fix_data.yaml`,
  `lib/src/api/flutter_edge_ai.dart`, `lib/src/api/inference_installation_builder.dart`,
  `lib/src/registry/runtime_config.dart`, `lib/src/interface.dart`, `lib/src/chat.dart`,
  `lib/src/handlers/file_source_handler.dart`,
  `lib/src/model_management/types/inference_model_spec.dart`,
  `hook/build.dart`, `android/build.gradle`, `android/src/main/AndroidManifest.xml`,
  `ios/flutter_edge_ai/Package.swift`, `macos/flutter_edge_ai/Package.swift`
- `flutter_edge_ai_litertlm-1.23.1/`: `pubspec.yaml`, `CHANGELOG.md`,
  `README.md`, `lib/flutter_edge_ai_litertlm.dart`, `lib/src/litert_lm_engine.dart`,
  `lib/src/litert_lm_engine_host.dart`, `lib/src/flutter_npu_platform.dart`,
  `lib/src/adapter/ffi_inference_model.dart`, `lib/src/adapter/turn_errors.dart`,
  `lib/src/litert_lm_load_errors.dart`, `lib/src/reported_engine_turn.dart`,
  `macos/flutter_edge_ai_litertlm/Package.swift`, `macos/flutter_edge_ai_litertlm.podspec`
- `litertlm_dart-0.20.2/`: `pubspec.yaml`, `CHANGELOG.md`, `README.md`,
  `NOTICES`, `hook/build.dart`, `lib/src/runtime/native_release.dart`,
  `lib/src/runtime/npu_stacks.dart`, `lib/src/hook/legacy_user_defines.dart`,
  `lib/src/api/engine.dart`, `lib/src/api/conversation.dart`,
  `lib/src/ffi/litert_lm_client.dart`, `native/litert_lm/build_android.sh`,
  `native/litert_lm/verify_tarball_manifest.sh`
- `flutter_gemma-1.8.3/`, `flutter_gemma-1.11.4/`, `flutter_gemma_litertlm-1.6.4/`,
  `flutter_gemma_litertlm-1.8.6/`: the corresponding legacy files cited in §3–§4
- `ffigen-23.0.0/CHANGELOG.md`

Repository files read: `lib/src/gemma_brain.dart`, `lib/models_flutter.dart`,
`lib/src/local_voice_brain.dart`, `lib/src/models/manifest.dart`, `pubspec.yaml`,
`example/pubspec.yaml`, `app_profiles/*/pubspec.yaml` and `pubspec.lock`,
`packages/*/pubspec.yaml`, `tool/project.py`, `tool/audit_native_artifacts.py`,
`tool/test_audit_native_artifacts.py`, `tool/ffigen.dart`,
`docs/native_audit.schema.json`, `docs/gemma_notes.md`,
`docs/build_specifications.md`, `docs/BUILDING.md`, `docs/CLOUD_DEPENDENCIES.md`,
`build_templates/README.md`, `.github/workflows/validate.yml`, `README.md`,
`AGENTS.md`, `.agents/skills/flutter-dependency-and-runtime-standards/SKILL.md`.

Resolution probes (a temporary directory outside the repository, `flutter pub get`
only; not kept): a core-like `pubspec.yaml`, an `ffigen ^21` variant, and
`combined` and `local_only` profile emulations.

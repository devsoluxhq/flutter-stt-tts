# LiteRT-LM integration evidence and release boundaries

Project: **stt-tts 1.0.0**. Evidence checked on **2026-09-17** against the
published package archives, rather than assuming that the changing `latest`
API-documentation pages all describe the same version.

## Dependency baseline

| Item | Verified value |
| --- | --- |
| `flutter_gemma` | `1.8.3` |
| `flutter_gemma_litertlm` | `1.6.4` |
| Minimum Dart, both packages | `>=3.12.0 <4.0.0` |
| Minimum Flutter, both packages | `>=3.44.0` |
| Build-hook dependency, both packages | `hooks: ^2.0.0` |
| Native code-assets dependency, both packages | `code_assets: ^1.2.0` |
| Engine package's core dependency | `flutter_gemma: ^1.7.3` |
| Engine package's embedding dependency | `flutter_gemma_embeddings: ^2.0.0` |
| Native bundle selected by engine build hook | `0.16.0` |

The embedding package is a transitive dependency in this engine version. It
provides a runtime-independent embedding pipeline; omitting embedding backend
registration avoids initializing it. Do not claim that pubspec contains no
embedding dependency transitively.

The requested literal `flutter_gemma: ">=1.8.3"` intersects with the pinned
engine's `^1.7.3` constraint, giving `>=1.8.3 <2.0.0`. The
example application's resolved lockfile and the native artifact manifest must
pin the audited release pair for reproducible release builds. Upgrade validation
must include the engine-provider API seam described below.

Primary sources:

- [flutter_gemma 1.8.3 metadata](https://pub.dev/api/packages/flutter_gemma/versions/1.8.3)
- [flutter_gemma_litertlm 1.6.4 metadata](https://pub.dev/api/packages/flutter_gemma_litertlm/versions/1.6.4)
- [flutter_gemma 1.8.3 package archive](https://pub.dev/api/archives/flutter_gemma-1.8.3.tar.gz)
- [flutter_gemma_litertlm 1.6.4 package archive](https://pub.dev/api/archives/flutter_gemma_litertlm-1.6.4.tar.gz)

Archive SHA-256 identities:

```text
flutter_gemma-1.8.3.tar.gz
35708ea9005504433db7eb0a81ed899691fea988a2b07f626cd30b0ef0bd481e

flutter_gemma_litertlm-1.6.4.tar.gz
4b119e3518b488dabaa8b0ab7bbd8a08121d35dbd8495ff5b3af60b792f8a34b
```

## Correct initialization and model identity

The exported engine class is **`LiteRtLmEngine`**. The requested name
`LiteRtEngine` is not the public symbol in the verified package. The adapter
uses the actual symbol directly:

```dart
await FlutterGemma.initialize(
  inferenceEngines: const [LiteRtLmEngine()],
);
```

Model installation explicitly supplies `ModelFileType.litertlm`. Routing is
based on this enum, not on the filename suffix. `fromFile(path).install()`
registers an existing local file without copying it; provision that file into
app-owned persistent storage and verify its checksum before opening the brain.
No model download is attempted by `GemmaBrain.open`.

`ModelType.qwen3` matches the default Qwen3 text model. A Gemma 4 deployment must
use `ModelType.gemma4` and a separately validated compatible artifact. A model
family name is not proof that a particular quantization, backend, context size,
or converted file is supported.

Primary sources:

- [Engine package usage](https://pub.dev/packages/flutter_gemma_litertlm/versions/1.6.4)
- [Core model format and installation documentation](https://pub.dev/packages/flutter_gemma/versions/1.8.3)
- [Model installation source](https://github.com/DenisovAV/flutter_gemma/blob/main/packages/flutter_gemma/lib/core/api/inference_installation_builder.dart)

## Owned worker and public provider seam

The root isolate calls `FlutterGemma.initialize` and the installation builder.
Those operations register engines, persist model metadata, and use Flutter
plugins. They do not perform model inference.

The root sends an `InferenceModelSpec`, immutable adapter configuration and a
`RootIsolateToken` to a persistent worker. It never sends an `InferenceModel`, a
session or a native pointer. The worker initializes
`BackgroundIsolateBinaryMessenger` and the Dart plugin registrant so the
engine's `path_provider` request can reach its host implementation.

Inside the worker, the exported provider's `createModel(spec, RuntimeConfig)`
creates the native model. `RuntimeConfig` is a public provider contract imported
from `package:flutter_gemma/core/registry/runtime_config.dart`; it is not
re-exported by the main barrel. This deliberate version-sensitive seam avoids
moving the root isolate's model-manager singleton into a worker. The adapter
owns the resulting model and closes it itself.

This separation is justified by the inspected 1.6.4 implementation:

- Engine creation and conversation creation already use `Isolate.run`.
- Streaming generation invokes the asynchronous native API and uses
  `NativeCallable.listener` to receive responses from native background threads.
- `session.sizeInTokens` ultimately performs a synchronous FFI token-count call
  on its calling isolate. A `Future` return type does not make that operation
  execute elsewhere.
- Conversation and model destruction may synchronously wait for native work.

The additional persistent worker therefore keeps token counting and destruction
off the UI thread as well as generation and response filtering. Platform-device
tests must still validate this provider/background-messenger combination; this
deliverable has not been run on a Flutter SDK or native device.

Primary sources:

- [Provider implementation](https://github.com/DenisovAV/flutter_gemma/blob/main/packages/flutter_gemma_litertlm/lib/src/litert_lm_engine.dart)
- [Provider runtime configuration](https://github.com/DenisovAV/flutter_gemma/blob/main/packages/flutter_gemma/lib/core/registry/runtime_config.dart)
- [FFI model and session implementation](https://github.com/DenisovAV/flutter_gemma/blob/main/packages/flutter_gemma_litertlm/lib/src/ffi/ffi_inference_model.dart)
- [FFI client, native callbacks and lifecycle](https://github.com/DenisovAV/flutter_gemma/blob/main/packages/flutter_gemma_litertlm/lib/src/ffi/litert_lm_client.dart)

## Generation, cancellation and bounds

`GemmaBrain.generate` creates one fresh chat per prompt. It calls
`addQueryChunk(Message.text(text: prompt, isUser: true))` and converts only
`TextResponse.token` from `generateChatResponseAsync()` into `Stream<String>`.
Tools, images, audio and thinking are disabled. Using the chat layer also
retains the upstream Qwen thinking-tag filter: the upstream source explicitly
reports that disabling thinking at runtime alone is not reliable for every
bundle. This is a response-formatting control, not a guarantee of factual model
behavior.

The default configuration uses CPU, a 2,048-token context, a 256-token reply
budget, and separate 16-KiB prompt-byte and 16,384-code-unit response limits.
Backends may fall back during initialization; expose the actual backend and
actual context size instead of assuming the requested backend was selected.
The response code-unit limit consumes up to roughly 32 KiB for UTF-16 character
storage before container and object overhead; it is not a total process RAM
limit.

The native session receives `maxOutputTokens`; model `maxTokens` is the context
window. The worker checks the prompt and system instruction using the native
token-count interface, reserves 128 tokens for template overhead, and rejects an
oversized request. This check is model-dependent: the upstream token-count
method has an estimation fallback when native tokenization is unavailable.
The model qualification suite must verify the tokenizer, chat-template reserve
and context boundaries for each approved artifact. Byte limits and reply caps
remain useful independent safeguards.

Pausing a Dart stream subscription does not pause native decoding. This
adapter bounds the total generated text and lets the pipeline bound its
sentence/audio queues. `cancel()` suppresses further text immediately, requests
native cancellation, drains the response to its terminal event and closes the
chat. `dispose()` first drains the turn, then closes the native model and waits
for worker exit. Never kill an isolate to simulate successful native cleanup.

No shutdown timeout may free a live native model. If upstream native work
hangs, safe shutdown can remain pending; the application should report that
state and avoid starting another model. A native crash or abort cannot be
converted into a Dart exception by this adapter.

Primary sources:

- [InferenceModel methods](https://pub.dev/documentation/flutter_gemma/latest/flutter_gemma_interface/InferenceModel-class.html)
- [InferenceModelSession cancellation contract](https://pub.dev/documentation/flutter_gemma/latest/flutter_gemma_interface/InferenceModelSession-class.html)
- [Chat response filtering](https://github.com/DenisovAV/flutter_gemma/blob/main/packages/flutter_gemma/lib/core/chat.dart)

## Text-only initialization versus compiled native contents

The adapter sets `supportImage: false` and `supportAudio: false` for model and
chat initialization. It registers no MediaPipe, image-generation, speech,
embedding or RAG backend. Audio inference remains exclusively in the separate
direct sherpa C-API bridge.

**These runtime settings do not remove compiled vision code from an existing
shared library.** The stock engine build hook selects the shared multimodal
LiteRT-LM bundle. Its package version has no verified text-only build option.
No Diffusers/image-generation library is referenced by that inspected hook, but
absence from this hook is not proof that every native object in a downloaded
bundle is vision-free.

The strict requirement to contain no compiled vision code remains a release
gate: build and audit a compatible text-only upstream LiteRT-LM artifact, keep
its callback ABI and exported symbols compatible with the engine package, and
integrate it through a pinned engine-package fork/build hook. Record source
revisions, compiler flags, dependency inventories, artifact checksums and native
link maps. Do not invent unsupported LiteRT CMake flags or delete arbitrary
runtime dependencies from a stock bundle.

The engine package is the sole owner of LiteRT-LM Native Assets. The sherpa
plugin's CMake/Podspec must not bundle or link a second LiteRT-LM copy. Removing
separately linked libraries does not shrink a prebuilt shared object. Measure
release application sizes against a controlled baseline; no 35–50 MB saving is
established by this specification.

Primary source:

- [Engine build hook](https://github.com/DenisovAV/flutter_gemma/blob/main/packages/flutter_gemma_litertlm/hook/build.dart)

## Native architecture qualification matrix

| Platform | Published LiteRT-LM ABI |
| --- | --- |
| Android | `arm64-v8a` |
| iOS device | `arm64` |
| iOS simulator | `arm64`; CPU for simulator validation |
| macOS | `arm64` |
| Linux | `x86_64`, `arm64` |
| Windows | `x86_64` |

Core documentation's broader Flutter platform badge must not be interpreted as
support for Android x86_64/armeabi-v7a, Intel macOS/iOS simulators, or Windows
arm64 on this engine. The audio plugin can support more architectures, but the
combined product supports the intersection. Web is excluded from stt-tts 1.0.0
because this project uses native sherpa FFI and local file paths.

Primary source:

- [Versioned platform and architecture matrix](https://pub.dev/packages/flutter_gemma/versions/1.8.3#platform--architecture-support)

## Validation status

The adapter was checked against the exact package source APIs and reviewed for
ownership, turn serialization, cancellation and size limits. Neither `dart`
nor `flutter` is installed in the authoring environment, so analysis,
compilation, plugin registration, native loading and device inference have not
been executed. Treat this as implementation scaffolding with explicit release
criteria, not a production-certified binary.

## Review revision 3 lifetime corrections

GemmaBrain.isReady now reflects actual worker health, pending cancellation and
shutdown. A session-cleanup failure travels over the owner-failure channel even
if the turn was cancelled. The facade maps these failures to sanitized brain
categories and cannot retain a stale readiness boolean.

The outer worker owns the single model.close call. Explicit shutdown is still
requested when an earlier protocol/worker failure was recorded, and disposal
acknowledgement follows drained session work and model cleanup. isFullyDisposed
requires that acknowledgement and the worker exit; a timeout is not proof of
resource release. Concurrent cancellation shares one operation, and generation
reuse remains fenced until cancellation acknowledgement.

These corrections were checked against the pinned package source. Router
behavior has executable pure-Dart regression coverage, while the Gemma worker
itself still requires a full Flutter build and real native model execution.

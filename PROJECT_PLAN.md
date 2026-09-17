# stt-tts 1.0.0 — hybrid Flutter voice architecture and implementation plan

Prepared 17 September 2026. Product/repository name: **stt-tts**. Dart package identifier: **stt_tts**. Target version: **1.0.0**. Review revision 3 corrects worker lifetime, cancellation, response validation, analyzer isolation and native packaging issues found in a second source audit. Package version and requested engine pins remain unchanged. The issue-by-issue record is [REVIEW_FINDINGS.md](docs/REVIEW_FINDINGS.md).

## Delivery decision and status

Build an offline-capable core with direct sherpa-onnx v1.13.8 C API audio bindings, a permanently loaded LiteRT-LM text model during an active feature session, and separately installed cloud adapter packages. The same coordinator accepts either a local-only configuration or an explicitly selected cloud provider with local fallback. It preserves the microphone/playback session across provider changes.

Use a narrow C++17 C ABI for ASR/TTS, persistent Dart workers for native model ownership, and pure Dart contracts for routing and orchestration. Add Rust only inside the optional OpenAI adapter because the specifically requested async_openai client is a Rust crate. Do not add a Rust bridge to the core solely to forward audio calls that Dart FFI already supports.

The active project implements the core workers, typed lifecycle and error paths, direct native mappings, model provisioning, five native device-audio adapters, platform build integration, a Flutter example, and behavior tests. The current implementation is mapped in [README.md](README.md) and its executed checks are recorded in [PROJECT_VALIDATION.md](docs/PROJECT_VALIDATION.md). **It is not yet a certified production binary distribution.** Real model artifacts, reviewed native runtime bundles, target device validation, signed platform builds and the release evidence below remain qualification inputs/work. No device latency, universal leak-freedom or binary saving is claimed.

## Corrections that determine the implementation

| Blueprint requirement | Correct implementation | Consequence |
| --- | --- | --- |
| Default offline engine | `LiteRtLmEngine()` from flutter_gemma_litertlm 1.6.4 | `LiteRtEngine()` is not the baseline API. |
| .litertlm model selection | Explicit `ModelFileType.litertlm` and validated absolute file paths | Do not infer the engine from an extension or pass Flutter asset keys to native code. |
| Optional async_openai | Separate `stt_tts_openai` package with the Rust `async-openai` crate, imported in Rust as `async_openai` | No fictitious Dart dependency named async_openai. |
| Optional firebase_vertexai | Separate legacy compatibility adapter pinned to 2.2.0 | Package is discontinued; recommend migration to firebase_ai in a separate dependency profile. |
| Compile without cloud packages | Independent pubspecs and composition roots; inject a `CloudBrain` through core contracts | `--dart-define` alone cannot make a missing import resolve or remove a native plugin. |
| Validate cloud credentials | Per-turn structural readiness check, followed by authoritative provider authentication | A regex or locally decoded JWT does not prove the credential is accepted. |
| Fallback within 150 ms | Warm-worker dispatch objective measured from an observed failure | Network failure detection, local prefill and first audible output are different measurements. |
| Transparent fallback after partial output | Replace the unfinished answer; invalidate its epoch; discard pending audio; keep the device session open | Already played speech cannot be retracted. Emit an explicit response reset for the UI. |
| Native cleanup on fallback | Release obsolete per-request resources after owners drain; retain reusable audio handles and local weights | Destroying models on every switch defeats the warm-fallback requirement and risks use-after-free. |
| No vision/Diffusers | Audited input and final-app artifact closure, with a source-built engine artifact where necessary | Text-only runtime flags and dead stripping cannot prove absence from a stock prebuilt. |

Primary baselines: [flutter_gemma 1.8.3](https://pub.dev/packages/flutter_gemma/versions/1.8.3), [LiteRT engine 1.6.4](https://pub.dev/packages/flutter_gemma_litertlm/versions/1.6.4), [async-openai crate](https://crates.io/crates/async-openai), [firebase_vertexai](https://pub.dev/packages/firebase_vertexai), and [Firebase migration guidance](https://firebase.google.com/docs/ai-logic/migrate-to-latest-sdk).

## Exact core pubspec and optional dependency framework

Project implementation correction: actual Flutter dependency resolution found
that ffigen 22 requires code_assets 2.x, while the mandated engine 1.6.4 requires
code_assets 1.x. The project uses ffigen 21 for compatible development tooling;
the requested Gemma runtime constraints remain unchanged. Model provisioning
adds crypto for streaming SHA-256. Current implementation and execution evidence
are recorded in docs/PROJECT_VALIDATION.md.

The core pubspec contains both requested Gemma constraints and no cloud SDK import or dependency:

```yaml
name: stt_tts
description: Offline speech and local reasoning with optional cloud brain adapters.
version: 1.0.0
publish_to: none

environment:
  sdk: ">=3.12.0 <4.0.0"
  flutter: ">=3.44.0"

dependencies:
  flutter:
    sdk: flutter
  flutter_gemma: ">=1.8.3"
  flutter_gemma_litertlm: "1.6.4"
  ffi: ^2.2.0
  characters: ^1.4.1
  path: ^1.9.1
  crypto: ^3.0.7

dev_dependencies:
  flutter_test:
    sdk: flutter
  flutter_lints: ^6.0.0
  ffigen: ^21.0.0

flutter:
  plugin:
    platforms:
      android:
        ffiPlugin: true
      ios:
        ffiPlugin: true
      macos:
        ffiPlugin: true
      linux:
        ffiPlugin: true
      windows:
        ffiPlugin: true
```

The literal `flutter_gemma: ">=1.8.3"` is retained as requested. With engine 1.6.4 pinned, its `flutter_gemma: ^1.7.3` constraint makes the effective compatible range `>=1.8.3 <2.0.0`; the current graph does not admit arbitrary future major versions. The inspected and application-fixture baseline remains exactly 1.8.3. Consumer lockfiles and compatibility checks are still required for allowed 1.x updates and for any change to the engine pin. `publish_to: none` protects this implementation reference until native artifacts, supported-platform evidence and package metadata are ready.

Dart pub has no optional-dependency field and no supported package-existence conditional import. Conditional imports select platform library availability; they are not dependency discovery. Keep adapter packages outside the core resolved graph and outside an all-inclusive pub workspace. Analyze and resolve each selected app profile separately. Every adapter and app profile carries its own analysis_options.yaml; otherwise the root exclusions can suppress analysis of a nested package even when invoked from that package. A controlled analyzer probe reproduced that false-green result with an intentional type error. [Dart conditional imports](https://dart.dev/tools/pub/create-packages), [pub dependency resolution](https://dart.dev/tools/pub/dependencies)

| Build profile | App dependencies in addition to Flutter | Native/cloud payload |
| --- | --- | --- |
| local_only | stt_tts | sherpa + one ORT + LiteRT-LM; no OpenAI or Firebase adapter |
| openai | stt_tts, stt_tts_openai | Adds the optional Rust OpenAI bridge and its transport/TLS closure |
| firebase_vertexai | stt_tts, stt_tts_firebase_vertexai | Adds the legacy Firebase SDK dependency closure on supported targets |
| combined | All three packages | Host selects one cloud adapter per coordinator; one local fallback, no provider cascade |

Concrete independent manifests are in `app_profiles/`. Each app resolves its own lockfile; supplied application fixtures pin flutter_gemma 1.8.3 while the core preserves its requested lower-bound constraint. The combined factory accepts a typed OpenAiSelection, FirebaseSelection, or null, so local/OpenAI execution never requires constructing Firebase SDK objects. Package inclusion is a build decision; runtime `allowCloud` and `preferCloud` are routing decisions after that build. Flags can control the latter, but the core never imports a package merely because a flag might be true.

The OpenAI adapter's `native/Cargo.toml` declares the crate with `optional = true`, default features disabled, and only the `rustls`, `chat-completion` and `middleware` features. The middleware hook installs a bare executor without automatic retries. The included, provenance-checked 0.42.0 source patch replaces the SDK's unbounded native streaming producer with a pull-owned response and bounded parser input; it also bounds/redacts error bodies. The reviewed Rust SDK now passes locked compilation, 15 loopback HTTP/SSE tests and a Linux x86_64 release build. Other target builds, real-provider behavior and final-app artifact qualification remain release gates. The `openai` Cargo feature activates it. Use the retained adapter Cargo.lock and Rust 1.98.1 toolchain pin, and build its native library with `--locked --features openai`; omit the entire adapter package/library from the local profile. The adapter has no image/audio generation endpoint or image input API. An enum representing unused upstream API shapes is not an image-processing runtime, but its compiled dependency closure is still audited.

The Firebase compatibility package pins firebase_vertexai 2.2.0 and its compatible firebase_ai 3.x transitive API. Do not add firebase_ai 4.x alongside that legacy pin: the major constraints conflict. A modern adapter should be a separately versioned migration target with its own lockfile and tests. Firebase API availability also restricts its platform profile; core STT/TTS/local LLM remain usable without Firebase on desktop targets.

## Platform scope and packaging architecture

Start with push-to-talk and half-duplex voice. OS capture decodes bytes, mixes channels, resamples to 16 kHz and supplies a completed utterance. Full-duplex echo cancellation, speculative speech and cloud provider chaining are outside the 1.0.0 critical path.

| Target | Candidate full-pipeline ABI | Core/OpenAI plan | Firebase legacy profile |
| --- | --- | --- | --- |
| Android | arm64-v8a | Physical device certification; runtime floor API 26, compileSdk at least 36 | Candidate supported |
| iOS | arm64 device, arm64 simulator | Product baseline iOS 16; simulator for functionality, device for timing | Candidate supported |
| macOS | arm64 | Apple Silicon, macOS 13 product baseline | Candidate supported |
| Linux | x86_64, arm64 | Independent artifact, glibc baseline and Rust TLS testing | Excluded |
| Windows | x86_64 | MSVC runtime and dependent DLL closure | Excluded |
| Web | Excluded from this package | Requested native audio owner contract is not a web implementation | SDK web support does not extend this core |

These are candidate release targets, not a claim that every platform build has run. Android runtime API level and compileSdk are separate settings: the inspected flutter_gemma Android build uses compileSdk 36. The host must inspect its final merged manifest; offline inference does not prove that transitive packages request no network permission. Do not advertise additional ABIs until the exact engine and audio artifacts pass. Inspect the [upstream desktop support matrix](https://github.com/DenisovAV/flutter_gemma/blob/main/DESKTOP_SUPPORT.md) and pinned native asset manifest during Phase 0.

The standard native FFI integration is active in the platform folders and uses the supplied dynamic-library loader. Flutter recommends build hooks for new pure FFI packages; a dormant migration template is retained. Activating it also requires code-asset bindings and must replace, rather than duplicate, the current copy/link steps. Device audio is implemented in the separate `stt_tts_audio_device` package; its platform implementations can become federated packages if independent maintenance justifies that boundary. [Flutter native bindings](https://docs.flutter.dev/platform-integration/bind-native-code)

```mermaid
flowchart TD
  Capture["OS microphone and resampler"] --> ASR["ASR owner worker"]
  ASR --> Turn["Voice turn coordinator"]
  Turn --> Router["Brain router"]
  Router --> Local["Warm Gemma owner worker"]
  Router --> Cloud["Optional cloud adapter"]
  Cloud -. "Observed availability failure" .-> Local
  Local --> Text["Epoch-checked sentence queue"]
  Cloud --> Text
  Text --> TTS["TTS owner worker"]
  TTS --> PCM["Bounded PCM queue"]
  PCM --> Playback["OS playback callback"]
  Turn -. "Flush or cancel" .-> Playback
```

The audio callback performs bounded buffer operations only. It does not allocate, infer, log, wait for Dart, or acquire a contended lock. ASR, TTS and Gemma model pointers never cross owner-isolate boundaries. The OpenAI adapter has a persistent Dart FFI worker and asynchronous Rust tasks. Firebase SDK futures/streams perform asynchronous transport and platform work; root-isolate orchestration performs only bounded text/state operations. Moving a Firebase SDK arbitrarily into an isolate can violate its plugin assumptions and is not required to keep inference off the UI thread.

## Public surface, lifecycle and initialization

The requested file `lib/src/local_voice_brain.dart` implements the facade and worker adapters. `lib/stt_tts.dart` is the package entry point; `lib/local_voice_brain.dart` preserves the earlier import path. The testable `VoiceTurnCoordinator`, speech/playback contracts, sentence segmenter and `BrainRouter` are separate modules. Optional packages import only the public `brain.dart` contract.

Required standalone methods are `Future<String> transcribe(Float32List pcmData)`, `Future<Float32List> synthesize(String text)` and a text-delta `Stream<String>`. The voice turn emits typed transcript, route, text, replacement, audio and completion events. PCM sample rate is explicit metadata; it cannot be inferred from a Float32List. Empty recognized silence produces no brain request.

| State | Allowed transition | Required behavior |
| --- | --- | --- |
| initializing | ready, failed, disposing | Validate config and files, establish owners, finish local model load |
| ready | running, disposing | Reserve one turn before awaiting anything |
| running | ready, cancelling, failed, disposing | Keep response epoch and all queue limits active |
| cancelling | ready, failed, disposing | Suppress output immediately; drain owners before reuse |
| failed | disposing | Terminal inference or cleanup error; dispose and create a fresh instance |
| disposing | disposed | Reject new work, stop output, drain and close all owned resources |
| disposed | disposed | Terminal and idempotent; all execution rejected; successful cleanup is separately acknowledged |

Provider refusals, unsupported response semantics and invalid prompts end the affected turn without a local retry and return to ready after acknowledged cleanup. They do not reload healthy models. Inference, device and cleanup failures enter failed; disposal is the recovery boundary. Cancellation suppresses obsolete output but must still record a failing ASR/TTS/model/playback owner while it drains. Such a cancellation reports failure and cannot return a broken owner to ready.

Initialization sequence:

1. Validate finite settings, absolute paths, file sizes and selected model family; resolve the host audio adapter and native library identity.
2. Start ASR and TTS persistent owners and load their models. If acquisition fails, unwind all successfully acquired owners.
3. Register the exact LiteRT engine and install/select the verified local model specification on the Flutter root isolate.
4. Load the native inference model in the Gemma owner isolate, acknowledge its actual backend/context, and retain it. Readiness means loaded and reusable; a model-profile warmup probe is required before certifying timing.
5. Construct the local text adapter and router. Attach a supplied cloud adapter only when explicitly opted in. Cloud credentials may be unavailable without failing offline initialization.
6. Enter ready only with working local/audio owners. If local initialization fails, report failed; do not silently enter a cloud-only state.

A cleanup timeout does not prove native resources have been freed. The terminal state forbids reuse, while `cleanupComplete`, router `isFullyDisposed`, `hasPendingCleanup` and `lastCleanupFailure` report acknowledgment separately. Successful disposal resolves only with cleanup evidence; a thrown cleanup error requires handling while unfinished owners retain their resources safely.

Gemma readiness is derived from the actual worker state and becomes false on protocol, exit or session-cleanup failure. A new generation cannot start between the generation-done event and a pending cancellation acknowledgement. Shutdown still sends the dispose command after an earlier worker error; the outer worker owns the single model.close call and sends a successful disposal acknowledgement only after cleanup.

The exact registration and installation sequence used by the Gemma adapter is:

```dart
await FlutterGemma.initialize(
  inferenceEngines: [LiteRtLmEngine()],
);
final installation = await FlutterGemma.installModel(
  modelType: config.modelType,
  fileType: ModelFileType.litertlm,
).fromFile(config.modelPath).install();
```

The worker receives `installation.spec`, immutable configuration and paths. It constructs the model using the exported engine-provider interface with `RuntimeConfig(supportImage: false, supportAudio: false, maxConcurrentSessions: 1)`. The public RuntimeConfig import is a version-sensitive seam that must be tested against the pinned source. No model weights are copied through Dart messages. Source details are in `lib/src/gemma_brain.dart` and `docs/gemma_notes.md`.

## Credential gateway and local fallback

The router checks an adapter's readiness at each requested cloud turn. Adapters retrieve a fresh snapshot from the application's credential provider. The readiness ticket applies only to that turn; changing or clearing credentials cannot leave a permanent approved flag behind. This is structural preflight, not proof of remote authorization. The legacy Firebase SDK rereads tokens while constructing request headers, so immutable binding to the preflight snapshot is a separate transport qualification requirement. Requests proceed only when structural checks pass. Provider authentication failures during the real request remain authoritative.

OpenAI keys are opaque credentials. Reject absent, empty, oversized, control-character or whitespace-containing input; do not require one historical prefix or pretend a length check authenticates the user. The reference client accepts runtime credentials and a fixed HTTPS service endpoint. Application-owned permanent keys belong on an authenticated backend; an explicit bring-your-own-key desktop/mobile feature needs secure runtime storage. Do not put secrets into Dart source, assets, logs or `--dart-define`. [OpenAI authentication guidance](https://developers.openai.com/api/reference/overview)

A Firebase API key identifies the project; it is not the user's bearer token. Validate the initialized app/project configuration and obtain SDK-managed Auth ID/App Check credentials from the same app objects used by generation. For the supplied protected-cloud profile, absent user auth or App Check makes cloud unavailable and uses local. Validate bounded token structure, timestamp plausibility, expiry, expected issuer/audience and claim types; server verification still decides authenticity. Never embed a service-account private key. Do not manually substitute an ID token as the Firebase API key. [Firebase API key semantics](https://firebase.google.com/docs/projects/api-keys)

The legacy adapter requests text explicitly and checks prompt/candidate blocked flags, finish reasons and part types before concatenating response text. Known blocks become contentRefused; newer or unrecognized parser/finish semantics become unsupportedResponse, which cannot fall back locally. Tool and media response parts are rejected. Structural token preflight does not replace these output checks. Its request object also verifies Firebase app/auth/App Check binding rather than accidentally reusing an incompatible cached SDK instance.

| Failure or route condition | Local fallback? | Action |
| --- | --- | --- |
| No adapter; cloud not enabled; local preferred | Normal local route | No credential lookup or cloud request |
| Missing/malformed credentials or failed bounded credential retrieval | Yes | Emit switch reason; dispatch loaded local worker |
| 401/403 credential/permission rejection | Yes | Suppress the cloud request, mark source obsolete, dispatch local |
| Network error, first-token/idle/turn timeout, unavailable service, rate limit | Yes | One local fallback; no automatic cloud retry loop |
| Known empty/whitespace-only reply or safely classified configuration failure | Yes | Fail that cloud attempt and use local once |
| Unknown parser, response-part or finish-reason semantics | No | Report unsupportedResponse without replaying the prompt locally |
| Content refusal or policy block | No | End the turn with a refusal category |
| User cancellation, disposal, too-slow consumer or resource overflow | No | Cancel/drain the turn with its typed reason |
| Unknown unclassified SDK exception | No automatic retry | Sanitize to internal error until explicitly classified |
| Local worker/model failure | No further route | Fail the turn and release through controlled disposal |

`BrainFailureCode.permitsLocalFallback` is the authoritative allowlist. Fallback runs once with the original recognized prompt and the same text/speech policy. It does not ask a local model to continue a possibly contradictory fragment, re-transcribe audio, re-open the device, or silently chain through another cloud service.

### Timing and deadlines

The requested objective is **p95 observed cloud failure → invocation of the already loaded local worker below 150 ms** on the certified device/profile. Report individual samples, p50/p95 and outliers; this is an SLO, not a hard real-time guarantee. `BrainRouteStarted.fallbackDispatchLatency` uses a monotonic Stopwatch. A fake-worker test proves that old cleanup does not delay dispatch; only real device trials establish the SLO.

A loss of connectivity cannot always be detected immediately. Configure separate credential, first-token, idle-token and total-cloud-turn deadlines. Initial router defaults are 750 ms credential readiness, 3 s first token, 2 s inactivity, 30 s total turn, and 2 s bounded cleanup; provider credential adapters may use a tighter readiness budget. These values are product tuning settings. Long token refresh can deliberately result in local execution for that turn.

The dispatch clock starts when a rejection/error or deadline expiration is observed. It does not include the earlier undetectable outage, DNS/TLS setup, the timeout interval, model cold loading, local prefill, sentence formation, residual old synthesis, or playback device latency. Track those separately. Do not claim a try/catch guarantees first local speech in 150 ms.

### Replacement after partial cloud output

On fallback the coordinator synchronously invalidates the old answer epoch, clears pending text/sentence/PCM work, and asks playback to flush while retaining its audio device session. It emits the answer-reset/fallback event so displayed text follows the same replacement policy. The router then dispatches local generation without awaiting cloud cancellation, old TTS synthesis or the device flush.

Old cloud events and already-running TTS results are rejected by epoch. Old native calls keep their input/result ownership until they return; their results are released normally. Local text can accumulate within bounded limits while the single TTS owner drains. Local audio reaches playback only after the flush acknowledgement, preventing a delayed old stop from silencing a new response. Already audible speech remains heard, so the host should expose that an answer restarted. This policy makes continuity and latency tradeoffs explicit.

Cloud cleanup runs independently. A provider whose underlying request has not terminated is quarantined from reuse; an SDK cleanup failure also prevents subsequent cloud reuse. The Firebase readiness ticket uses monotonic time and auth-state changes invalidate output. A coordinator awaits the replacement playback flush even when the replacement yields no speakable audio, and late old-pipeline errors cannot cancel a later turn. Subsequent turns remain local until pending cleanup settles successfully. The legacy Firebase API does not expose a reliable abort handle for every in-flight request, especially before stream headers. Cancelling the Dart subscription and suppressing stale results is implemented, but universal immediate network/socket cleanup requires an audited SDK change or a transport-owning adapter. This is a release limitation, not a guarantee supplied by a timeout wrapper.

## Native audio bridge specification


Pin sherpa-onnx **v1.13.8** for the initial ABI baseline, record its immutable commit and source archive hash in the build manifest, and compile against that exact header. The C API contains nested configuration structs that evolve; never reproduce an old complete struct layout from memory. The narrow project ABI includes a version field and struct size for validation. [Pinned C API header](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/sherpa-onnx/c-api/c-api.h)

The C++ shim constructs zero-initialized full upstream configs and fills only supported audio fields. Export a small C surface using explicit symbol visibility and the C calling convention. Opaque project handles own actual `SherpaOnnxOfflineRecognizer`, `SherpaOnnxOfflineTts`, and result objects. Matching create/destroy functions always belong to the same allocator and DLL. No C++ exception may cross the C ABI.

ASR initialization chooses one compatible model family. Whisper needs its exported encoder, decoder and tokens plus language/task configuration. Offline Zipformer transducer needs encoder, decoder, joiner and tokens. Offline Zipformer CTC is a distinct configuration, not a transducer with an empty joiner. Streaming Zipformer models require the separate online recognizer API and are not silently accepted by the offline method.

For every utterance, create an offline stream, accept 16 kHz waveform, decode, obtain the result, validate and bound its UTF-8 text to STT_TTS_MAX_TRANSCRIPT_BYTES (1 MiB) before allocating the owned project result, then destroy the result and stream. Keep the recognizer resident. Reject a zero-length sample array. If valid captured silence produces an empty transcript, skip the brain. Bound utterance length to 30 seconds initially; expose explicit maximum duration errors rather than queuing unlimited audio.

TTS initialization maps the model, tokens, phonemizer data directory, optional lexicon and normalization rules to the VITS config. Many Piper models require matching espeak-ng data. If a lexicon is supplied, it must exist even when a valid espeak data directory is also supplied. Validate speaker id against the actual voice and validate speed as a finite supported value. Retain the upstream generated audio until the consumer has copied or consumed it. Reject NaN/Infinity output samples and release that failed generated result through RAII. Destroy each result exactly once. The model's reported output sample rate controls playback; it can be 22.05 kHz, 24 kHz, or another rate and is not assumed to equal STT input.

Each native entry point reports an explicit status and a bounded error message. Classify configuration, missing file, model initialization, invalid audio, synthesis, allocation and internal failures. Paths and inputs have length limits. Reject embedded NULs, negative lengths, invalid UTF-8 at a strict API boundary, NaN/Inf PCM and integer-overflowing byte counts before unsafe use. Error logs should redact private paths and omit speech content by default.

The supplied RAII bridge protects its own successfully acquired resources. Inspection of the pinned upstream creation code identified allocation-before-construction paths that need a small audited RAII patch or upstream fix to prove failure-path leak freedom. C++ exception catches cannot recover a native abort. Track the patch and test corrupt and incompatible model inputs under sanitizers. [Pinned C API implementation](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/sherpa-onnx/c-api/c-api.cc)

## LLM specification


Initialize only `LiteRtLmEngine()` through `FlutterGemma.initialize`. Register no speech, vision, image generation, MediaPipe, ONNX generation, RAG or agent engine in this package. Install/select the already verified local `.litertlm` file with an explicit `ModelFileType.litertlm`. Do not run an online manifest resolver during an offline conversation. Use the runtime's chat-template handling; do not add an extra Qwen/Gemma template around already templated input.

The verified engine package owns `libLiteRtLm` and fetches a hash-checked native artifact through its build hook. The audio plugin must not bundle a second copy or open it independently. Version 1.6.4 also brings a runtime-agnostic embeddings package transitively; omitting embedding initialization does not remove that dependency from the resolved graph. [Engine documentation](https://pub.dev/packages/flutter_gemma_litertlm)

Register the engine and install the local model specification on the root isolate for the package's platform-bound model management, then create and use the inference model in a persistent owner isolate through the exported engine-provider interface. The supplied adapter uses the public RuntimeConfig deep import as a version-sensitive integration point; test it whenever upgrading. Register the background binary messenger with the root isolate token for platform requests. Perform file checks before model load and transfer only paths/specification/configuration, not model bytes. Native inference, token counting and model/session shutdown remain off the UI isolate. Keep native callback resources alive until cancellation and completion have been acknowledged. Background platform channels cannot receive arbitrary unsolicited host messages, so do not move microphone event-channel subscriptions into that worker. [Flutter isolate limitations](https://docs.flutter.dev/perf/isolates)

Start with a 2,048-token context and a separately enforced 256-token output cap for the voice profile, then benchmark. Context capacity is not output length. Disable optional thinking and multimodal inputs. Speak only visible answer text; internal reasoning, tool payloads, control tokens and non-speech markup do not become TTS input. Treat response delta semantics explicitly: never append a cumulative response as though it were a delta.

For 1.0.0 use one-shot sessions per voice turn for deterministic cancellation and bounded KV-cache lifetime. A chat-history extension must prune context using the model tokenizer and preserve the system instruction. Keep the default answer concise and suitable for speech. Neither STT text nor model output authorizes tool execution or application actions.

CPU is the compatibility profile, not a guarantee of lowest packaged size. Certify GPU profiles separately on each supported platform and model. Fall back to CPU only after closing the failed backend cleanly. Do not enable automatic NPU deployment until its artifacts, device support, cache footprint and behavior pass the same gates.

## Chunked speech, queue bounds and cancellation

The input contract is finite, normalized mono Float32 PCM at exactly 16,000 Hz. Raw microphone bytes must first be decoded, mixed and resampled. Whole utterance transcription uses the offline recognizer: Whisper or offline Zipformer produces finalized text, not speculative real-time ASR tokens. A future online-ASR API needs its own upstream recognizer type and endpointing tests.

The coordinator observes routing events synchronously while separate asynchronous pumps perform TTS and playback. This prevents slow playback from delaying observation of a cloud failure. Delta processing, UTF-8/UTF-16 size checks and segmentation are bounded. The brain contracts have their own paused-consumer and pending-event limits; pausing a Dart stream alone does not stop native token production.

Form speech at sentence/phrase boundaries, preserve a final residual segment on normal EOF, and discard it on errors or replacement. Handle Unicode graphemes, CJK punctuation, abbreviations and decimals across token boundaries. Use grapheme-safe segment limits together with the configured native UTF-16/UTF-8 budgets; reject an indivisible oversized grapheme before native synthesis. A grapheme count alone does not bound byte size. Use a partial-segment timer to avoid waiting indefinitely for punctuation. This is a deterministic bounded segmenter, not a universal linguistic tokenizer; language-specific launch fixtures must verify pronunciation and split behavior.

One TTS owner synthesizes sequentially while playback consumes the prior sentence. Split generated samples into bounded blocks with the model's reported sample rate. `PcmPlayback.play` must complete after consumption or a real downstream-capacity acknowledgement; an immediate unbounded enqueue violates the contract. `stop` must flush/unblock outstanding playback without closing the host audio session. The host owns audio focus, resampling to device rate and final device disposal.

The reference includes explicit text, sentence and PCM queue limits and fails on overflow rather than silently dropping meaningful words. Budget whole sentence arrays as well as queued views: a small Float32List view can retain a larger allocation. A duration limit on queued PCM is not a proof of a total allocation limit. Record queue high-water marks and use short response/token budgets to keep normal speech within those limits.

Barge-in and cancellation invalidate output first, flush playback, request model/provider cancellation and then drain native owners. Never call `Isolate.kill` or free a recognizer, TTS context, callback or model while its FFI call is active. The offline C API calls may not be promptly interruptible; bounded utterances and sentence chunks constrain the wait. A turn returns to ready only when local owners are safe to reuse.

Disposal is asynchronous and idempotent: reject new work; cancel the turn; stop output; drain active generation and native callbacks; close per-turn chats/results; close the local model; destroy TTS/ASR handles in their owners; close ports. Preserve the first operational failure while recording sanitized cleanup diagnostics. Dispose the feature before Flutter engine teardown. The host separately closes its device audio adapter.

The zero-copy objective stops at ownership boundaries. The C++ shim borrows generated PCM until explicit destruction, Dart workers copy into managed/transferable storage before releasing it, and public Float32List values remain safe afterward. Dart transferable construction and upstream waveform acceptance may copy. A native ring-buffer playback extension can avoid a managed hop, but must carry explicit lease/release and callback-drain contracts; it is not the safety behavior of the convenience API.

## Model installation and offline operation


Store model bundles in application-support storage, outside the executable and outside a cache the OS may purge unexpectedly. Documents storage is acceptable when deliberate user visibility/import is desired. Resolve sandbox paths at runtime. Native inference receives real absolute filesystem paths; a Flutter asset key or compressed APK asset is not a native model path.

Define a manifest per bundle with bundle id/version, engine family, exact model files, relative paths, byte sizes, SHA-256 digests, language/voice metadata, model licenses, sample rate, tokenizer/phonemizer assets, quantization, supported backends and minimum memory profile. Keep filenames immutable after activation. Do not hot-replace a mapped model file.

Provisioning sequence: obtain an explicit local import or optional user-initiated download; write into a staging directory; verify paths, lengths and hashes; verify manifest/schema and available disk space; perform an isolated load smoke test; atomically activate the directory; retain the previous working bundle until the new one passes. Unload before deleting the previous model. Resume downloads only if the server and object identity permit it.

Large bundled assets must be streamed or copied through native file I/O, not loaded entirely into a root-isolate ByteData. Android can package uncompressed assets or copy them once to app storage; Apple bundle files can be read locally where the engine supports direct access. The install path should remain restartable after disk-full, interruption, denied permissions and corrupted downloads.

After provisioning, a local-only conversation makes no inference-time network request and needs no API key. Registering a cloud adapter does not enable it: the host must also opt in to cloud routing. Hybrid mode sends the recognized text prompt to the selected service; microphone PCM stays local. The engine's build-time artifact download is separate from runtime offline behavior. Verify offline mode with networking blocked, including cold start after restart. Audio/transcripts are ephemeral by default. Diagnostics capture durations, error categories and counts; recording user content requires an explicit application feature.

## Binary size and build specification


The current setup instructions are in [BUILDING.md](docs/BUILDING.md). The requested Windows/Linux CMake, iOS/macOS podspecs, and Android CMake/Gradle entrypoints are active in their platform folders. `docs/build_specifications.md` retains the detailed native artifact contracts; `build_templates/` retains compatibility and dormant build-hook migration references.

Build only the C API and the audio features required by the certified model profiles. Disable upstream executables, examples, tests, language wrappers, PortAudio, WebSocket serving and unused provider integrations using real options from the pinned source. Keep the VITS/Piper text normalization and espeak data required by the chosen voice. A build that gets smaller by breaking phonemization fails acceptance.

Link the same ORT artifact for STT and TTS. Avoid duplicate static copies in separate model modules. For a shared distribution inspect SONAME/install names/import libraries and include the complete runtime closure. For a single self-contained audio artifact use symbol visibility and a version/export map to avoid exposing internal C++ symbols. Keep debug symbols separately for crash symbolication.

Do not add `flutter_gemma_mediapipe`, image-generation/vision packages, `flutter_gemma_onnx`, or speech wrappers. Do not claim a non-existent `ENABLE_VISION=OFF` flag for a prebuilt. Selecting `PreferredBackend.cpu` changes execution and does not remove companions already bundled by the engine's build hook. Strict exclusion may require a maintained fork of the decoupled engine package pointing at audited native artifacts built from the matching LiteRT source revision.

Audit package lockfiles, native link maps, exported symbols, dynamic dependencies, archive members and packaged model sections. Use an allowlist of required libraries and artifact hashes. Generic tensor operators may serve both audio and image models; classify actual pipelines and dependencies rather than rejecting a tensor kernel because of its name. Prove absence of Diffusers/image-generation pipelines and unused vision preprocessors, not merely absence of a Dart import.

Build comparison: same Flutter SDK, target ABI, signing mode, optimization, model policy and backend profile. Record compressed download size, installed executable size, native library bytes, model-storage bytes and peak RSS separately. Compare baseline app, app plus audio, app plus brain, combined app and audited minimal variant. A 35–50 MB reduction is publishable only after those controlled measurements support it.

Use `-O2` or a measured size-oriented profile, function/data sections and release dead stripping where supported. Enable LTO only across compatible pinned toolchains and verify behavior. Do not apply blanket `-ffast-math` to speech inference. Android packaging must verify supported page alignment and avoid arbitrary `pickFirst` rules masking incompatible C++ runtimes. Apple deployment uses signed permitted frameworks/XCFrameworks and correct device/simulator slices. Windows must package dependent DLLs; Linux must avoid accidental linkage to the build host's newer ABI.

Native audit reports now use schema version 2, including explicit sherpa/ORT/LiteRT native identities; deployment artifact manifests remain schema version 1. Do not reuse an old audit report by changing only its schema number. The supplied `tool/audit_native_artifacts.py` validates the artifact inventory, pinned engine versions, hash-bound dependency/link evidence and explicit review status. CMake, Gradle, pod support and the dormant hook require an audited native-input report. Release CI must also run a separate final-app audit after Flutter's dependency hooks and packaging complete. The gate rejects missing/unreviewed reports; the kit does not invent a passing certificate for unavailable binaries.

A hash-bound audit confirms the evidence corresponds to the reviewed bytes; human/source review and complete linker/dependency evidence remain necessary. Input inventory membership applies to import/static libraries and the optional cloud bridge as well as shared objects. Paths must remain inside their verified artifact roots after resolving parents, and thin archives with unaudited external members are rejected. Configuration gates must be rerun when staged inputs change. A stripped symbol table or a filename search alone is not proof of absent vision. Templates require Python 3.10+ on the build host. Detailed invocation, schema and limitations are in `docs/build_specifications.md` and `docs/native_audit.schema.json`.

## Implementation work breakdown

Plan **14 weeks with three engineers and approximately half-time device QA**, plus **two weeks contingency** for strict LiteRT artifact work, upstream construction fixes or cloud transport integration. This is an estimate, not a delivery commitment. Assign one native/build engineer, one Dart/runtime engineer, and one audio/platform engineer; the latter two share cloud integration after the offline vertical slice is stable.

| Phase | Weeks | Primary owner | Deliverables and exit condition |
| --- | --- | --- | --- |
| 0 Feasibility and immutable pins | 1–2 | Architect + native | Confirm API/source matrix, text model and audio fixtures; inventory LiteRT artifact; decide source-build/fork path; prove warm-model memory fits |
| 1 Public contracts and provisioning | 2–4 | Dart/runtime | State machine, model manifests, atomic install, error categories, local-ready contract and independent package profiles |
| 2 Direct native audio | 2–5 | Native/build | C API shim, upstream RAII fix, ABI layout checks, sanitizers, persistent owners and reference ASR/TTS parity |
| 3 Local LLM owner | 3–5 | Dart/runtime | Exact engine registration, loaded model, context/output bounds, visible-text deltas and cancellation soak |
| 4 Device audio and first vertical slice | 4–7 | Audio/platform | Capture/resample, sample-rate-correct playback, bounded sentence TTS, cancellation and Android/Apple voice demo |
| 5 Optional cloud adapters and routing | 5–8 | Dart + native | Rust feature/library, Firebase compatibility adapter, credential gateway, deadlines, fallback epochs, partial-output replacement and fault injection |
| 6 All-target packaging | 6–10 | Native + audio | Independent flavor builds, signing/DLL closure, native-input/final-app audits, supported ABI installs |
| 7 Performance and lifecycle hardening | 9–12 | All + QA | Warm-dispatch measurements, TTFA, leak/lifetime stress, interruption/network matrix, queue ceilings, strict binary evidence |
| 8 Release candidate | 13–14 | Architect + QA | Resolved manifests, SBOM/model licenses, developer docs, sample UX, published support matrix and reproducible 1.0.0 artifacts |

The critical path runs through audited native artifact production, real model ownership, host audio integration and supported-device evidence. Cloud readiness must never become a prerequisite for offline availability. Demonstrate vertical slices at week 2 (engines load), week 5 (safe PCM/transcript and text/PCM), week 8 (hybrid failure keeps audio session), and week 12 (device and artifact reports).

## Verification plan and release acceptance

`docs/PROJECT_VALIDATION.md` distinguishes checks executed for the active project from release work; `docs/VALIDATION.md` retains the earlier review checkpoint. Standalone Dart and genuine Flutter source tests exercise actual routing, coordination, model provisioning, channel boundaries and UI code with controlled test providers/devices. They do not establish target plugin registration, full native linkage or real-model latency.

| Acceptance area | Required evidence |
| --- | --- |
| Optional dependency isolation | Clean local profile resolves/builds with no cloud packages or Rust cloud binary; each cloud profile independently resolves and links |
| Credential gateway | Missing/blank/control-character/oversized keys; expired/malformed/mismatched Firebase claims; readiness timeout; authoritative 401/403; no secrets in events/logs |
| Availability fallback | No first token, midstream drop, idle timeout, rate limit and malformed protocol dispatch local once; delayed cleanup never lies on dispatch path |
| Refusal/cancel semantics | Provider refusal, unknown response semantics, explicit user cancellation, disposal and resource overflow never trigger a new local answer |
| Epoch correctness | Late cloud deltas and late old TTS results are ignored; queued audio flushes; new playback waits flush acknowledgement; UI replacement event agrees with speech |
| State/lifetime races | Concurrent turns rejected; cancel during STT/LLM/TTS/playback; dispose during initialize; double dispose; failed cleanup; owner reuse only after drain |
| Native ABI and input validation | Full-header sizes/offsets/version across ABIs; malformed paths/UTF-8, NaN/Inf, bad model files, allocation failure injection and corresponding destructor counts |
| Real native ownership | ASan/LSan/UBSan as supported, upstream partial-construction fix, model/callback lifetime tests and 1,000-turn / 100-load soak |
| Speech behavior | Language-specific WER/CER, voice pronunciations, finite PCM, correct sample rate, silence handling, segmentation and interruption fixtures |
| Local model behavior | Selected .litertlm artifact/backend loads; prompt/context/output limits; no thinking/tool text spoken; abort/drain race stress |
| Device behavior | Microphone denial/revocation, Bluetooth route change, focus loss, background/foreground, low memory/disk and thermal throttling |
| Offline behavior | Provision first, block networking, cold restart and complete voice turns with no inference-time requests |
| Distribution and footprint | Clean installs on each supported ABI; native closure and final bundle audits; no forbidden runtime; model licenses and controlled size comparison |

Initial performance objectives require calibration on a named compact model, quantization, OS, hardware and thread/backend profile. Publish cold and warm results separately.

| Metric | Initial objective | Measurement boundary |
| --- | --- | --- |
| Warm fallback dispatch | p95 <150 ms | Observed rejection/deadline → actual local.generate invocation |
| End-to-end warm voice TTFA | p50 ≤1.5 s, p95 ≤3 s as an initial compact-model goal | End of utterance → first audible output; includes STT, phrase formation, TTS and device |
| ASR real-time factor | ≤0.5 on selected 5-second fixture | Decode seconds / input seconds |
| TTS real-time factor | ≤0.7 for selected voice | Synthesis seconds / generated seconds |
| Audible stop | p95 ≤150 ms | Cancel/barge-in request → silence on output device |
| UI responsiveness | Frame timing within certified device budget | Profile trace while inference and provider fallback execute |
| Memory | Stable measured plateau and no live-owner growth | Warm idle, peak overlapping generation/TTS, fallback, 1,000 turns and repeated loads |
| Binary savings | Report measured delta only | Identical SDK/ABI/backend/model policy; compressed, installed and model bytes separately |

Track observed-failure-to-dispatch, first local token, first local sentence, TTS completion and first audible local sample as separate milestones. Do not label all five as fallback latency. Cloud service pricing, quotas and model availability are runtime configuration and operational concerns, not fixed promises in package code.

## Release risks and definition of done

The highest risks are strict vision removal from LiteRT prebuilts; native calls that cannot be forcibly interrupted; partial upstream construction leaks; legacy Firebase cancellation/API maintenance; three concurrent inference owners exceeding memory; and dependency updates that have not passed the pinned integration tests. Resolve each with a named artifact/profile, explicit owner contract and reproducible evidence. A missing audit or native test blocks the affected release claim, even if mocked routing tests pass.

Release 1.0.0 when the selected ABI and cloud-profile matrix builds and runs, the local-only profile works without any cloud dependency, credential/network failures preserve the active audio session and dispatch loaded local work within the measured objective, output epochs prevent stale speech, native owners drain safely, model installation survives interruption, and final packaged artifacts satisfy the text/audio policy. Publish supported models, rates, devices, profiles, actual benchmarks and limitations alongside the code.

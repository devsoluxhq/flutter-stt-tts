# Native audio contract for stt-tts 1.0.0

This reference bridge is implemented in C++17 and calls the official sherpa-onnx
C API directly. It uses no Dart sherpa package, Rust sherpa crate, Whisper crate,
or sherpa C++ convenience API. Its exported C ABI is declared completely in
`include/stt_tts_audio.h` and implemented in `src/stt_tts_audio.cc`.

The selected source baseline is **sherpa-onnx v1.13.8**. Compile the full upstream
header and native binaries from the same reviewed revision. The downloaded
official header used for the local syntax check has SHA-256
`2a1b95084be8fd1deb3228fcad2fd3f7f0258b64582f7402281ec174c7b7f4ce`.
The runtime version check is a useful compatibility check; release manifests
must additionally record the source commit, applied patches, compiler, native
artifact hashes, ONNX Runtime version and header hash.

Primary references:

- [Pinned upstream C header](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/sherpa-onnx/c-api/c-api.h)
- [Pinned upstream C implementation](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/sherpa-onnx/c-api/c-api.cc)
- [Pinned root build options](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/CMakeLists.txt)
- [Pinned C API link target](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/sherpa-onnx/c-api/CMakeLists.txt)
- [Pinned core source selection](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/sherpa-onnx/csrc/CMakeLists.txt)

## Lifecycle and threading

Use one persistent Dart isolate for the ASR handle and another for the TTS
handle. Each isolate owns its handle from creation through destruction and
serializes its requests. The native functions block until work completes. A
`Future` around an FFI call does not move that call off the UI isolate.

The bridge also serializes inference on each live handle with a mutex. This
does **not** make destruction safe while another thread uses that handle. On
dispose, reject new work, cancel queued work, wait for the active native call to
return, destroy the native owner in its worker, acknowledge shutdown, and then
close the isolate. Do not call `Isolate.kill` while FFI owns a live result or an
inference call. An elapsed timeout does not establish that native work stopped.

There is no interruption API for ASR in this ABI. Cancellation marks a turn
obsolete and suppresses its completed result. TTS synthesis also drains its
current chunk before shutdown. Keep spoken chunks short enough that this
behavior meets the agreed interruption target.

| Resource | Owner | Release |
| --- | --- | --- |
| ASR model | `SttTtsAsr` worker | `stt_tts_asr_destroy` |
| ASR stream | Scoped native `unique_ptr` | `SherpaOnnxDestroyOfflineStream` |
| ASR result snapshot | Scoped native `unique_ptr` | `SherpaOnnxDestroyOfflineRecognizerResult` |
| Copied UTF-8 transcript | `SttTtsText` returned to the worker | `stt_tts_text_destroy` |
| TTS model | `SttTtsTts` worker | `stt_tts_tts_destroy` |
| Generated waveform | `SttTtsAudio` retains the full sherpa C result | `stt_tts_audio_destroy` |
| Input/config strings allocated by Dart | Dart worker for the duration of the call | Same Dart allocator in `finally` |

Output pointers are set to null before fallible work. The per-call error record
is caller-owned and fixed-size, so error reporting does not require a second
native allocation. The opaque model and result pointers are capabilities:
callers must not forge them, free them through another allocator, reuse them
after destruction, or share them between independent owners.

## Hybrid fallback and barge-in ownership

Cloud routing does not alter this C ABI. The audio callback belongs to the
host's native audio adapter, the ASR and TTS handles belong to their persistent
workers, and the resident LiteRT-LM model belongs to its own inference worker.
Cloud transports receive text and return text; they never own the audio handles
or borrowed PCM pointers. Keep credentials out of audio and model workers.

Reserve a monotonically increasing turn ID and generation epoch for every
accepted turn. Carry these values on text segments, synthesis requests, and
playback blocks. The worker or coordinator drops a returned block whose epoch
is obsolete, releases its temporary owner exactly once, and acknowledges the
result. An epoch check is an application cancellation mechanism, not a native
pointer lifetime mechanism: a cancelled result must still complete normal
native cleanup.

| Trigger | Retained resources | Cleanup and ordering |
| --- | --- | --- |
| Missing or structurally invalid cloud credential | Audio session, ASR/TTS owners, warm local model | Select local before opening a cloud stream; no native handle is destroyed. |
| Cloud failure before audible output | Same native owners and active audio session | Detach failed stream, invalidate uncommitted cloud epoch, drop its queued text/audio, dispatch the original transcript locally. |
| Cloud failure after some audio was consumed | Same native owners and already consumed speech | Apply the coordinator's answer-replacement policy; discard obsolete buffered speech and never claim already spoken audio was rolled back. |
| User barge-in | Audio session and resident model contexts | Stop/flush playback for the old epoch, close the old cloud request, suppress in-flight native output, and drain native calls before reusing a busy handle. |
| Explicit disposal or local fatal error | Nothing after shutdown completes | Reject new work; cancel queues; finish active calls; destroy result owners, ASR/TTS contexts and the local model in their owning workers; acknowledge; close workers. |

Closing a cloud response or a socket must not precede local dispatch if that
cleanup can stall. Schedule idempotent transport cleanup independently, bound
its retained buffers, and suppress all late events through the old epoch. A
single-consumer playback adapter must support a turn/epoch flush while keeping
the platform audio session open. Do not dispose/recreate the output device to
switch between cloud and local text sources.

The native callback must not enter Dart, allocate unbounded buffers, take a
model mutex, wait for networking, or await a future. It should copy or transfer
bounded PCM blocks through the device adapter's audio ring. At the managed
boundary the current `Float32List` API makes an ownership copy before native
destruction; `TransferableTypedData` transfers the resulting managed storage
between isolates. That transfer does not make the upstream inference zero-copy.

For the requested 150 ms fallback budget, measure **observed cloud failure or
local credential rejection to enqueueing work on an already warm local
worker**. Native construction, detecting a silent network outage, first-token
generation, TTS generation, and device playback are different measurements.
None can be guaranteed below 150 ms by this bridge. A native inference already
running in a serialized worker can delay processing the newly enqueued request.
Strict fallback readiness therefore keeps the local model resident, verifies a
warm-up invocation before `ready`, reserves capacity for it, and does not evict
it while cloud execution is enabled.

The bridge has no cloud/authorization status code. Its `SttTtsStatus` remains
specific to native input, ABI, model loading, inference, allocation and internal
errors. Provider authentication/network errors must be mapped into the Dart
router's typed failures; mislabelling them as native failures would incorrectly
dispose a healthy audio engine.

## Input and output

ASR accepts normalized, finite, mono float32 samples at **16,000 Hz**. It rejects
NaN, infinity, values outside `[-1, 1]`, and lengths outside `1..960000` samples.
PCM16 microphone bytes require actual little-endian decoding and division by
32768; they must not be reinterpreted as float32. Device microphone formats
other than 16 kHz mono require resampling/downmixing before this boundary.

The 60-second ABI ceiling prevents unbounded utterance submission; it is not a
recommendation to feed long utterances to every selected ASR model. Each model
manifest must set a smaller tested duration/window where required. Whisper
uses encoder/decoder files and tokens; offline Zipformer transducers use
encoder/decoder/joiner files; offline Zipformer CTC uses one model and tokens.
The feature dimension is 80 or 128 according to the actual model manifest.

The transcript must be valid UTF-8 and contain no more than
`STT_TTS_MAX_TRANSCRIPT_BYTES` (1 MiB). The bridge performs its bounded scan
and validation before allocating the owned transcript copy. Invalid or
oversized upstream output returns `inferenceFailed` and releases the upstream
result and stream through their scoped owners.

TTS uses VITS/Piper through `SherpaOnnxOfflineTtsGenerateWithConfig`. It validates
UTF-8 text, rejects embedded NUL, and accepts at most 4096 UTF-8 bytes per call.
The application sentence segmenter should choose much smaller speech chunks.
Speaker ID must exist in the loaded model. Speed is restricted to `[0.25, 4]`.
The caller must provision tokens and either the required lexicon or
`espeak-ng-data`, plus any model-specific FST/FAR normalization files.
Every supplied lexicon path must exist, including when an espeak data
directory is also supplied; one valid input does not excuse another invalid
configured path.

Default VITS settings are noise scale `0.667`, duration noise scale `0.8`, and
length scale `1.0`. Zero noise is deliberately rejected by this wrapper:
v1.13.8's C configuration converter interprets numeric zero as a request for
its default, so allowing zero would falsely promise deterministic zero-noise
behavior. Supporting that case requires a separate reviewed upstream change.

Output audio carries the model's real sample rate. The bridge never labels a
22,050-Hz or 24,000-Hz voice as 16,000 Hz. Empty or punctuation-only text may
produce no samples in the model; the speech segmenter should skip chunks that
contain no speakable content.
Generated PCM must also be finite. A NaN or infinity in upstream samples
returns `inferenceFailed` and releases the generated waveform before any
samples cross the managed boundary.

## Copies and allocation bounds

The bridge adds no copy of the native generated PCM buffer: its output owner
retains `SherpaOnnxGeneratedAudio` until release. A Dart convenience method that
returns an ordinary `Float32List` must copy those samples before destroying the
native result. Returning `pointer.asTypedList` and then freeing the pointer is
a use-after-free.

The upstream v1.13.8 TTS C implementation itself copies an internal sample
vector into its returned C waveform. ASR also performs feature processing and
model-dependent internal allocations. This integration therefore does not
claim end-to-end zero-copy inference. A future native playback API can accept
an explicit owned audio handle and release it after playback consumption.

A native-only progress callback and a final result check enforce a maximum of
5,760,000 returned samples. The callback receives borrowed samples whose
lifetime ends when the callback returns; those pointers never enter Dart. This
is a **chunk-boundary budget**, not a hard allocation cap: a large single model
chunk can allocate memory before the callback is invoked. Short text chunks,
bounded pipeline queues, and measured per-model memory limits remain necessary.

## Upstream hardening required before production certification

The project now includes the exact v1.13.8 ownership patch and a checksum-locked
application helper in [patches/README.md](patches/README.md). The accompanying
allocation probe reproduces leaks in the unmodified source and passes after
patching the selected constructors and result builders. Use the patched source
when producing native artifacts, record its digest, and complete the real-model
and target qualification below.

All successfully returned upstream resources are covered by RAII in this
bridge. The pinned upstream implementation nevertheless has allocation paths
that need review for failure before ownership reaches the caller. In
particular, the ASR and TTS constructors allocate their C wrapper with raw
`new` before constructing their implementation; an exception during that
construction can strand the wrapper. Generated-audio/result builders also
require review for partial allocation failure.

The release branch must either adopt an upstream fix or apply a small reviewed
patch that holds such construction in `unique_ptr` owners and releases them
only after initialization succeeds. This review covers every C function used
by the bridge, including transcript result construction. The shim alone cannot
recover an allocation whose address the upstream function never returned.

The exception barrier converts recoverable C++ exceptions to status codes. It
cannot contain upstream `abort`, `exit`, assertions, `std::terminate`, memory
corruption, or native faults. Verify model checksums and supported metadata
before loading, run malformed-model and allocation-failure tests in native CI,
and keep the approved model catalog explicit. Memory safety is a property to
validate for the complete artifact, not an absolute guarantee supplied by FFI.

## Build implications

Build and package only the `sherpa-onnx-c-api` target and its dependencies. The
upstream C API target internally links `sherpa-onnx-core`; the separate
`sherpa-onnx-cxx-api` convenience library is unnecessary. CPU ASR and TTS can
share the same ONNX Runtime library in the process, while retaining their own
sessions and thread pools. LiteRT-LM is a separate runtime and cannot share
the ONNX Runtime model sessions.

The verified flags include `SHERPA_ONNX_ENABLE_C_API`,
`SHERPA_ONNX_ENABLE_TTS`, `SHERPA_ONNX_ENABLE_BINARY`,
`SHERPA_ONNX_BUILD_C_API_EXAMPLES`, `SHERPA_ONNX_ENABLE_PYTHON`,
`SHERPA_ONNX_ENABLE_TESTS`, `SHERPA_ONNX_ENABLE_PORTAUDIO`,
`SHERPA_ONNX_ENABLE_JNI`, `SHERPA_ONNX_ENABLE_WEBSOCKET`,
`SHERPA_ONNX_ENABLE_GPU`, `SHERPA_ONNX_ENABLE_DIRECTML`,
`SHERPA_ONNX_ENABLE_WASM`, and `SHERPA_ONNX_ENABLE_SPEAKER_DIARIZATION`.
Keep the C API and TTS on; disable unused demos, bindings, accelerators and
services. No ordinary upstream flag selects only Whisper, Zipformer and VITS.
The default core source list contains additional audio model families; deeper
reduction needs measured dead stripping or a reviewed source-selection patch.

TTS enables the speech frontend dependencies `espeak-ng-for-piper` and
`piper-phonemize`. Those serve phonemization; removing them as alleged visual
overhead breaks applicable Piper models. Include their licenses and any
model-specific obligations in the release dependency inventory.

The inspected upstream desktop CPU configurations select ONNX Runtime 1.28.2:
[Linux x64](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/cmake/onnxruntime-linux-x86_64.cmake),
[Windows x64](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/cmake/onnxruntime-win-x64.cmake),
[macOS arm64](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/cmake/onnxruntime-osx-arm64.cmake).
This identifies a reproducible upstream candidate; it is not a claim that all
models and device configurations have passed compatibility testing.

## Verification performed on this reference

- C++17 syntax compilation succeeded against the complete downloaded official
  v1.13.8 header with `-Wall -Wextra -Werror -pedantic`.
- A fake-C-API fault-injection probe passed under AddressSanitizer and UBSan.
  It exercised ABI rejection, NaN/UTF-8 rejection, ASR stream/result cleanup,
  injected ASR and TTS inference exceptions, TTS budget rejection, PCM pointer
  identity, and result ownership surviving model disposal. All fake resource
  counters returned to zero.
- LeakSanitizer could not execute under this workspace's ptrace environment.
  Its leak-detection phase was disabled for the successful address/undefined
  behavior probe; run a full leak check in the native CI environment.
- No real model was loaded, and no ONNX Runtime/sherpa binary was linked for
  runtime inference in these checks. Platform linking, real model inference,
  peak memory, TTFA, long-running lifecycle tests and device audio integration
  remain release acceptance work.

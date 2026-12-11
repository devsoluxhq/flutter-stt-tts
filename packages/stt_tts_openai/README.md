# stt_tts_openai 1.0.0

This optional package implements `CloudBrain` with a native Rust `async-openai`
0.42.0 text client. The offline `stt_tts` pubspec does not depend on or import it.
`async_openai` is the Rust import identifier, not a Dart pub package.

The application selects this package in its **hybrid pubspec and entrypoint**.
A runtime flag or `bool.fromEnvironment` cannot remove a Flutter plugin already
resolved by pub or safely condition an import on a package's existence. An
offline application omits this package from its resolved dependency graph.

```yaml
dependencies:
  stt_tts:
    path: ../../stt-tts-1.0.0
  stt_tts_openai:
    path: ../../stt-tts-1.0.0/packages/stt_tts_openai
```

```dart
final cloud = OpenAiCloudBrain(
  apiKeyProvider: () => secureUserKeyRepository.readOpenAiKey(),
  model: selectedTextModelId,
  maxCompletionTokens: 256,
);
```

`secureUserKeyRepository` and `selectedTextModelId` are host-owned dependencies.
The host supplies an existing secure credential repository and an explicitly
selected compatible Chat Completions text model. Construction performs no native
load or HTTP request. Credential validation opens the optional native artifact
lazily; missing artifacts, unavailable runtimes and ABI mismatches become
`CloudReadiness.unavailable`, allowing the already ready local worker to run.

Keys remain opaque: missing keys, whitespace, controls, non-ASCII bytes and keys
over 4096 characters fail preflight. There is no required `sk-` prefix or secret
length claim. Shape checks cannot prove remote validity, expiration, quota or
scope; the generation request establishes authorization. No separate probe
request adds a round trip. Do not distribute service-owned OpenAI keys in a
mobile binary. This adapter supports runtime user-owned credentials; a
service-owned-key product needs its own authenticated backend adapter.

The fixed endpoint is `https://api.openai.com/v1`; environment URL, organization
and project values cannot redirect the key or implicitly change account routing.
Redirects are disabled. Public error values never carry request data, response
bodies or credentials. Native request byte buffers are cleared after copying;
managed Dart strings and SDK-owned secrets cannot offer a universal memory
zeroization guarantee and are retained only for their needed lifetime.

## Worker and cancellation contract

- One persistent Dart isolate owns the FFI context, polling buffers and native
  calls. It never runs on the audio callback or UI event loop.
- The context owns one Tokio runtime and at most one active job. A task captures
  owned client/request/channel data; it never captures the FFI context pointer.
- The Dart stream pulls one native event at a time. UTF-8 deltas are at most
  4096 bytes, native application queue capacity is 16, emitted response bytes
  are limited to 256 KiB, and the patched parser receives at most 512 KiB per
  response. TLS/socket/HTTP transport allocations are additional and require
  real-device measurements; this is not a cap on total process memory.
- `cancel()` fences late results immediately, asks the worker to close its
  receiver and abort the Rust task, and does not destroy shared audio engines.
  Concurrent `dispose()` calls join the same cleanup future; disposal releases
  the context and buffers after serialized access stops.
  Runtime shutdown can finish owned resolver/TLS work in the background; those
  jobs cannot read a freed context.
- Input prompts are limited to 64 KiB of valid UTF-8, with unpaired UTF-16
  surrogates rejected before FFI. The encoded request budget is 400 KiB because
  JSON escapes can expand each accepted control character to six bytes.
- Native polling uses an 8 ms asynchronous interval. The core router switches
  to the already loaded local model after an observed eligible failure; it
  tracks cloud cleanup independently. Its 150 ms target is dispatch latency
  after observation, not network failure detection, first token, synthesized
  speech, cold initialization, or a hard real-time guarantee.
- HTTP 401, 403, 408/504, 429, 5xx and transport failures map to fixed typed
  authentication/permission/timeout/rate-limit/unavailable/network categories.
  Explicit refusal text or content-filter finish reasons become `contentRefused`
  and must not be rerouted to bypass a provider refusal.

## Required source hardening

The exact crates.io 0.42.0 distribution was inspected. Two stock SDK behaviors
conflict with this voice gateway: the default executor retries, and the native
SSE adapter creates a detached producer with an unbounded queue. This package:

1. Enables only `rustls`, `chat-completion`, and `middleware`, then installs a
   bare `ReqwestService` through `with_http_service` to disable the retry layer.
   `with_http_client` alone does **not** disable the default retries.
2. Includes the pinned source in `native/vendor/async-openai` and a small exact
   diff in `native/patches/async-openai-0.42.0-stt-tts.patch`. Native SSE becomes
   a pull-driven stream that owns the HTTP response and applies a raw-byte cap
   before parsing. Provider error bodies have a 16 KiB/50 ms total budget, HTTP
   status is retained on body failures, and diagnostics discard provider text.

The vendor patch is native-only. Disabled image/video/audio API source files
remain in the upstream source distribution, but those feature modules are not
selected. This SDK contains no native vision, Diffusers, MediaPipe, sherpa, ONNX
or LiteRT runtime. Audit the resolved Cargo feature graph and final artifacts;
source filenames or Dart tree shaking alone cannot prove binary composition.

Original source provenance: crates.io `async-openai` 0.42.0, `.cargo_vcs_info.json`
commit `d5cad58818ce1939e0b87ed1f331d9c1cdc008fd`, package path `async-openai`.
The full original and patched tree SHA-256 values are recorded in
`native/patches/source-digests.txt`. The preparation script computes a digest of
every file's relative path, byte length and content before modifying anything.
The separately retained MIT notice is `native/ASYNC_OPENAI_LICENSE`, from the
[upstream license](https://github.com/64bit/async-openai/blob/main/LICENSE).

The included vendor tree is ready for dependency resolution. To reproduce it
from a clean extracted crates.io distribution, move the existing vendor tree
aside explicitly, then run from this package directory:

```sh
python3 tool/prepare_sdk.py /absolute/path/to/async-openai-0.42.0
```

## Build artifacts and release gates

Cargo defaults to **no feature**. Only the hybrid adapter enables its optional
SDK dependency:

```sh
cd native
cargo tree --locked --features openai -e features
cargo check --locked --features openai --all-targets
cargo test --locked --features openai
cargo build --release --locked --features openai --target x86_64-unknown-linux-gnu
```

The included adapter-level `Cargo.lock` pins the resolved dependency graph, and
`native/rust-toolchain.toml` pins the verified Rust 1.98.1 toolchain. The upstream
lock inside `vendor` is separate. Review dependency updates explicitly and rerun
the transport, feature and native build checks before replacing this lock.
The upstream crate's stated minimum Rust version does not establish the effective
minimum of the resolved transitive graph.

The platform files expect reviewed binaries from that CI pipeline:

| Platform | Rust target | Artifact path relative to package |
|---|---|---|
| Android arm64 | `aarch64-linux-android` | `artifacts/android/arm64-v8a/libstt_tts_openai.so` |
| iOS device | `aarch64-apple-ios` | `ios/stt_tts_openai/Frameworks/stt_tts_openai.xcframework` |
| iOS simulator | `aarch64-apple-ios-sim` | Simulator slice in the same XCFramework |
| macOS arm64 | `aarch64-apple-darwin` | `macos/stt_tts_openai/Frameworks/stt_tts_openai.xcframework` |
| Linux x86_64 | `x86_64-unknown-linux-gnu` | `artifacts/linux/x86_64/libstt_tts_openai.so` |
| Linux arm64 | `aarch64-unknown-linux-gnu` | `artifacts/linux/arm64/libstt_tts_openai.so` |
| Windows x64 | `x86_64-pc-windows-msvc` | `artifacts/windows/x86_64/stt_tts_openai.dll` |

Android builds need the pinned NDK target linker and the documented API 26 floor;
the host sets `sttTtsNdkVersion` and `sttTtsCompileSdk` (at least 36), and verifies
16 KiB page alignment for all bundled shared libraries. It also supplies the
reviewed audit tool/root/manifest through the platform build properties described
in the root build specifications. Android CMake creates a
small real dependency edge so AGP packages the Rust library. Do not also copy it
through `jniLibs` or add `pickFirst` to mask duplicates. Android's optional adapter
manifest adds INTERNET; the offline core need not request network access.

Apple CI packages static libraries under `<platform>/stt_tts_openai/Frameworks`
and preserves the six FFI symbols in the final host link. A sibling `.link.json`
records reviewed system-library and framework requirements; the podspec and the
Swift package (`<platform>/stt_tts_openai/Package.swift`, used when Flutter's
Swift Package Manager integration is on) consume those explicit lists. Both run
the same verifier, `cmake/apple_support.rb`: at `pod install` or package
resolution, and again before every build. Both require the adapter's MIT
`LICENSE`; the podspec declares `MIT` and needs genuine project metadata
(`STT_TTS_HOMEPAGE`, `STT_TTS_AUTHOR_NAME`, `STT_TTS_AUTHOR_EMAIL`). The
root native-artifact audit runs
before accepting these binaries; stage the XCFramework inside the audit root and
make `Frameworks` an absolute symlink to it. The slices are arm64 only, so host
apps exclude x86_64 for the iOS simulator and macOS. See the iOS and macOS
section of the root `docs/BUILDING.md`. macOS host applications
enable their outgoing-network sandbox entitlement only in hybrid profiles.
Do not change ATS to permit cleartext endpoints.

Each DLL/SO has an adjacent `.sha256` containing the lowercase 64-character
digest. Each XCFramework has a sibling `.files.json` mapping every regular file
path inside that framework to its SHA-256. Missing binaries or invalid checksums
fail configuration clearly. The build does not fetch binaries or pretend to
strip compiled native targets. Register these files and their full provenance
in the root project's reviewed native-artifact inventory as well.

Publication additionally requires actual package/repository/contact metadata
and dependency/license notices.

## Verification performed for this reference

Standalone Dart analysis of the actual adapter and worker probe completed with
no issues using Dart SDK 3.13.4, the package's Dart 3.12 language level and the
core pure-Dart contracts plus the official `flutter_lints 6.0.0` and `lints
6.0.0` rules. Full Flutter platform analysis remains separate.
On 11 December 2026 the package's actual Flutter graph was re-analyzed with
`flutter analyze --fatal-infos --fatal-warnings` (no issues) under Flutter
3.50.3 / Dart 3.14.3 at the package's Dart 3.14 language level, and the worker
probe below was re-run with the same 14 passing cases.
A C11 fake ABI was
compiled with `-Wall -Wextra -Werror`; the executable Dart probe passed 14 cases
covering credentials, absent native libraries, UTF-8 delta order, typed refusal
and network errors, cancellation with pending or paused streams, native context
release, malformed Unicode and oversized prompts, worst-case JSON escaping,
joined concurrent cleanup, and repeated disposal. Original/patched vendor tree digests were checked
independently. The C header passed an independent C++17 syntax check.

Actual native checks also passed with the checksum-verified Rust 1.98.1 toolchain:

- `cargo check --locked --features openai --all-targets`.
- `cargo test --locked --features openai`: 15 tests against loopback HTTP/SSE
  fixtures and the actual Rust FFI implementation. They cover HTTP status
  preservation, refusals, abruptly closed streams, malformed JSON, oversized
  raw SSE and text, the 50 ms error-body deadline, idle HTTP cancellation,
  Unicode chunk boundaries, request expansion, null input rejection, buffer
  retry ownership, and 25 repeated context lifecycles.
- `cargo tree --locked --no-default-features` contains only `stt_tts_openai`.
  The enabled SDK feature set contains `_api`, `chat-completion`,
  `chat-completion-types`, `middleware`, `reqwest`, and `rustls`; image, audio,
  video, realtime and responses features are absent.
- `cargo build --release --locked --features openai` produced the Linux x86_64
  shared library. Dynamic symbol inspection found exactly the six intended FFI
  exports. A direct load of that actual release library completed 25 repeated
  create/cancel/destroy lifecycles. This is a host build, not cross-platform
  artifact certification; the test binary remains outside the implementation kit.
- The unchanged patched vendor tree digest was recomputed and matched the
  recorded source provenance.

Loopback fixtures exercise the real SDK parser and HTTP stack without a remote
service. Provider behavior, TLS trust on target platforms, cross-platform
linking, resolver cleanup and all real-device latency/memory measurements remain
release gates. The reference contains no real API key and made no paid inference
requests.

Re-run the standalone worker probe with a resolved pub environment:

```sh
cc -std=c11 -Wall -Wextra -Werror -shared -fPIC test/fake_openai.c -o /absolute/scratch/libstt_openai_fake.so
dart test/worker_probe.dart /absolute/scratch/libstt_openai_fake.so
```

The above C command is the Linux probe; use the platform's corresponding shared
library compiler flags elsewhere. Do not package this fake library in an app.

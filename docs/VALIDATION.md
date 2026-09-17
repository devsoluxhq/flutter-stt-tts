# Verification record — stt-tts 1.0.0, review revision 3

Date: 17 September 2026. This is retained historical evidence for review revision 3, before the uploaded plan was expanded into the active project. Read [PROJECT_VALIDATION.md](PROJECT_VALIDATION.md) for the current Flutter, model-store, device-audio, and build-helper results. Statements below about unavailable Flutter tooling or missing upstream patches describe that earlier checkpoint. See [REVIEW_FINDINGS.md](REVIEW_FINDINGS.md) for the original issues and [PROJECT_PLAN.md](../PROJECT_PLAN.md) for production acceptance criteria.

## Checks executed

| Area | Result | Scope |
| --- | --- | --- |
| Package/API source | Inspected | Exact flutter_gemma 1.8.3, engine 1.6.4, sherpa C API 1.13.8, async-openai 0.42.0 and compatible Firebase SDK sources |
| Dart formatting | Passed | Project Dart sources, examples, templates and tests; no Flutter execution implied |
| Selected strict Dart analysis | No issues found | Actual pure-Dart router/contracts/coordinator/segmenter/audio FFI source, OpenAI adapter, Firebase credential/response helpers and applicable harnesses, using official Flutter/lints rules |
| Router behavior | 23 groups passed | Original 13 + independent race 5 + revision regression 5; includes local failure during credential preflight, whitespace-only replies and nonfallback unsupported responses |
| Voice coordinator | 13 groups passed | Real coordinator with fake providers/device: fallback, cancellation drainage, owner failure during cancel, silent replacement flush, lifecycle and recoverable input errors |
| Sentence segmentation | 13 groups passed | Abbreviations at every two-delta split, grapheme preservation, code-unit/UTF-8 limits, oversized indivisible clusters, deadlines and cancellation |
| Firebase credentials | 10 groups passed | Actual structural validator, including issuer/audience/subject/expiry, optional nbf, mixed audience types and bounded decoding; authenticity is deliberately not established |
| Firebase response parser | 15 groups passed | Actual firebase_ai 3.2.0 pure-Dart parser and new response guard: known/unknown blocks, finish reasons, safety flags, metadata, supported parts, thought exclusion and text bounds |
| C++ audio bridge compilation | Passed | Complete pinned sherpa header; C++17 with Wall/Wextra/Werror/pedantic |
| Dart/native audio integration | 11 groups passed | Real NativeAudioEngine owner isolates, real C++ bridge, fake sherpa backend; includes nonfinite outputs, bounded transcript copy and lexicon rejection |
| Direct native output sanitizer probe | 5 fault cases passed | Actual bridge/fake upstream under ASan and UBSan; result cleanup and malformed native output paths |
| Native lifecycle soak in fixture | 25 cycles passed | Repeated create/transcribe/synthesize/dispose; observable model/stream/result/audio counters returned to zero |
| Native artifact audit | 19 Python regressions passed | Existing tests plus runtime pins, schema 2, paths/symlinks/aliases, unlisted inputs and thin archives |
| Analyzer isolation probe | Reproduced and corrected | A nested package's intentional type error was hidden by parent exclusions; a local options file exposed invalid_assignment |
| OpenAI Dart FFI worker | 14 cases passed | Actual Dart worker with strict-warning C fake ABI: credentials, Unicode/JSON input bounds, typed failures, cancellation and shared disposal completion |
| OpenAI Rust compilation | Passed | Rust 1.98.1; cargo check --locked --features openai --all-targets |
| OpenAI Rust/HTTP tests | 15 passed | Actual patched SDK and HTTP stack against loopback fixtures; request encoding, errors/refusals, SSE bounds, deadlines, cancellation and FFI ownership |
| OpenAI feature omission | Passed | No-default-features Cargo graph contains only stt_tts_openai; selected graph excludes image/audio/video/realtime/responses SDK features |
| OpenAI Linux release component | Built and loaded | Linux x86_64 shared library, exactly six intended FFI exports and 25 actual create/cancel/destroy cycles |
| OpenAI Rust format/provenance | Passed | Owned source rustfmt check; original patch unchanged; patched vendor tree digest independently rechecked |
| JSON schemas | Parsed | Updated project schemas, including native audit schema 2 and Apple system-link requirements; real artifact manifests remain release work |

Counts describe their own harnesses; they should not be interpreted as distinct real-device scenarios or added to lifecycle-loop counts.

The standalone runtime is official **Dart 3.13.4**, with SDK archive SHA-256 `6487a10df5eab890d746d14a55f4c70bec3c1c0633f51804eb504cbc0fc395bb`. Actual source dependencies included characters 1.4.1, ffi 2.2.0, path 1.9.1, flutter_lints 6.0.0 and lints 6.0.0. Isolated package mappings were used where a pure-Dart module did not need Flutter. No fabricated Flutter SDK API stubs were introduced.

The Gemma worker was additionally inspected/analyzed against the actual pinned Gemma packages. That partial analysis reported five expected unresolved Flutter/dart:ui diagnostics and no other diagnostics. This is **not** a clean full Flutter analysis and is not recorded as one. The full Firebase adapter also still requires its real Flutter/FlutterFire graph; its pure parser/validator tests do not exercise native Auth/App Check subscriptions.

The audio integration probe loads an uninstrumented fake-backend shared library into Dart. It verifies actual FFI structure/call and ownership paths, not real sherpa recognition or VITS synthesis. The separate native process uses sanitizers. LeakSanitizer could not run under the environment's ptrace restriction, so leak detection was disabled for that sanitizer run; ASan/UBSan and explicit fixture counters are reported separately.

The Rust tests use local HTTP/SSE servers, not a cloud account. They include the real SDK and transport, not just mocked Dart errors. Rust binaries, dependency caches and downloaded toolchains are outside the source kit. The Linux component's observed size was 3,765,280 bytes; this is a host-build observation, not a final app-size reduction or a certified distribution artifact.

## Remaining release checks

No complete Flutter plugin application was built, installed or signed for Android/iOS/macOS/Linux/Windows. No real microphone/playback driver, .litertlm inference, real sherpa/ORT model, real cloud account or physical-device timing was exercised. CMake, Ruby/CocoaPods and Gradle scripts were reviewed against their documented contracts, but those interpreters/target toolchains were unavailable. The dormant Dart native-assets hook was formatted, not executed as a Flutter build hook.

Real-device fallback p95, TTFA, WER/CER, RSS, thermal behavior, audio-stop timing and final binary savings remain unmeasured. Failure-to-dispatch tests establish routing independence from old cleanup, not real inference or audible latency.

The strict no-vision criterion still needs reviewed LiteRT native artifacts and final-app evidence. The standard engine's compiled multimodal/accelerator components cannot be assumed absent because supportImage is false. Native audit schema 2 binds the reviewed inventory to runtime identities and bytes, but neither a self-asserted report nor a symbol search alone certifies semantic absence.

The real sherpa C API partial-construction paths need the documented upstream RAII patch/audit and real-model sanitizer tests. The legacy Firebase SDK still lacks controlled HTTP abort, bounds for every raw SSE allocation and immutable token-snapshot binding between preflight and request headers. Its adapter guards, limits and quarantine reduce known failures; strict transport guarantees remain a qualified patch/migration requirement.

## Reproduction

Resolve the selected package/profile independently with the required Flutter SDK, or use an explicit source package configuration for the pure-Dart subset. Every independent adapter/profile now has its own analysis_options.yaml; root-only analysis is insufficient.

From the core package:

```sh
dart run test/brain_router_harness.dart
dart run test/brain_router_race_harness.dart
dart run test/brain_router_revision_harness.dart
dart run test/voice_coordinator_harness.dart
dart run test/sentence_regression_harness.dart
python3 -m unittest discover -s tool -p 'test_audit_native_artifacts.py'
```

Use `tool/run_native_ffi_probe.py` with the complete checksum-verified v1.13.8 header for the audio probe. `tool/native_validation/README.md` supplies both FFI and direct sanitizer commands. The Firebase package includes standalone credential and actual-parser response harnesses. Its README explains their real dependency requirements.

From `packages/stt_tts_openai/native`, with the pinned Rust toolchain:

```sh
cargo check --locked --features openai --all-targets
cargo test --locked --features openai
cargo tree --locked --no-default-features
cargo fmt --package stt_tts_openai --check
cargo build --release --locked --features openai
```

The adapter README documents its separate Dart/fake-ABI probe. Repeat locked feature builds for each supported target, then qualify real-provider behavior, target TLS trust and final bundle composition. Run native-input and final-app audits on actual release artifacts, including cached build paths. Successfully running the local commands above does not replace those release gates.

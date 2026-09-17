# Standalone native ABI and ownership probe

`fake_sherpa.cc` implements the small upstream C API surface used by the actual
bridge. Its allocations have atomic live-owner counters; faults and delays are
injected explicitly by the Dart harness. Generated PCM is overwritten immediately
before native destruction, so an incorrect borrowed-buffer return is observable.

The probe compiles `native/src/stt_tts_audio.cc` unchanged and executes the real
`NativeAudioEngine`, its two persistent isolates, project-ABI structs, FFI calls,
transferable PCM, error mapping, and disposal handshake. It covers eleven behavioral
groups, including 25 complete startup/transcription/synthesis/disposal cycles,
nonfinite generated PCM, oversized or malformed transcript output, and a supplied
missing lexicon alongside a valid espeak resource directory.
The test backend does not load models or link ONNX Runtime. Passing this probe
does not establish real-model accuracy, production binary compatibility, or leak
freedom inside the real sherpa/ONNX implementation.

Use Linux, a C++17 compiler, and the project's resolved Dart dependencies. Obtain
the **complete v1.13.8 header** from its official tagged source and place it at
`<header-root>/sherpa-onnx/c-api/c-api.h`:

[Official v1.13.8 sherpa C API header](https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v1.13.8/sherpa-onnx/c-api/c-api.h)

The helper verifies this exact header checksum before compiling:

```text
2a1b95084be8fd1deb3228fcad2fd3f7f0258b64582f7402281ec174c7b7f4ce
```

From the project root:

```bash
python3 tool/run_native_ffi_probe.py \
  --sherpa-include /absolute/header-root \
  --dart /absolute/dart-sdk/bin/dart
```

For a pure-Dart validation environment without Flutter, pass an explicit package
configuration using `--packages /absolute/package_config.json`. The config must
resolve `stt_tts` to this project's real `lib` directory and include the pinned
`characters 1.4.1`, `ffi 2.2.0`, and `path 1.9.1` source packages. No Flutter
stubs are required for this harness. The helper writes its shared library and
small fixture under `build/native-ffi-probe` by default; `--build-dir` can select
another temporary directory. No test binary belongs in a release artifact.

The shared library is intentionally uninstrumented when loaded into the Dart VM.
Run native sanitizer tests in a separate native process to avoid injecting
instrumentation runtimes into an unrelated host runtime.

`native_output_probe.cc` executes five targeted output/configuration faults against
the same bridge and fake backend in a separate native process. After creating the
fixture with the command above, build and run it with:

```bash
g++ -std=c++17 -O1 -g -pthread -Wall -Wextra -Werror -pedantic \
  -fsanitize=address,undefined -fno-omit-frame-pointer \
  -I native/include -I /absolute/header-root \
  native/src/stt_tts_audio.cc \
  tool/native_validation/fake_sherpa.cc \
  tool/native_validation/native_output_probe.cc \
  -o build/native-ffi-probe/native-output-probe
UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 \
  build/native-ffi-probe/native-output-probe \
  build/native-ffi-probe/model-fixture
```

The review execution used `ASAN_OPTIONS=detect_leaks=0` because LeakSanitizer is
unavailable under this environment's ptrace restrictions. AddressSanitizer,
UndefinedBehaviorSanitizer, and the explicit native owner counters passed; this
does not claim a successful LeakSanitizer run. Enable leak detection in release CI.

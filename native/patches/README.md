# Pinned sherpa C API ownership patch

`sherpa-onnx-1.13.8-owned-results.patch` fixes partial-construction cleanup in the
specific C API paths used by this project. It preserves the C ABI and normal
success results. The source, output and patch SHA-256 digests are recorded in
`sherpa-onnx-1.13.8-provenance.json`.

The unmodified v1.13.8 source allocates ASR/TTS wrapper objects before creating
their implementations, and several result builders allocate an outer object
before fallible nested allocations. Those allocations were not owned during
failure. The patch gives each constructor an immediate `unique_ptr` owner,
gives an ASR result the existing complete result destructor as a scoped deleter,
and immediately attaches token/segment buffers before later allocations. Both
TTS generation overloads retain their object and sample array separately until
the successful return transfers ownership.

Apply this patch before building native audio artifacts:

```sh
python3 tool/apply_sherpa_hardening.py --source /absolute/sherpa-onnx --check
python3 tool/apply_sherpa_hardening.py --source /absolute/sherpa-onnx
```

The helper requires the exact source hash, checks every patch context without
fuzzy matching, verifies the output hash and replaces the one source file
atomically. An already patched file is accepted idempotently. A modified or
different upstream revision is rejected for separate review. The helper does
not download source, rebuild libraries or fabricate an artifact audit report.
Include the patch and resulting source hash in native build provenance.

The reproducible allocation probe compiles the **actual upstream function
bodies** for both model constructors and the ASR result builder, plus the actual
ownership tails of both TTS result overloads, against the complete pinned C
header. Fixture model implementations replace real ONNX inference; a test
allocator injects failure at each allocation boundary. The original source
reproduces leaks in all five paths. The patched source passes 26 injected
allocation failures and successful cleanup across those paths.

```sh
python3 tool/run_sherpa_allocation_probe.py \
  --source-file /absolute/unmodified/c-api.cc \
  --header-root /absolute/header-root
```

The header root contains `sherpa-onnx/c-api/c-api.h`. Both the complete header
and original source must match their recorded digests. The probe creates and
removes its compilation files in temporary storage. `--sanitizers` also enables
ASan/UBSan; its LeakSanitizer setting is disabled because the current execution
environment does not permit that mode. Explicit allocation accounting remains
active.

This is bounded ownership evidence, not a full upstream build or real-model
certification. Model implementation failure paths, memory corruption, native
abort/termination, other C API functions and different compiler/target ABIs
still require native CI. The patch intentionally does not claim to harden
unused online, image, language-identification or other model APIs.

Source: [exact v1.13.8 C API implementation](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.8/sherpa-onnx/c-api/c-api.cc).

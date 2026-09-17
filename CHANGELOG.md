# Changelog

## 1.0.0 — initial source project

- Implement direct sherpa-onnx 1.13.8 C API STT/TTS bindings, persistent native
  owners and explicit RAII cleanup.
- Integrate `flutter_gemma >=1.8.3` with `flutter_gemma_litertlm 1.6.4`,
  `LiteRtLmEngine()` and explicit text `.litertlm` selection.
- Add hybrid routing, warm-local fallback, response epochs, cancellation,
  sentence segmentation and bounded TTS/playback coordination.
- Keep OpenAI and legacy Firebase adapters in independent optional packages
  and application composition profiles.
- Add verified local model imports, manifests, SHA-256 inventories, leases,
  atomic activation, cancellation and recovery.
- Add native Android, iOS, macOS, Windows and Linux device-audio implementations
  and a responsive Flutter example with real model initialization paths.
- Activate platform build integration, source/bootstrap/archive helpers,
  native artifact checks and reproducible CI configuration.
- Correct the binding-generator dependency to ffigen 21 for the mandated
  LiteRT-LM dependency graph; harden the pinned upstream sherpa allocation paths.

See [PROJECT_VALIDATION.md](docs/PROJECT_VALIDATION.md) for executed checks and
remaining native/model/device qualification. This source version has not been
published as a certified native runtime or signed application distribution.

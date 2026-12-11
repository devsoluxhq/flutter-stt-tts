# Agent instructions — stt-tts

Flutter FFI plugin `stt_tts` 1.0.0. It provides offline speech (sherpa-onnx C
API) and local reasoning (LiteRT-LM via `flutter_gemma`), with optional cloud
adapters kept in separate packages.

## Skills

- Read [`.agents/skills/flutter-dependency-and-runtime-standards/SKILL.md`](.agents/skills/flutter-dependency-and-runtime-standards/SKILL.md)
  before any Flutter/Dart SDK, dependency, lockfile, native build-tool or
  official Flutter agent-skill change. It defines the baseline (Flutter 3.50.3+
  stable, bundled Dart 3.14.3+), the protected pins, the upgrade procedure, the
  mandatory verification and the skill-refresh procedure.
- Read [`.agents/skills/flutter-release-and-publishing/SKILL.md`](.agents/skills/flutter-release-and-publishing/SKILL.md)
  before any change to the public repository presentation, a pub.dev upload, a
  publisher transfer, a release tag or a GitHub release. It records the current
  publication hold, the exposure and quality gates, the verified publisher
  `devsolux.com` and the recovery rules.
- Official Flutter skills come from https://github.com/flutter/agent-plugins
  through the client's supported plugin or skill manager. Keep them separate
  from the project-owned skill above.

## Ground rules

- Branching: this repository uses a single branch, `main`. Commit directly to
  `main` in small logical commits. Do not create, push or keep any other local
  or remote branch; remove stray branches after their work is on `main`.
- Keep the package and project version at `1.0.0` (example `1.0.0+1`).
- Keep the nine independent Pub resolution roots. Never add `stt_tts_openai`,
  `stt_tts_firebase_vertexai`, Firebase or other cloud packages to the core or
  the local-only graph. `tool/project.py check` enforces this.
- Do not move the reviewed Gemma, LiteRT-LM, Firebase or ffigen pins, and never
  use `dependency_overrides`.
- Do not run a plain `flutter test` inside the inference dependency graphs. Use
  `python3 tool/test_flutter_contracts.py` and the direct `dart test/*_harness.dart`
  commands in [docs/BUILDING.md](docs/BUILDING.md).
- Native builds are gated on audited native inputs. Never fabricate audit
  reports, checksums or model files, and never bypass the gates.
- Do not commit, push, publish, sign or deploy without the owner's
  authorization.

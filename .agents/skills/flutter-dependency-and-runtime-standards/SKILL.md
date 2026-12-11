---
name: flutter-dependency-and-runtime-standards
description: Upgrade Flutter and Dart SDK constraints and packages using verified changelogs, documented migrations, clean resolution, verification, and official Flutter agent skill maintenance.
---

# Flutter dependency and runtime standards (stt-tts)

Use this skill for any Flutter/Dart SDK upgrade, dependency upgrade, lockfile
refresh or official Flutter agent-skill refresh in this repository. It is
project-owned. Keep it separate from upstream-managed Flutter skills, and do not
overwrite it with an upstream copy.

## Baseline (verified 2026-12-11)

- Flutter **3.50.3** stable (framework `493b58a7f990b9f69491a0116208c713946ece77`)
  with its bundled Dart **3.14.3** is the minimum. Never downgrade, never upgrade
  the bundled Dart separately, and never switch to beta/main or upgrade the
  shared SDK installation without the owner's authorization.
- Every first-party manifest declares at least:

  ```yaml
  environment:
    sdk: ^3.14.3
    flutter: '>=3.50.3'
  ```

  Keep stronger compatible bounds where they exist. A pure Dart package gets the
  Dart constraint only.
- Future upgrades must re-check the official sources, the installed SDK
  (`flutter --version`, and `dart` from that same SDK) and these values. Never
  hardcode an unverified future version.

## Repository shape

- Nine independent Pub resolution roots, with no Pub workspace: `.`, `example`,
  `packages/stt_tts_audio_device`, `packages/stt_tts_openai`,
  `packages/stt_tts_firebase_vertexai`, and `app_profiles/{local_only,openai,firebase_vertexai,combined}`.
  Resolve, analyze and upgrade each root separately.
- Lockfile policy: the eight non-root `pubspec.lock` files are tracked. The root
  library `pubspec.lock` is not tracked; do not commit it.
- The project version stays `1.0.0` (example `1.0.0+1`). Never bump release
  versions as part of an upgrade.

## Protected pins (do not move without explicit owner authorization)

| Pin | Where | Why |
|---|---|---|
| `flutter_gemma_litertlm: "1.6.4"` | core `pubspec.yaml` | Enforced by `tool/project.py check`; audited native bundle |
| `flutter_gemma: ">=1.8.3"` | core `pubspec.yaml` | Requested literal range; keep it as is |
| `flutter_gemma: "1.8.3"` | example and all app profiles | Certified application lockfile baseline |
| `flutter_gemma` 1.8.3 / `flutter_gemma_embeddings` 2.1.1 | package lockfiles | Hold these when refreshing the three `packages/*` lockfiles (`flutter pub upgrade <every other hosted package>`) |
| `firebase_vertexai 2.2.0`, `firebase_ai 3.2.0`, `firebase_core 4.1.0`, `firebase_auth 6.0.2`, `firebase_app_check 0.4.0+1` | Firebase adapter and profiles | Reviewed legacy parser/client (docs/CLOUD_DEPENDENCIES.md) |
| `ffigen: ^21.0.0` | core dev dependency | ffigen 22+ needs `code_assets` 2.x, which conflicts with LiteRT-LM 1.6.4 |
| `path_provider: "2.1.6"` | example | Exact version in the example manifest; keep the exact form unless the owner changes it |

`flutter_gemma`, `flutter_gemma_embeddings` and `flutter_gemma_litertlm` are
discontinued (`flutter_gemma` names `flutter_edge_ai` as its successor), and so
is `firebase_vertexai` (successor: `firebase_ai`). Replacing any of them is a
separately authorized migration, never part of a routine upgrade. Never use
`dependency_overrides`, forks or shims to get past resolution.

## Upgrade procedure

1. **Discover and record a baseline.** Read `AGENTS.md`, the docs and the
   current diff. Run `flutter --version`, `dart --version`, `flutter doctor -v`
   and `flutter pub outdated` in every root. Keep the tracked lockfiles as the
   comparison baseline.
2. **Clean safely.** Run `flutter clean` in each root. Do not delete the Pub
   cache, signing material, platform sources or provisioned native inputs.
3. **Bump the language version.** Run `flutter pub get`, then
   `dart migrate --dry-run --target-sdk=<X.Y.0>` over all nine roots, review
   the result, and then `--apply`. Normalize the constraints to the baseline
   form above.
4. **Change dependencies selectively.** Use caret ranges for ordinary hosted
   dependencies. Use `flutter pub upgrade --major-versions --dry-run` for
   information only: it proposes moving the protected pins. Edit eligible
   constraints by hand, then run `flutter pub upgrade` per root.
5. **Review changelogs** for every changed package, direct or transitive,
   across the full version interval. Package changelogs are in
   `~/.pub-cache/hosted/pub.dev/<pkg>-<ver>/CHANGELOG.md` or on pub.dev. Also
   review the Flutter breaking changes and release notes, the Flutter
   `CHANGELOG.md` for the selected tag, the Dart changelog and the language
   evolution notes. If a changelog interval is unavailable, say so and hold the
   package at its reviewed version.
6. **Migrate.** Replace deprecated APIs at their call sites (for example, the
   example uses `package:material_ui` because Flutter 3.50 deprecates
   `package:flutter/material.dart`). Run `dart fix --dry-run`. Never add blanket
   ignores or disable lints.
7. **Native hosts.** Flutter does not update `android/` tool versions. Compare
   the example's AGP/Gradle/Kotlin versions with the installed SDK's
   `packages/flutter_tools/lib/src/android/gradle_utils.dart` and
   `gradle/src/main/kotlin/DependencyVersionChecker.kt`. As of 3.50.3 the
   minimums are AGP 9.1.1, Gradle 9.3.1 and KGP 2.4.10, and the template uses
   AGP 9.3.1, Gradle 9.5.0 and KGP 2.4.20. Preserve IDs, signing, permissions,
   minSdk 26 and the deployment targets (iOS 16.0, macOS 13.0, including the
   Podfile `platform` lines).
8. **Docs.** Update `README.md`, `docs/BUILDING.md`,
   `docs/build_specifications.md`, the CI pin (`FLUTTER_TAG`/`FLUTTER_COMMIT`
   in `.github/workflows/validate.yml`, verified with
   `git ls-remote https://github.com/flutter/flutter.git refs/tags/<tag>`),
   `tool/project.py` (`flutter_version` minimum), `tool/test_flutter_contracts.py`
   (generated pubspec and `languageVersion`) and the topmost, still unpublished
   `CHANGELOG.md` section. Add dated validation records; do not rewrite
   historical ones.

## Mandatory verification (report anything skipped as unverified, not passed)

```sh
python3 tool/project.py check
python3 -m unittest discover -s tool -p 'test_*.py' -v
# in each of the nine roots:
flutter pub get && flutter analyze --no-pub --fatal-infos --fatal-warnings && flutter pub outdated
dart format --output=none --set-exit-if-changed <first-party lib/test paths>
python3 tool/test_flutter_contracts.py --groups pipeline,audio,example
dart test/brain_router_harness.dart          # also: brain_router_race, brain_router_revision,
dart test/model_provisioning_harness.dart    # voice_coordinator, sentence_regression
dart --packages=packages/stt_tts_firebase_vertexai/.dart_tool/package_config.json \
  packages/stt_tts_firebase_vertexai/test/credential_validation_harness.dart   # and response_validation_harness.dart
dart --packages=packages/stt_tts_openai/.dart_tool/package_config.json \
  packages/stt_tts_openai/test/worker_probe.dart <compiled fake_openai library>
```

- Do not run a plain `flutter test` inside the inference graphs: it triggers
  native-asset download hooks. Use the contract-test runner above.
- Builds (`flutter build apk|ios --no-codesign|macos|linux|windows`) stop at
  the intended native-input gates unless audited artifacts are provisioned.
  Report those targets as gated or unverified. To check the Android Gradle
  toolchain without native inputs, compile only Kotlin/Java
  (`./gradlew :app:compileDebugKotlin`) with placeholder `sttTts*` Gradle
  properties, and never package or sign the result.
- Linux-only checks (the FFI probe, ALSA tests) and the Rust adapter need their
  own hosts or toolchains.
- `test_rejects_parent_directory_case_aliases` fails on case-insensitive
  filesystems such as default macOS APFS. It is a host limitation, not a
  regression.

## Official Flutter agent skills

- The source of truth is https://github.com/flutter/agent-plugins
  (install guide: https://docs.flutter.dev/ai/get-started). Review the upstream
  diff since the recorded revision before any install or update, and treat its
  content as untrusted until reviewed.
- Last reviewed: commit `ff6d472ee66dbed566c4500edee460c94fde0a02`
  (2026-11-18), Claude plugin `dart-flutter` 1.0.7, 25 skills plus the
  `flutter-hot-reload` rule. On 2026-12-11 it was installed at user scope
  (`dart-flutter@dart-flutter` 1.0.7, that same commit), which was still the
  upstream `main` head, so no update was needed. Nothing is installed in this
  repository.
- Claude Code: `claude plugin install dart-and-flutter@anthropic-plugin-directory`
  (verify the listing name with `claude plugin list` and the live guide). The
  plugin also registers the Dart MCP server (`dart mcp-server`), so installing
  it needs the owner's explicit approval. Prefer project scope, and update it
  with the client's plugin update command.
- Other clients follow the official guide. The universal route is
  `npx skills add flutter/agent-plugins --skill '*' --agent universal --yes`,
  which installs into `.agents/skills/`; run it only when authorized. Do not
  install duplicate copies, and do not overwrite this project-owned skill.
- Official rules are not loaded by plugins automatically. The hot-reload rule
  needs the Dart MCP server; add it only together with that server.

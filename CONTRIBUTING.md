# Contributing to stt-tts

Thanks for your interest in the project. This guide covers the local checks a
change has to pass and the rules that keep the native and dependency boundaries
intact. Continuous integration is local-first: the GitHub workflow runs only
when a maintainer starts it manually, so run the checks yourself before you open
a pull request.

## Before you start

- Open an issue first for anything larger than a small fix, so the approach can
  be agreed before you write the code.
- Never attach model weights, native binaries, audit reports from private
  builds, credentials or signing files to an issue or a pull request.

## Toolchain

- Flutter 3.50.3 or later on the stable channel, with its bundled Dart 3.14.3
  or later.
- Python 3.10 or later.
- Platform toolchains only for the targets you change; see
  [docs/BUILDING.md](docs/BUILDING.md).

## Repository layout

The repository has nine independent Pub resolution roots and no Pub workspace:
`.`, `example`, the three packages under `packages/`, and the four application
profiles under `app_profiles/`. Resolve and analyze each root from its own
directory. The core package must never depend on a cloud adapter or SDK;
`tool/project.py check` enforces this.

## Checks

Run these from the repository root:

```sh
python3 tool/project.py check
python3 -m unittest discover -s tool -p 'test_*.py' -v
```

In each of the nine roots that your change touches:

```sh
flutter pub get
flutter analyze --no-pub --fatal-infos --fatal-warnings
```

Format first-party Dart code:

```sh
dart format --output=none --set-exit-if-changed lib test tool example/lib example/test
```

Run the Flutter contract tests and the Dart harnesses:

```sh
python3 tool/test_flutter_contracts.py --groups pipeline,audio,example
dart test/brain_router_harness.dart
dart test/brain_router_race_harness.dart
dart test/brain_router_revision_harness.dart
dart test/voice_coordinator_harness.dart
dart test/sentence_regression_harness.dart
dart test/model_provisioning_harness.dart
```

Do not run a plain `flutter test` in the inference dependency graphs: it
triggers native-asset download hooks. Use the contract-test runner above.
[docs/BUILDING.md](docs/BUILDING.md) lists the adapter, native and Linux-only
checks.

On a case-insensitive file system, such as the macOS default,
`test_rejects_parent_directory_case_aliases` fails. That is a host limitation,
not a regression.

## Rules for changes

- Keep the reviewed dependency pins (`flutter_gemma`, `flutter_gemma_litertlm`,
  the Firebase stack and `ffigen`) unless the change is an agreed migration.
  Never use `dependency_overrides`.
- Never weaken or bypass the native-input gates, and never generate an audit
  report, checksum or model file that was not produced from real inputs.
- Report every check you could not run as unverified, not as passed.
- Update the documentation and `CHANGELOG.md` when the behavior or the setup
  changes.

## Pull requests

Keep each pull request focused on one change. In the description, say what
changed, why, and which of the checks above you ran, with their results.

## License

By contributing, you agree that your contribution is licensed under the
[MIT License](LICENSE) of this project.

---
name: flutter-release-and-publishing
description: Prepare, gate and execute a stt_tts release - GitHub repository presentation, pub.dev publication under the verified publisher devsolux.com, the v-tag and the GitHub release - with exposure, quality, exact-version and recovery checks.
---

# Flutter release and publishing (stt-tts)

Use this skill for any change to the repository's public presentation, any
pub.dev upload, publisher operation, release tag or GitHub release. It is
project-owned and complements
[flutter-dependency-and-runtime-standards](../flutter-dependency-and-runtime-standards/SKILL.md),
which governs SDK and dependency changes.

This skill grants no authority. Every external write (push, visibility change,
upload, publisher transfer, tag, release) needs the owner's explicit
authorization for that specific release, given in the current conversation.
Never treat an earlier authorization or this file as a standing instruction.

## Release identity

| Item | Value |
|---|---|
| Repository | `devsoluxhq/flutter-stt-tts` on github.com, single branch `main` |
| Visibility | Public since 2026-12-11 |
| Publishable package | `stt_tts`, the repository root (FFI plugin; Android, iOS, macOS, Linux, Windows) |
| Version | `1.0.0`; tag `v1.0.0` (annotated) |
| Registry | `https://pub.dev` only; never a custom `PUB_HOSTED_URL` |
| Final owner on pub.dev | Verified publisher **`devsolux.com`** |
| Not published | `example/`, `packages/*` and `app_profiles/*` all keep `publish_to: none` |

## Current state: publication on hold (2026-12-11)

The owner decided to make the repository public and hold the package. The root
pubspec keeps `publish_to: none`. No `v1.0.0` tag or GitHub release exists, and
none may be created before the package is published and transferred. Lifting
the hold needs owner decisions on all of these blockers:

1. **Native qualification.** No target has been built and run with real
   sherpa-onnx 1.13.8, ONNX Runtime and LiteRT-LM artifacts. At least one
   target must build and run the example's recognition, synthesis and
   generation smoke checks before a stable upload.
2. **Distribution model.** Every platform reads its artifacts from inside the
   plugin directory (`native/prebuilt/…`, `<apple>/stt_tts/Frameworks/`). A
   hosted install puts that directory in the Pub cache. The Apple podspec also
   requires `STT_TTS_HOMEPAGE`, `STT_TTS_AUTHOR_NAME` and
   `STT_TTS_AUTHOR_EMAIL` from the environment. Decide on and implement a
   hosted-consumer route before an upload; do not redesign it as part of a
   release.
3. **Discontinued dependencies.** `flutter_gemma` (successor `flutter_edge_ai`)
   and `flutter_gemma_litertlm` are discontinued. See
   `docs/proposals/flutter_edge_ai_migration.md`.
4. **Validator warnings on protected pins.** The `--dry-run` warns that
   `flutter_gemma: ">=1.8.3"` has no upper bound and that
   `flutter_gemma_litertlm: "1.6.4"` allows a single version. Both are
   protected pins; changing them needs owner authorization, and an initial
   release must have zero unresolved validator warnings.

## Gates before any public or external write

1. **Identity.** Use explicit `-R devsoluxhq/flutter-stt-tts` with `gh`. Check
   `git status`, `git ls-remote origin` and that local `main` equals
   `origin/main`.
2. **Exposure.** Scan the full history and the tree. Redact the output and
   never print a secret:

   ```sh
   gitleaks git --log-opts=--all --redact .
   gitleaks dir --redact .
   trivy fs --scanners vuln,secret --skip-dirs build --skip-dirs example/build .
   ```

   Known reviewed false positive: the `AIza…` string in
   `packages/stt_tts_firebase_vertexai/test/credential_validation_{harness,test}.dart`
   is a readable placeholder ("…ExampleOnly…NotReal…"), not a key. Any other
   finding blocks the release. A clean scan is not proof that nothing sensitive
   exists; also grep for home-directory paths, emails and internal hosts.
3. **Workflows.** `.github/workflows/validate.yml` is `workflow_dispatch` only.
   Before a push, tag, release or visibility change, confirm that no workflow
   reacts to `push`, `pull_request`, `release`, `create`, `public` or
   `workflow_run`. Never add automated publishing.
4. **Licensing.** The root `LICENSE` and each `packages/*/LICENSE` are MIT
   (DevSolux). The vendored `async-openai` crate keeps its own notice.
5. **Quality.** Run the mandatory verification in the dependency skill. Report
   anything skipped as unverified, never as passed. The native builds stop at
   the input gates without audited artifacts; that is a known open item, not a
   pass.

## Package contents

`.pubignore` replaces `.gitignore` for Pub in the root directory. Its first
section must stay identical to `.gitignore`; the second excludes
`packages/`, `app_profiles/`, agent and maintainer tooling, `tool/test_*.py`,
`PROJECT_PLAN.md` and `docs/`. The README links to the docs on GitHub, and
Pub warns about a plural `docs` directory. Consumers need `lib/`, the five
platform directories, `cmake/`, `native/`, `tool/` (the build runs
`tool/audit_native_artifacts.py`), `build_templates/` (artifact manifest
schemas) and `example/`. Confirm that relative README links resolve on pub.dev
after an upload. `tool/project.py check` and `doctor` need the full repository
(they require `docs/` and the example); `verify-inputs` and the build-time audit
do not.

Validate the inventory without touching the working tree: create a detached
worktree in a temporary directory, remove `publish_to: none` there, run
`flutter pub get` and `flutter pub publish --dry-run`, and read the complete
file list, not just the exit code. Remove the worktree afterwards.

## Publication procedure (only after the hold is lifted and authorized)

1. **Release commit.** In one reviewed commit on `main`, remove
   `publish_to: none` from the root pubspec only, finalize the `1.0.0` heading
   in `CHANGELOG.md`, and update the README installation section and
   status. Push without force. `RELEASE_SHA` is that commit on `origin/main`.
2. **Preflight.** From a clean detached worktree of `RELEASE_SHA`, run
   `flutter pub publish --dry-run`. Require zero errors and zero warnings,
   and record the upload inventory with SHA-256 hashes outside the repository.
3. **Publisher access.** In the authenticated pub.dev UI, confirm that the
   uploading Google account is an admin of `devsolux.com`. The public
   publisher page cannot prove this.
4. **Name check.** Query `https://pub.dev/api/packages/stt_tts` with
   `Accept: application/vnd.pub.v2+json`, and tell a 404 apart from a lookup
   failure.
5. **Upload.** Run `flutter pub publish` interactively and authenticate in the
   official OAuth flow. Never use `--force`, never suppress warnings, never
   read or delete stored credentials.
6. **Transfer.** Open `https://pub.dev/packages/stt_tts/admin`, choose
   **Transfer to Publisher**, enter exactly `devsolux.com` and confirm. The
   transfer is irreversible. Verify that the package page shows the verified
   publisher and that `https://pub.dev/publishers/devsolux.com/packages` lists
   `stt_tts`.
7. **Archive check.** Read `archive_url` and `archive_sha256` for exactly
   `1.0.0` from `https://pub.dev/api/packages/stt_tts/versions/1.0.0`, download
   that archive, verify its SHA-256, and compare the extracted file hashes with
   the preflight manifest. Pub's own normalizations are expected;
   any other difference blocks the announcement.
8. **Consumer check.** In a temporary Flutter app outside the repository,
   depend on `stt_tts: 1.0.0` (hosted), resolve it, confirm the lockfile
   entry, and analyze a real import and API use.
9. **Tag and release.** Create the annotated tag on the exact commit, then
   push only that tag:

   ```sh
   git tag -a v1.0.0 -m "Initial stable release v1.0.0" <RELEASE_SHA>
   git push origin refs/tags/v1.0.0
   ```

   Confirm that the peeled remote tag equals `RELEASE_SHA`. Then:

   ```sh
   gh release create v1.0.0 -R devsoluxhq/flutter-stt-tts --verify-tag \
     --title "v1.0.0 — Initial Release" --notes-file <notes outside repo> --draft
   gh release edit v1.0.0 -R devsoluxhq/flutter-stt-tts --draft=false \
     --prerelease=false --latest
   ```

10. **Repository metadata.** Set the homepage to
    `https://pub.dev/packages/stt_tts`, and add the pub.dev version and
    publisher badges to the README in the next version, not in a retagged one.

Future versions are published by an authorized `devsolux.com` member with the
same command; there is no further transfer.

## Recovery rules

External systems are not transactional. Before every step, re-query the live
state (GitHub API, pub.dev API) instead of trusting notes.

- Upload timed out or failed: query the exact version before any retry. Never
  re-upload an existing version, bump the version to work around a failure, or
  retract automatically.
- Package published but not transferred: complete only the transfer.
- Transferred to another publisher, or contents that differ from
  `RELEASE_SHA`: stop and report; do not transfer, retract or republish.
- Existing tag or release: reuse a matching tag or draft; never move, delete or
  overwrite a tag or release.
- Visibility: going public is an exposure event. Making the repository private
  again does not undo it.
- Never force-push, rewrite history, rotate credentials or delete remote
  history or logs without separate authorization.

## Do not

- Put a publisher or author field in `pubspec.yaml`; ownership is set through
  pub.dev's publisher administration.
- Store login identities, OAuth data, tokens or private audit evidence in the
  repository.
- Change tracked release files after tagging to record publication results.

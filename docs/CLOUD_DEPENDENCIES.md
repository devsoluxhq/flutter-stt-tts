# Optional cloud dependencies and credential contracts

Project: **stt-tts 1.0.0**, Dart package: **stt_tts**. Dependency evidence was
checked on **2026-09-17** against package registry metadata and distributed
source archives. This document corrects the requested package names, describes
the actual compile-time composition mechanism and states the guarantees that
the supplied adapters can support.

## 1. Correct the dependency model

Dart Pub has no `optional: true` dependency mechanism equivalent to Cargo
features. A package listed under `dependencies` participates in resolution even
when an application never executes its API. A `bool.fromEnvironment` value does
not remove package dependencies or their native plugin registration. Conditional
imports select implementations for supported compilation environments; they
cannot discover whether an arbitrary package happens to be installed. Source
wrappers that import an absent package are therefore unsuitable as optional
dependency detection. [Dart package dependencies](https://dart.dev/tools/pub/dependencies),
[Dart conditional imports](https://dart.dev/language/libraries#conditionally-importing-and-exporting-library-files).

The solution is **separate adapter packages and application dependency graphs**:

| Application profile | Dependencies selected by the application | Result |
|---|---|---|
| Offline | `stt_tts` | Direct sherpa C API audio and LiteRT-LM; no cloud SDK or Rust cloud runtime |
| OpenAI | `stt_tts` plus `stt_tts_openai` | Adds the Rust `async-openai` adapter and its selected HTTP/TLS runtime |
| Legacy Firebase | `stt_tts` plus `stt_tts_firebase_vertexai` | Adds the exact legacy Firebase stack below |
| Both cloud providers | Core plus the two adapters | Both cloud stacks exist in the binary; runtime preference chooses one per turn |
| Future Firebase migration | Core plus a separately qualified modern Firebase adapter | Replaces the legacy Firebase dependency graph after API/native qualification |

The core's `lib/brain.dart` imports no cloud package. The application's
composition root optionally supplies a `CloudBrain`. `allowCloud` is an explicit
runtime permission/preference for an already compiled adapter; its value is not
the compile-time installation mechanism. A genuinely offline application uses a
manifest without cloud adapters and an entrypoint that imports only the core.
Keep a separate application lockfile for each independently resolved flavor.

## 2. Exact baseline and package-name correction

| Component | Verified version or constraint | Placement |
|---|---|---|
| `flutter_gemma` | Literal requested constraint `">=1.8.3"`; certify a lockfile baseline of `1.8.3` | Core pubspec |
| `flutter_gemma_litertlm` | `"1.6.4"` | Core pubspec |
| `async-openai` | Rust crate `0.42.0`, imported as `async_openai` | Optional OpenAI adapter's Cargo.toml |
| `async_openai` as a Pub package | No package at the registry endpoint; HTTP 404 when checked | Never add to pubspec |
| `firebase_vertexai` | `"2.2.0"`, discontinued | Optional legacy Firebase pubspec |
| `firebase_ai` | `"3.2.0"`, pinned legacy implementation | Optional legacy Firebase pubspec |
| `firebase_core` | `"4.1.0"` | Optional legacy Firebase pubspec |
| `firebase_auth` | `"6.0.2"` | Optional legacy Firebase pubspec |
| `firebase_app_check` | `"0.4.0+1"` | Optional legacy Firebase pubspec |

`async-openai` is a Rust library. Its crate supports granular API and TLS
features, which allows the adapter to compile only the selected text API and
HTTP/TLS support. Its declared minimum Rust version is 1.75; the full resolved
dependency graph may require a newer compiler and must be built with a pinned
toolchain. Do not put `async_openai` in the Flutter `pubspec.yaml`.
[Crate documentation](https://docs.rs/async-openai/0.42.0/async_openai/),
[Crate manifest](https://docs.rs/crate/async-openai/0.42.0/source/Cargo.toml),
[Pub registry lookup](https://pub.dev/api/packages/async_openai).

`firebase_vertexai 2.2.0` is discontinued and directly depends on
`firebase_ai ^3.2.0`; its public classes re-export that implementation.
`firebase_ai 4.0.0` is the current version when checked and is outside the legacy
package's allowed range. Do not use `dependency_overrides` to force it into this
graph. The supplied compatibility profile pins the actual 3.2.0 parser/client
reviewed for this plan. [Legacy package metadata](https://pub.dev/api/packages/firebase_vertexai/versions/2.2.0),
[Legacy status and dependency list](https://pub.dev/packages/firebase_vertexai),
[Current Firebase AI metadata](https://pub.dev/api/packages/firebase_ai/versions/4.0.0).

The unbounded Gemma constraint above is retained to match the requested output.
Before publication, set an intentional upper compatibility bound or certify
every newly resolved major version; an application's checked-in lockfile is
what reproduces the tested version today.

## 3. Application manifests

For an offline application in this repository's example directory, the relevant
dependency section is:

```yaml
dependencies:
  flutter:
    sdk: flutter
  stt_tts:
    path: ../
```

For an independently resolved legacy Firebase application in that directory:

```yaml
dependencies:
  flutter:
    sdk: flutter
  stt_tts:
    path: ../
  stt_tts_firebase_vertexai:
    path: ../packages/stt_tts_firebase_vertexai
```

The exact adapter manifest is included at
`packages/stt_tts_firebase_vertexai/pubspec.yaml`. Public publication will replace
its local `stt_tts` path dependency with the certified package version. The
delivered package remains `publish_to: none` while integration release gates are
open. Do not add adapter packages to the offline application's dependencies,
dev dependencies or workspace resolution set and then assume tree shaking
removes their plugin-native costs.

The optional Rust adapter likewise owns its native artifact. Only its opt-in
package/build configuration may enable Cargo's OpenAI feature. The core audio
bridge remains C++/sherpa and does not acquire Cargo, Tokio, HTTP or TLS solely
because a sibling adapter directory exists.

The actual optional crate dependency uses Cargo's feature mechanism:

```toml
[features]
default = []
openai = [
  "dep:async-openai", "dep:futures-util", "dep:reqwest",
  "dep:serde", "dep:serde_json", "dep:tokio"
]

[dependencies.async-openai]
version = "=0.42.0"
optional = true
default-features = false
features = ["rustls", "chat-completion", "middleware"]
```

The complete manifest, including the referenced optional dependencies, is in
`packages/stt_tts_openai/native/Cargo.toml`. The middleware feature supplies an
explicit request executor without retry middleware; it does not enable automatic
cloud retries. The native manifest applies a reviewed source patch to bound
upstream streaming and error-body handling. Follow the OpenAI adapter's
preparation instructions when reproducing that pinned vendor source; the
implementation kit already includes the prepared source, the reviewed
adapter-level Cargo.lock and the Rust 1.98.1 toolchain pin. Preserve that
locked graph for reproduction; review and requalify any dependency update.
Build each supported target with
`cargo build --release --locked --features openai --target <triple>`.

## 4. Credentials and provider semantics

**OpenAI:** Use a server-mediated application gateway or a user's own credential
supplied at runtime, subject to the deployment's supported authentication model.
A developer's long-lived OpenAI secret must not be embedded in the Flutter app,
assets, build defines or a native binary. Do not copy the Firebase token
semantics below into OpenAI requests. Structural preflight checks only presence,
bounded size and permitted formatting; a prefix/regular expression cannot prove
that a key is active, authorized for a model or within quota. An authentication
rejection during generation selects local fallback without another cloud retry.
[OpenAI key safety guidance](https://help.openai.com/en/articles/5112595-best-practices-for-api-key-safety).

**Firebase:** The project API key in `FirebaseOptions` identifies project
configuration; it is not a generic bearer secret. Firebase App Check supplies
app/device attestation, and Firebase Auth supplies an ID token when the
application uses a signed-in identity. The same `FirebaseApp`,
`FirebaseAppCheck` and optional `FirebaseAuth` instances are used for readiness
and request generation. The host activates App Check and configures backend
enforcement before enabling cloud routing. The adapter accepts neither a
service-account JSON file nor a manually substituted Firebase bearer token.
[Firebase App Check for AI Logic](https://firebase.google.com/docs/ai-logic/app-check),
[Firebase project API keys](https://firebase.google.com/docs/projects/api-keys).

The adapter's credential reader obtains SDK-cached tokens, with an asynchronous
75 ms preflight deadline. A late SDK refresh may benefit a subsequent turn but
cannot resume the superseded turn. An app may inject a credential reader backed
by the same SDK instances for testing or a maintained credential cache. It may
not use that seam to claim that unrelated token material authenticates the SDK.
Only one SDK credential refresh may remain pending; subsequent cloud attempts
stay local until it completes. Final disposal observes pending refresh and
subscription work under the router's separate cleanup deadline.

Local checks reject malformed JWT encoding, non-RS256/non-JWT declarations,
expired/near-expiring credentials, future not-before claims, malformed audience
types, a different issuer/audience and a different app or user subject. A
successful readiness ticket expires after one second of monotonic elapsed time.
App Check uses the numeric project audience
`projects/<project-number>`; Firebase Auth ID tokens use the project ID audience.
Signature verification and authorization remain server responsibilities.
The unit tests deliberately include a fabricated signature accepted by the
structural checker to make this distinction executable.
[App Check token verification](https://firebase.google.com/docs/app-check/custom-resource-backend),
[Firebase ID token verification](https://firebase.google.com/docs/auth/admin/verify-id-tokens).

## 5. Failure, streaming and cancellation behavior

The cloud contract yields **incremental visible text**, never accumulated answer
snapshots, PCM, tool calls, images or thought traces. The router revalidates a
provider per turn and keeps the local model ready before offering cloud mode.
Cloud selection is sticky for the turn; it does not retry a failing provider or
oscillate between cloud providers. Availability/authentication failures hand the
same prompt to the local worker. A structured source/reset event tells the
coordinator to invalidate unplayed cloud TTS work and replace the response.
Audio input and native model ownership remain active.

| Provider observation | Safe category | Automatic local fallback |
|---|---|---|
| Missing/malformed key or token | `missingCredentials` / `malformedCredentials` | Yes |
| Provider authentication rejection | `authentication` | Yes |
| Recognized access denial | `permissionDenied` | Yes |
| Network loss / request deadline | `network` / `timeout` | Yes |
| Recognized quota/rate limit | `rateLimited` | Yes |
| Unsupported model, region or unavailable service | `configuration` / `unavailable` | Yes |
| Prematurely ended or empty otherwise understood stream | `protocol` | Yes |
| Explicit safety/recitation refusal | `contentRefused` | No |
| Unknown finish/moderation representation or unrequested output modality | `unsupportedResponse` | No |
| User cancellation or output resource limit | `cancelled` / `resourceLimit` | No |
| Unclassified adapter/programming error | `internal` | No; surface a sanitized failure |

The legacy Firebase SDK throws generic exceptions for some server errors and
does not retain every HTTP status. The wrapper uses typed errors where available
and reports remaining server errors as `unavailable`; it does not parse localized
exception messages to invent a status. A response guard examines prompt and
candidate blocking reasons and every blocked safety rating before accepting
visible text; it never relies on the legacy `.text` getter to classify refusals.
The pinned parser rejects newer enum values with `FormatException` or an SDK
format exception. Those failures and ambiguous terminal reasons are classified
as nonfallback `unsupportedResponse`, because they may encode a policy decision
the old SDK cannot interpret. The same guard rejects tools and nontext data,
checks output bounds before joining text parts, and ignores metadata-only
unblocked prompt feedback. Provider error messages, response bodies, prompts and tokens do not
cross the `BrainException` boundary.
[Firebase response API](https://pub.dev/documentation/firebase_vertexai/2.2.0/firebase_vertexai/GenerateContentResponse-class.html),
[Firebase exception API](https://pub.dev/documentation/firebase_vertexai/2.2.0/firebase_vertexai/VertexAIException.html).

The `<150 ms` objective is measured from **observed failure to dispatch of
generation to an already-ready local worker**. Network failure detection, token
refresh, local prefill, first generated token and first audible PCM are separate
metrics with separate budgets. Model loading, TCP timeout or first audible
output cannot be given a cross-device hard 150 ms guarantee. Cancellation
cleanup is detached from the switch; it must never delay local dispatch.

For legacy Firebase, cancellation closes the wrapper's output and invalidates
the generation epoch immediately. The generation and Auth-state subscription
cancellation futures are observed in the background; cloud reuse is quarantined
while cleanup is pending, and permanently disabled on that adapter instance if
cleanup fails. The final disposal result retains that sanitized failure.
The SDK does not expose a public per-request HTTP abort/close control before
response headers. The reference therefore does **not** claim deterministic
transport teardown, a bound on every raw SSE allocation, or a hard release
guarantee for resources owned by that SDK. Strict versions of those requirements
need a pinned client patch with abort/deadline/event-size controls and dedicated
tests. This legacy client also obtains tokens again while preparing request
headers. Readiness and request generation use the same SDK app/configuration and
observe user changes, but do not provide immutable credential binding across a
concurrent account transition. The host must coordinate account changes with
turn cancellation and backend enforcement; a stricter flavor must capture its
approved headers in the owned transport. No new optional dependency may weaken
the core audio RAII contract.

## 6. Binary boundaries and release checks

Cloud packages perform remote inference and add no local vision model weights.
Their SDKs can nevertheless contain multimodal API types. A text-only request
surface does not prove that every unused API symbol or native dependency is
absent. Audit resolved Pub/Cargo dependencies, platform linked artifacts and
release linker maps for every application flavor. Measure compressed download,
installed native code and separately provisioned model weights independently.

The OpenAI Cargo graph enables only the selected text API and TLS features.
Do not enable `full`, `image`, `audio`, `video`, `realtime`, or local image
generation packages. Firebase's legacy 3.2.0 implementation is predominantly
the remote API client but still brings Firebase Core/Auth/App Check native
dependencies; later Firebase AI releases must be audited independently.
Unreferenced Dart API classes do not justify claiming a fixed binary saving.

For each independently resolved application profile, CI must:

1. Resolve dependencies and record lockfiles and artifact hashes.
2. Compile and analyze without any sibling cloud adapter present in the offline
   dependency graph; inspect `.flutter-plugins-dependencies` and the installed
   release binary to prove exclusion.
3. Confirm platform support. The legacy Firebase adapter is Android/iOS/macOS
   only in the full local voice product; Windows/Linux stay local or use the
   separately qualified OpenAI adapter.
4. Exercise missing credentials, stale credentials, invalid identity, denied
   authorization, offline start, dropped connection, no first token, stalled
   stream and mid-sentence failure with fake/local transports.
5. Assert one local switch, no stale cloud delta/PCM after the reset boundary,
   bounded output, no retry storm, no provider content in diagnostic errors and
   disposal during incomplete credential/network work.
6. Qualify the legacy Firebase cancellation/client patch and account-transition
   behavior before advertising deterministic native/network teardown or immutable
   request identity for that optional flavor. Run the supplied parser regressions
   against the actual pinned SDK, including newly introduced moderation values;
   unsupported representations must never trigger automatic local retry.

For migration, use a separate modern Firebase adapter profile and follow the
provider's migration guidance; retain the legacy profile only where compatibility
requires it. No public-cloud generation or authentication requests were made
while producing this plan. [Firebase migration guide](https://firebase.google.com/docs/ai-logic/migrate-to-latest-sdk).

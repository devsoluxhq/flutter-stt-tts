# stt_tts_firebase_vertexai 1.0.0

Optional compatibility adapter for the requested `firebase_vertexai` package.
It implements `CloudBrain` from `package:stt_tts/brain.dart`. Add this package
only to a Firebase application profile; an offline application's dependency
graph contains neither this adapter nor any Firebase package.

The reviewed pair is `firebase_vertexai 2.2.0` with `firebase_ai 3.2.0`.
`firebase_vertexai` is discontinued and re-exports the Firebase AI 3.x API.
New applications should migrate to a separately qualified `firebase_ai` adapter.
The legacy and `firebase_ai 4.x` profiles cannot resolve in the same dependency
graph. See [CLOUD_DEPENDENCIES.md](../../docs/CLOUD_DEPENDENCIES.md).

## Application composition

Create and activate Firebase and App Check once in the host application's
Flutter root isolate, using its own project configuration. If the application
requires signed-in users, establish that session before cloud selection.
Pass the same instances into this adapter:

```dart
import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:stt_tts_firebase_vertexai/stt_tts_firebase_vertexai.dart';

FirebaseVertexAiBrain makeFirebaseBrain({
  required FirebaseApp app,
  required String approvedModelName,
}) {
  return FirebaseVertexAiBrain(
    app: app,
    appCheck: FirebaseAppCheck.instanceFor(app: app),
    auth: FirebaseAuth.instanceFor(app: app),
    modelName: approvedModelName,
    requireSignedInUser: true,
  );
}
```

Pass the returned object to the core router's optional cloud provider and
explicitly enable cloud routing after applying the host's privacy preferences.
The model name is a required deployment choice; this reference does not depend
on an unqualified cloud model alias remaining available.

## Session contract

`validateCredentials()` examines Firebase project configuration, checks that
the SDK instances belong to the same app, and asks those SDKs for their current
App Check and optional Firebase Auth ID tokens. It bounds the wait at 75 ms.
Timed-out SDK credential refreshes remain tracked, and another cloud preflight
is refused while one is still pending. This prevents offline retry storms.
It checks JWT syntax, algorithm/type declarations, expiration, optional
not-before claims, issuer, audience and app/user subject. A custom
`FirebaseCredentialReader` may use a
cache maintained from these exact SDK instances; it must not return unrelated
bearer credentials. An absent, malformed or unavailable credential immediately
makes local routing eligible.

These checks establish plausibility only. The Firebase service verifies token
signatures, authorization, quota and revocation. Firebase's project API key is
public configuration, not a secret bearer credential. The SDK obtains and
attaches tokens through the supplied App Check/Auth instances when it sends the
request. This adapter never accepts service-account credentials, logs tokens or
copies SDK exception messages into application-facing failures.

The successful readiness ticket is valid for one generation started within one
second, measured with a monotonic clock. The adapter compares app identity and
configuration, including cached legacy SDK instances, and observes Auth state
changes while generating. An observed user change cancels the delivery path.
Request bodies and requested response modalities contain text only; generation
is capped at 256 output tokens by default and the adapter accepts no more than
8,192 visible text characters. It checks each part before joining visible text,
excludes thought parts, and rejects unexpected tools or data modalities.

Explicit prompt/candidate policy blocks, recitation, and blocked safety ratings
become `contentRefused`. Unknown finish reasons or parser representations become
`unsupportedResponse`. Both terminate the turn without retrying the prompt
locally. This matters for the legacy SDK: newer moderation reason strings can
throw a generic `FormatException` before the wrapper receives a response. Such
an error cannot safely be classified as a connectivity failure. Unblocked
metadata-only prompt feedback is accepted; it is not itself a refusal.

The SDK supports Android, iOS and macOS within the full local voice pipeline's
scope. Linux, Windows and Web return unavailable and stay local. FlutterFire
calls use asynchronous I/O on the root isolate; no native audio callback or
local inference worker executes Firebase code.

## Cancellation limits and release gate

The adapter invalidates the generation epoch and closes its output immediately.
It returns both SDK subscriptions' cancellation futures for bounded cleanup and
quarantines cloud reuse while that cleanup is pending. Failed cleanup permanently
quarantines this adapter instance; explicit disposal reports the failure. The router must start
local fallback without awaiting it. In-flight SDK requests can nevertheless
remain alive before response headers: the pinned SDK has no public per-request
HTTP abort/client-disposal API. It also rereads tokens when creating headers, so
preflight is not an immutable snapshot of the credentials ultimately attached.
The host must coordinate account changes with cancellation and enforce its Auth
and App Check requirements on the backend. An application must not claim hard
transport abort, immutable request identity, or deterministic network-resource
release for this legacy flavor.

For a release that requires deterministic transport teardown, qualify a pinned
SDK patch exposing an owned cancellable HTTP client and capture approved token
headers consistently with per-turn identity; run stalled-connect, stalled-header,
identity-transition and partial-body cancellation tests. Its internal SSE decoding
also lacks a configurable raw event-size limit; the adapter's text cap does not
bound every allocation inside that SDK. These are explicit legacy integration
gates, not guarantees established by the reference wrapper.

No authentication requests or billable inference calls were made to validate
this reference. The credential tests use fabricated, non-authentic JWTs to
verify local syntax/claim checks and their limitations. The response tests run
the actual pinned Firebase AI 3.2.0 JSON parser and response guard. They cover
modern unknown moderation values, blocked ratings, incremental text, thought
filtering, unsupported modalities, output limits, and terminal handling. The
guard's deliberate internal imports are restricted to that exact SDK baseline;
they must be requalified when the SDK changes. Full Flutter adapter and native
Firebase tests still require the Flutter SDK and configured device/emulator CI.

# Local voice example

This Material 3 Flutter app runs the real local speech-to-text → local reasoning
→ text-to-speech pipeline. It imports and verifies your model files, opens the
device microphone/speaker, shows the transcript and incremental reply, and
plays synthesized speech. It contains no bundled model, invented response,
cloud credential, or network model downloader.

The default example depends only on the core, `stt_tts_audio_device`, and the
official `path_provider` plugin. It pins the inspected `flutter_gemma 1.8.3`
application baseline. Optional cloud applications are composed independently
under `../app_profiles/`; adding a runtime flag here does not install a provider.

![Actual Flutter rendering of the initial example screen](../docs/images/example-initial-screen.png)

This image was rendered from the real example widgets in Flutter tests before
model initialization; it is not evidence of native inference or device playback.

## Before running

Follow [BUILDING.md](../docs/BUILDING.md) for Flutter, native inference inputs,
platform toolchains, binary-audit configuration, and host permissions. The
repository does not bypass those native build gates for this example. A valid
speech bridge and LiteRT runtime must be present before the real app can run.

The native host directories are generated with the official Flutter tool. If
they are not present, run this command from the project root:

```sh
python3 tool/project.py bootstrap-example --flutter /absolute/path/to/flutter/bin/flutter
```

Use `--platforms=linux`, for example, to generate only one host. The helper
preserves this authored pubspec, Dart source, tests, and README and applies the
required microphone permissions and deployment targets to generated hosts.

After configuring the audited native inputs described in BUILDING.md:

```sh
cd example
flutter pub get
flutter analyze --no-pub
flutter run -d linux
```

Choose the actual connected device ID for another platform. The full native
voice app targets Android, iOS, macOS, Linux, and Windows; it does not target Web.

## Prepare three model folders

Each source folder needs real model files and a `manifest.json`. The three
manifests must have different bundle IDs and describe these roles:

| Folder | Supported example models | Required files |
|---|---|---|
| Speech recognition | Whisper ONNX, offline Zipformer transducer or CTC | The selected encoder/decoder/joiner or model, plus tokens; mono 16 kHz |
| Voice | VITS or Piper ONNX | Model, tokens, and the required lexicon or complete `espeak-ng-data` resource directory |
| Reasoning | Qualified Gemma 4 or Qwen3 text model | A compatible `.litertlm` file; declared CPU backend and at least 1,024 context tokens |

Models with another explicitly certified text family can use the core
conversion API with an explicit `ModelType`; this simple UI uses the two
manifest families above. The example uses CPU inference, two speech threads,
up to 2,048 context tokens, and up to 256 generated output tokens. Its ASR
language setting is English. Choose compatible speech models or customize the
conversion settings in `lib/runtime_session.dart` for the target language.

Generate manifests from actual files with `tool/create_model_manifest.py`,
using `--help` to see every supported role and metadata field. For example,
from the project root, a Whisper inventory has this command shape:

```sh
python3 tool/create_model_manifest.py \
  --source /absolute/path/to/whisper-folder \
  --bundle-id my-whisper-model \
  --engine sherpa-onnx-c-api --family whisper \
  --license "$MODEL_LICENSE" --language en --backend cpu \
  --sample-rate 16000 \
  --file encoder=encoder.onnx \
  --file decoder=decoder.onnx \
  --file tokens=tokens.txt
```

Set `MODEL_LICENSE` to the actual license identifier or source reference and
use the real filenames in the bundle. Large-v3-family Whisper models may need
`--feature-dim 128`; select it from the model's documented input contract.
Use `--phonemizer espeak-ng-data` for a voice requiring that full resource tree.
For an LLM, choose `--engine litertlm`, the matching family, a qualified
`--context-tokens` value, `--text-only`, and `--file model=<actual-name>.litertlm`.
The tool calculates file sizes and SHA-256 hashes; it does not invent them.

Manifest checks establish file integrity relative to the supplied metadata.
They do not establish source authenticity, licensing rights, or runtime/model
compatibility. Obtain the models and their manifests from sources you trust.
Do not use symbolic links or place import sources inside the managed store.

Desktop folders can be entered directly. On a sandboxed mobile host, first put
the model folders in a location the application can actually read using the
platform's supported development/import mechanism. A desktop path typed into an
Android or iOS device is not accessible there. This developer example uses
explicit paths instead of claiming a universal cross-platform folder picker.

## Use the app

1. Enter the three absolute folder paths and select **Load models**. The app
   verifies and copies files into `Application Support/model-bundles`, with work
   performed outside the UI isolate. A first import can take several minutes
   for large models and requires space for both source and managed copies.
2. Allow microphone access when the operating system asks. Initialization opens
   an audio device but does not start recording.
3. The app runs three real checks before activating the set: recognition of one
   second of silent PCM, synthesis of a short phrase, and local generation of a
   brief greeting. It also checks that the TTS runtime sample rate matches the
   voice manifest. The checks are not displayed as a conversation or played.
   Silence may correctly transcribe to an empty string. They establish execution,
   not speech accuracy, naturalness, performance, or final device certification.
4. Select **Start recording**, speak, then **Finish and send**. Capture is capped
   at 30 seconds in the native adapter and stops automatically in the UI.
5. Read the transcript and streamed reply while synthesized speech plays.
   **Cancel** stops the turn. **Unload models** releases the model owners and
   device before permitting another import.

Recording and playback are half duplex. The app prevents a new recording while
a response or cancellation is active. Backgrounding the app cancels recording
and active generation; returning to the app does not restart the microphone.
Loading can continue without capture while a permission dialog or another app
temporarily makes the UI inactive. Cancel during loading is cooperative: a
native initialization already in progress must finish or fail before its owner
can be safely cleaned up.

Transcripts and responses exist in the current screen's memory. They are not
written to disk or logs. Error messages omit private paths, prompt text, model
contents, and provider/native exception payloads. The app does not request an
internet connection for inference.

## Ownership and recovery

The app holds all three model leases for the entire voice session. After the
real checks succeed, `activateAll` commits one activation snapshot atomically.
A cancelled or failed smoke check preserves the previous active set. The app
does not delete source model files or replace/delete an active leased model.

An initialization failure after native acquisition begins does not expose
sufficient evidence to prove that every nested owner was released. In that
case, the app conservatively retains the store and model leases and disables
reinitialization until process restart. It applies the same policy when disposal
fails or `cleanupComplete` is false. The restart message is deliberate; a caught
exception is not proof that mapped model files are safe to replace. Validation
and provisioning failures before native initialization remain correctable in
the same process.

Successful shutdown drains the brain, closes the audio device, releases leases,
then closes the store. Flutter widget disposal cannot synchronously wait for
native teardown, so the controller starts and observes asynchronous close work.
Normal app code can explicitly await `controller.close()` before navigation or
controlled shutdown. An operating-system process kill remains outside that
graceful-shutdown contract.

## Tests

`test/voice_example_controller_test.dart` uses injected session fakes to verify
duplicate-action prevention, cancellation during capture startup, response
replacement, stale output rejection, lifecycle behavior, the capture limit,
initialization quarantine, and shutdown ownership. Widget tests exercise the
real Material UI at mobile width and the model-form validation. Fakes are confined
to tests; the application factory always opens actual local inference/audio.

With fully provisioned native runtime build hooks, run:

```sh
flutter test
```

Flutter discovers native build hooks from the complete dependency graph even
when a particular test does not instantiate an inference engine. A test run
blocked by missing or unapproved native artifacts must not be reported as a
passing real-model integration test. Source-isolated Flutter controller/widget
checks are separately identified in the project's validation report.

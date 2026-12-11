# Native audio device for stt-tts

`stt_tts_audio_device 1.0.0` supplies real operating-system microphone capture and
PCM playback for the core package's `PcmPlayback` contract. It links no speech,
vision, image-generation, or third-party audio SDK. The Flutter example composes
this optional host package with the offline brain; headless core users do not
need to install it.

```dart
import 'dart:typed_data';
import 'package:stt_tts_audio_device/stt_tts_audio_device.dart';

Future<Float32List> recordUtterance(Future<void> releasePushToTalk) async {
  final device = await NativeAudioDevice.open();
  try {
    await device.startRecording(maxDuration: const Duration(seconds: 30));
    await releasePushToTalk;
    return await device.stopRecording();
  } finally {
    await device.dispose();
  }
}
```

For a voice feature, keep one device open for its lifetime and pass that instance
as `LocalVoiceBrain.initialize(playback: device, ...)`. Stop recording before
starting the voice turn. For barge-in, await the current brain's `cancel()` before
starting capture. Dispose the brain before disposing its audio device. A recorded
empty utterance is valid at the device boundary; the host should skip ASR when no
samples were captured.

## Contract and bounds

- Capture returns **mono float32 at 16,000 Hz**, normalized to `[-1, 1]`, with at
  most 480000 samples. `maxDuration` must be greater than zero and at most 30 s.
  Native capture automatically stops collecting at the sample/time limit while
  retaining the capped recording for `stopRecording()`. `isRecording` describes
  the outstanding Dart recording lease, so it remains true until stop/cancel
  acknowledges. The example also owns a 30 s UI timer.
- One capture or one playback is admitted at a time. Playback chunks are mono,
  finite, at the declared 8000–192000 Hz rate, with at most one second of samples.
  The coordinator's default 250 ms chunks fit this contract. The Dart boundary
  takes an owned snapshot and saturates finite synthesis/resampling overshoot;
  NaN and infinity are rejected.
- `play` completes after the operating-system playback consumer acknowledges the
  chunk, or after `stop` flushes it. It does not return immediately after an
  unbounded enqueue. Only one play call can be outstanding.
- `stop` fences old callbacks, discards pending playback, settles the old play,
  and then acknowledges. It preserves the native audio session and any capture
  lease. Old completion callbacks cannot complete a later play request.
- Native capture, conversion, writes and device polling run off Flutter's UI
  thread. StandardMessageCodec transfers **bounded owned buffers**, not dangling
  pointers or an end-to-end zero-copy claim. The Apple tap has eight preallocated
  input buffers; pool exhaustion/lock contention fails that recording explicitly
  instead of silently dropping audio or allocating an unbounded queue.
- Dispose is asynchronous and idempotent. `cleanupComplete` reports acknowledged
  native closure separately from terminal Dart state. Failed native disposal
  retains the singleton ownership guard. An invalid native `open` response whose
  cleanup also fails poisons the guard; recreating the Flutter engine is the
  recovery boundary. Permission denial does not poison the guard and can retry.

Playback acknowledgements are OS buffer/driver observations, not a laboratory
measurement of acoustic silence. Device/Bluetooth output latency, scheduling,
audio focus, permission prompts and driver stalls require device testing. No
hardware latency measurement or universal driver-cleanup guarantee is claimed.

## Implemented system backends

| Platform | Capture | Playback acknowledgement | Host requirements |
|---|---|---|---|
| Android API 26+ | `AudioRecord`, PCM16 mono 16 kHz, normalized on its capture thread | `AudioTrack` float writes are nonblocking; playback-head progress is polled on the control thread | `RECORD_AUDIO`; an attached foreground Activity for first permission request; audio focus |
| iOS 15+ | `AVAudioEngine` input tap at actual hardware format; bounded worker conversion to mono 16 kHz | `AVAudioPlayerNode` `.dataPlayedBack`, with a separate control-queue stop | `NSMicrophoneUsageDescription`; microphone permission |
| macOS 12+ | Same bounded AVAudioEngine conversion | Same player completion/flush contract | `NSMicrophoneUsageDescription`; sandbox `com.apple.security.device.audio-input` entitlement |
| Windows x64 | System WinMM `waveIn`, converted PCM16 mono 16 kHz | `waveOut` `WHDR_DONE` or reset/flush | OS microphone privacy/device access |
| Linux x64/arm64 | ALSA default PCM with its configured system conversion | ALSA device drain or drop/flush | ALSA development headers and a usable default input/output device |

The speech/model runtime can impose stricter platform minimums than this device
package. The first mobile hardware qualification targets Android arm64 and Apple
Silicon. See [desktop implementation notes](native/README.md) for Linux/Windows
polling bounds and exceptional failed-driver ownership handling.

Android API 31+ requests the smallest supported AudioTrack start threshold. On
older Android, a chunk shorter than the driver threshold receives a bounded
silent tail so it can start and drain instead of hanging indefinitely. Its play
future includes consumption of that tail. Hardware thresholds above one second
are rejected; normal driver latency still requires physical-device measurement.

The iOS and macOS Swift sources intentionally contain the same implementation
with conditional Flutter imports; keep the two files byte-identical. iOS uses a
`.playAndRecord` audio session with speaker output; Bluetooth route selection,
device selection, acoustic echo cancellation, background recording, full-duplex
conversation and automatic device-change recovery are outside this first host
adapter. Audio interruptions/focus loss fail active work so the feature can stop
and reinitialize explicitly.

## Host permission setup

The Android plugin manifest contributes:

```xml
<uses-permission android:name="android.permission.RECORD_AUDIO" />
```

Both Apple hosts require an Info.plist entry with a clear app-specific purpose:

```xml
<key>NSMicrophoneUsageDescription</key>
<string>Record speech for the on-device voice assistant.</string>
```

Sandboxed macOS hosts also require the following in debug and release entitlements:

```xml
<key>com.apple.security.device.audio-input</key>
<true/>
```

The project bootstrap tool adds these host entries. The package checks for an
Apple usage description before invoking the permission API. On desktop, OS
privacy/sandbox settings can require user action outside the application.

## Native method channel

The single channel is `stt_tts_audio_device`. Native implementations accept these
StandardMessageCodec requests; no event channel or token/audio callback crosses
the Dart/native boundary.

| Method | Arguments | Completion |
|---|---|---|
| `open` | none | `{captureSampleRate: 16000, maxPlaybackSamples: 192000}` after permission/session setup |
| `startRecording` | `{maxSamples: int}` | capture started |
| `stopRecording` | none | owned `Float32List`, including any auto-capped recording |
| `cancelRecording` | none | native capture drained and discarded |
| `play` | `{requestId: int, sampleRate: int, samples: Float32List}` | actual consumption or acknowledged flush |
| `stop` | none | prior playback settled and queue flushed; session retained |
| `dispose` | none | capture/playback owners and device session closed |

Native errors are sanitized into `AudioDeviceException`; raw platform messages
are not exposed in its string representation. Unknown platforms surface
`unsupportedPlatform`. Failed input/device acquisition is distinct from busy
state, playback failure, capture failure and cleanup failure.

## Validation and release status

`test/native_audio_device_test.dart` tests the real Flutter MethodChannel wrapper
with a fake channel endpoint. It covers ownership, permission retry, capture/start
ordering, half duplex, PCM bounds and saturation, pending playback, flush gates,
sample snapshots, malformed native results and disposal ordering. All **15 cases
passed under Flutter 3.50.3 / Dart 3.14.3** (previously under Flutter 3.47.2 / Dart 3.13.2), using the project's actual source
mapped into the minimal Flutter contract-test graph. This graph does not invoke
inference runtime download hooks or replace project implementations. Native
desktop actor tests are separate. These tests do not establish
microphone/speaker hardware behavior.

Before shipping, compile and run the example on every advertised OS: grant/deny
and revoke microphone permission; verify real 16 kHz output and capture duration;
record silence and speech; exercise 22.05/24/48 kHz voices; stop during every chunk;
repeat at least 1000 capture/play/cancel/dispose cycles; unplug/replug devices;
interrupt audio focus and background the app; inspect native memory and thread
lifetimes; measure actual capture gaps and output latency. Android/Apple native
compilation and physical-device execution are not represented as passed by the
source-level and fake-channel checks.

Primary API references:
[Android AudioTrack](https://developer.android.com/reference/android/media/AudioTrack),
[Apple AVAudioPlayerNode](https://developer.apple.com/documentation/avfaudio/avaudioplayernode),
[Flutter platform-channel types](https://docs.flutter.dev/platform-integration/platform-channels).

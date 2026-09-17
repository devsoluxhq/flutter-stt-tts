# Desktop device implementations

The desktop plugins implement the same method-channel contract as the mobile
audio device. Linux uses ALSA's default PCM devices; Windows uses WinMM
`waveIn`/`waveOut` through `WAVE_MAPPER`. No speech, vision, or third-party audio
processing SDK is linked.

- Capture requests signed PCM16, mono, 16 kHz from the system conversion layer.
  ALSA enables its plug resampler and channel conversion; Windows uses the normal
  mapped format path. Unsupported formats fail explicitly. The actor normalizes
  PCM16 into float32 without relabeling a different sample rate.
- Capture buffers are bounded; recording retains at most 480000 samples. At the
  cap the microphone stops, and `stopRecording` returns the retained samples.
  Manual stop drains a bounded final device tail; Windows includes its partially
  filled final capture header rather than discarding the last speech sounds.
  A stalled device fails after its recording duration plus 250 ms.
- Playback accepts one mono float chunk of at most one second, at its stated
  8000–192000 Hz rate. Finite samples are saturated to the PCM16 output range.
  Completion follows ALSA drain or WinMM `WHDR_DONE`. Playback stalls fail after
  chunk duration plus two seconds. These are responsiveness bounds, not hard
  real-time guarantees about operating-system driver calls.
- `stop` flushes the device, settles the active play, and acknowledges in that
  order. A failed flush returns `playbackFailed`; it does not claim silence.
  Session handles remain available for subsequent playback.
- Disposal propagates a system close failure as `deviceUnavailable`; an
  unsuccessful close is never reported as completed resource release.
- Every device call executes on an owning native thread. Driver callbacks do not
  invoke Flutter; the worker polls bounded buffers every 5 ms. Replies use GLib
  sources or a private Windows message-only window on the platform thread.
- Explicit `dispose` cleans up asynchronously. Engine detachment closes the
  dispatch gate before joining the owner, so it cannot deliver a reply through a
  deleted plugin. Detachment may wait for an in-progress operating-system call.
- The command queue has four slots and each platform admits at most eight
  outstanding replies. Only one playback is active. There is no unbounded PCM
  producer or native callback queue.

Linux requires `pkg-config`, ALSA development headers (`libasound2-dev` on Debian
families), a working default input/output configuration, and microphone access
under the application's sandbox. Flutter's Linux GTK development dependencies
are also required. The source is architecture-neutral for Linux x64/arm64.
Windows targets x64 and links the system `winmm` library. Microphone privacy,
unplugged devices, unavailable conversion formats, and denied sandbox access
surface as typed platform errors. There is no device chooser or automatic route
change recovery in this first implementation.

On an unrecoverable WinMM driver failure that refuses buffer return even after
reset/close, the bounded client allocation is quarantined during final teardown
instead of freeing memory still referenced by that driver. This exceptional path
is not reported as successful playback/flush. Application restart may be required
after a broken device driver; normal paths release every buffer and handle.

Run the portable actor/ownership/PCM tests from the package root:

```sh
g++ -std=c++17 -O1 -g -pthread -Wall -Wextra -Werror -pedantic \
  -fsanitize=address,undefined -fno-omit-frame-pointer \
  test/native/desktop_audio_core_test.cc -o /tmp/stt_tts_device_test
/tmp/stt_tts_device_test
```

The nine portable groups exercise finite conversion, saturation, sample bounds,
capture retention, consumption acknowledgement, flush ordering/failure, worker
thread separation, final capture drainage, disposal including failed system close,
and reopening with a fake device. They do not prove
ALSA/WinMM hardware behavior, platform plugin compilation, Windows driver cleanup,
or microphone permissions. Build and run the example on real Linux and Windows
machines before certifying those platforms. Resampling belongs to the system
backend and is covered by that device integration gate, not by the fake test.

The Linux backend also has three integration groups using the real `libasound`
runtime and its null PCM plugin: capture setup/read/stop, drain at five sample
rates, and flush/close/reopen. Run them with installed ALSA development packages:

```sh
g++ -std=c++17 -O1 -pthread -Wall -Wextra -Werror \
  $(pkg-config --cflags alsa) test/native/alsa_backend_test.cc \
  $(pkg-config --libs alsa) -o /tmp/stt_tts_alsa_test
ALSA_CONFIG_PATH="$PWD/test/native/alsa-null.conf" /tmp/stt_tts_alsa_test
```

Those groups passed against the host's actual ALSA library using official Ubuntu
1.2.11 development headers. They validate native API/state sequencing, including
drain completion, and do not exercise hardware, resampler quality, GTK/Flutter
plugin linking, or Windows APIs.

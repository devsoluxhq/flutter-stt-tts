#ifndef STT_TTS_ALSA_BACKEND_H_
#define STT_TTS_ALSA_BACKEND_H_
#include <alsa/asoundlib.h>
#include <cerrno>
#include "../native/desktop_audio_core.h"

namespace stt_tts_device {
class AlsaBackend final : public Backend {
 public:
  ~AlsaBackend() override { Close(); }
  void Open() override {
    if (snd_pcm_open(&capture_, "default", SND_PCM_STREAM_CAPTURE,
                     SND_PCM_NONBLOCK) < 0 ||
        snd_pcm_open(&playback_, "default", SND_PCM_STREAM_PLAYBACK,
                     SND_PCM_NONBLOCK) < 0) {
      Close();
      throw DeviceError("deviceUnavailable", "Cannot open default ALSA input/output devices.");
    }
    // ALSA's plug layer performs rate/channel conversion. A missing converter
    // or unsupported device fails initialization instead of mislabeling audio.
    if (snd_pcm_set_params(capture_, SND_PCM_FORMAT_S16,
                           SND_PCM_ACCESS_RW_INTERLEAVED, 1, kCaptureRate,
                           1, 100000) < 0) {
      Close();
      throw DeviceError("deviceUnavailable", "ALSA cannot supply 16 kHz mono PCM capture.");
    }
    ConfigurePlayback(kCaptureRate);
  }
  void StartCapture() override {
    if (snd_pcm_prepare(capture_) < 0 || snd_pcm_start(capture_) < 0) {
      throw DeviceError("captureFailed", "Cannot start ALSA microphone capture.");
    }
  }
  size_t ReadCapture(int16_t* samples, size_t capacity) override {
    const auto count = snd_pcm_readi(capture_, samples, capacity);
    if (count == -EAGAIN || count == -EINTR) return 0;
    if (count < 0) {
      throw DeviceError("captureFailed", "ALSA capture lost data or disconnected.");
    }
    return static_cast<size_t>(count);
  }
  void StopCapture() noexcept override {
    if (capture_) snd_pcm_drop(capture_);
  }
  void BeginPlayback(std::vector<int16_t> samples, int rate) override {
    if (rate != rate_) ConfigurePlayback(rate);
    if (snd_pcm_prepare(playback_) < 0) {
      throw DeviceError("playbackFailed", "Cannot prepare ALSA playback.");
    }
    samples_ = std::move(samples);
    written_ = 0;
    playing_ = true;
  }
  bool PumpPlayback() override {
    for (int batch = 0; batch < 4 && written_ < samples_.size(); ++batch) {
      const size_t remaining = std::min<size_t>(1024, samples_.size() - written_);
      const auto count = snd_pcm_writei(playback_, samples_.data() + written_, remaining);
      if (count == -EAGAIN || count == -EINTR || count == 0) return false;
      if (count < 0) throw DeviceError("playbackFailed", "ALSA output underrun or device loss.");
      written_ += static_cast<size_t>(count);
    }
    if (written_ < samples_.size()) return false;
    const int status = snd_pcm_drain(playback_);
    if (status == -EAGAIN || status == -EINTR) return false;
    if (status < 0) throw DeviceError("playbackFailed", "ALSA playback drain failed.");
    samples_.clear();
    playing_ = false;
    return true;
  }
  void FlushPlayback() override {
    if (playing_ && playback_ && snd_pcm_drop(playback_) < 0) {
      throw DeviceError("playbackFailed", "ALSA did not acknowledge output flush.");
    }
    samples_.clear();
    written_ = 0;
    playing_ = false;
  }
  bool Close() noexcept override {
    StopCapture();
    if (playback_) snd_pcm_drop(playback_);
    samples_.clear();
    playing_ = false;
    bool closed = true;
    if (capture_) { closed = snd_pcm_close(capture_) == 0 && closed; capture_ = nullptr; }
    if (playback_) { closed = snd_pcm_close(playback_) == 0 && closed; playback_ = nullptr; }
    rate_ = 0;
    return closed;
  }
 private:
  void ConfigurePlayback(int rate) {
    snd_pcm_drop(playback_);
    if (snd_pcm_set_params(playback_, SND_PCM_FORMAT_S16,
                           SND_PCM_ACCESS_RW_INTERLEAVED, 1,
                           static_cast<unsigned int>(rate), 1, 100000) < 0) {
      throw DeviceError("playbackFailed", "ALSA cannot play the requested voice sample rate.");
    }
    rate_ = rate;
  }
  snd_pcm_t* capture_ = nullptr;
  snd_pcm_t* playback_ = nullptr;
  std::vector<int16_t> samples_;
  size_t written_ = 0;
  int rate_ = 0;
  bool playing_ = false;
};
}  // namespace stt_tts_device
#endif

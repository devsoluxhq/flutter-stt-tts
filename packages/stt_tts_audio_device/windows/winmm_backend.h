#ifndef STT_TTS_WINMM_BACKEND_H_
#define STT_TTS_WINMM_BACKEND_H_
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <mmsystem.h>
#include "../native/desktop_audio_core.h"

namespace stt_tts_device {
class WinMmBackend final : public Backend {
 public:
  ~WinMmBackend() override {
    Close();
    // A broken driver may refuse to return a client-owned buffer even after
    // reset/close. Quarantine that bounded allocation instead of freeing memory
    // still referenced by the driver. Normal and tested paths release every
    // allocation. Device failure is reported before this last-resort teardown.
    if (input_) capture_.release();
    if (output_ && playback_) playback_.release();
  }
  void Open() override {
    if (input_ || output_) {
      throw DeviceError("deviceUnavailable", "Previous WinMM device teardown did not complete.");
    }
    auto format = Format(kCaptureRate);
    if (waveInOpen(&input_, WAVE_MAPPER, &format, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR) {
      input_ = nullptr;
      throw DeviceError("deviceUnavailable", "Cannot open 16 kHz mono Windows microphone capture.");
    }
    capture_ = std::make_unique<CaptureBuffers>();
    for (auto& block : capture_->blocks) {
      block.header.lpData = reinterpret_cast<LPSTR>(block.samples.data());
      block.header.dwBufferLength = static_cast<DWORD>(block.samples.size() * sizeof(int16_t));
      if (waveInPrepareHeader(input_, &block.header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
        Close();
        throw DeviceError("deviceUnavailable", "Cannot prepare Windows capture buffers.");
      }
    }
    ConfigureOutput(kCaptureRate);
  }
  void StartCapture() override {
    StopCapture();
    next_capture_ = 0;
    for (auto& block : capture_->blocks) {
      block.header.dwBytesRecorded = 0;
      if (waveInAddBuffer(input_, &block.header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
        StopCapture();
        throw DeviceError("captureFailed", "Cannot queue Windows microphone buffers.");
      }
    }
    if (waveInStart(input_) != MMSYSERR_NOERROR) {
      StopCapture();
      throw DeviceError("captureFailed", "Windows microphone could not start.");
    }
  }
  size_t ReadCapture(int16_t* samples, size_t capacity) override {
    auto& block = capture_->blocks[next_capture_];
    if ((block.header.dwFlags & WHDR_DONE) == 0) return 0;
    const size_t count = block.header.dwBytesRecorded / sizeof(int16_t);
    if (count > capacity || count > block.samples.size()) {
      throw DeviceError("captureFailed", "Windows returned invalid capture metadata.");
    }
    std::copy_n(block.samples.data(), count, samples);
    block.header.dwBytesRecorded = 0;
    if (waveInAddBuffer(input_, &block.header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
      throw DeviceError("captureFailed", "Windows microphone buffer resubmission failed.");
    }
    next_capture_ = (next_capture_ + 1) % capture_->blocks.size();
    return count;
  }
  void StopCapture() noexcept override {
    if (input_) { waveInStop(input_); waveInReset(input_); }
  }
  std::vector<int16_t> FinishCapture() override {
    const auto stopped = waveInStop(input_);
    const auto reset = waveInReset(input_);
    if (stopped != MMSYSERR_NOERROR || reset != MMSYSERR_NOERROR) {
      throw DeviceError("captureFailed", "Windows did not acknowledge final capture buffers.");
    }
    // Reset returns the partially filled final header as WHDR_DONE. Collect it
    // without resubmitting buffers, preserving the user's final speech sounds.
    std::vector<int16_t> tail;
    tail.reserve(2048);
    for (size_t i = 0; i < capture_->blocks.size(); ++i) {
      auto& block = capture_->blocks[(next_capture_ + i) % capture_->blocks.size()];
      const size_t count = block.header.dwBytesRecorded / sizeof(int16_t);
      if ((block.header.dwFlags & WHDR_DONE) == 0 || count > block.samples.size()) {
        throw DeviceError("captureFailed", "Windows returned invalid final capture metadata.");
      }
      tail.insert(tail.end(), block.samples.begin(), block.samples.begin() + count);
      block.header.dwBytesRecorded = 0;
    }
    return tail;
  }
  void BeginPlayback(std::vector<int16_t> samples, int rate) override {
    FlushPlayback();
    if (rate != rate_) ConfigureOutput(rate);
    playback_ = std::make_unique<PlaybackBuffer>();
    playback_->samples = std::move(samples);
    auto& header = playback_->header;
    header.lpData = reinterpret_cast<LPSTR>(playback_->samples.data());
    header.dwBufferLength = static_cast<DWORD>(playback_->samples.size() * sizeof(int16_t));
    if (waveOutPrepareHeader(output_, &header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
      playback_.reset();
      throw DeviceError("playbackFailed", "Cannot prepare Windows playback buffer.");
    }
    if (waveOutWrite(output_, &header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
      FlushPlayback();
      throw DeviceError("playbackFailed", "Windows rejected device playback.");
    }
  }
  bool PumpPlayback() override {
    if (!playback_ || (playback_->header.dwFlags & WHDR_DONE) == 0) return false;
    ReleasePlayback();
    return true;
  }
  void FlushPlayback() override {
    if (!playback_) return;
    if (waveOutReset(output_) != MMSYSERR_NOERROR) {
      throw DeviceError("playbackFailed", "Windows did not acknowledge output flush.");
    }
    ReleasePlayback();
  }
  bool Close() noexcept override {
    StopCapture();
    if (input_) {
      bool returned = true;
      if (capture_) {
        for (auto& block : capture_->blocks) {
          if ((block.header.dwFlags & WHDR_PREPARED) != 0 &&
              waveInUnprepareHeader(input_, &block.header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
            returned = false;
          }
        }
      }
      if (returned && waveInClose(input_) == MMSYSERR_NOERROR) {
        input_ = nullptr;
        capture_.reset();
      }
    }
    try { FlushPlayback(); } catch (...) { }
    if (output_ && !playback_ && waveOutClose(output_) == MMSYSERR_NOERROR) {
      output_ = nullptr;
      rate_ = 0;
    }
    return !input_ && !output_;
  }
 private:
  struct CaptureBlock { WAVEHDR header{}; std::array<int16_t, 512> samples{}; };
  struct CaptureBuffers { std::array<CaptureBlock, 4> blocks{}; };
  struct PlaybackBuffer { WAVEHDR header{}; std::vector<int16_t> samples; };
  static WAVEFORMATEX Format(int rate) {
    WAVEFORMATEX format{};
    format.wFormatTag = WAVE_FORMAT_PCM;
    format.nChannels = 1;
    format.nSamplesPerSec = static_cast<DWORD>(rate);
    format.wBitsPerSample = 16;
    format.nBlockAlign = 2;
    format.nAvgBytesPerSec = format.nSamplesPerSec * format.nBlockAlign;
    return format;
  }
  void ReleasePlayback() {
    if ((playback_->header.dwFlags & WHDR_PREPARED) != 0 &&
        waveOutUnprepareHeader(output_, &playback_->header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
      throw DeviceError("playbackFailed", "Windows playback still owns its PCM buffer.");
    }
    playback_.reset();
  }
  void ConfigureOutput(int rate) {
    FlushPlayback();
    if (output_) {
      if (waveOutClose(output_) != MMSYSERR_NOERROR) {
        throw DeviceError("playbackFailed", "Cannot reconfigure Windows voice sample rate.");
      }
      output_ = nullptr;
    }
    auto format = Format(rate);
    if (waveOutOpen(&output_, WAVE_MAPPER, &format, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR) {
      output_ = nullptr;
      rate_ = 0;
      throw DeviceError("deviceUnavailable", "Cannot open Windows audio output at the requested sample rate.");
    }
    rate_ = rate;
  }
  HWAVEIN input_ = nullptr;
  HWAVEOUT output_ = nullptr;
  std::unique_ptr<CaptureBuffers> capture_;
  std::unique_ptr<PlaybackBuffer> playback_;
  size_t next_capture_ = 0;
  int rate_ = 0;
};
}  // namespace stt_tts_device
#endif

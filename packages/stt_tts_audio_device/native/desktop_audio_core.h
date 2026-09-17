#ifndef STT_TTS_DESKTOP_AUDIO_CORE_H_
#define STT_TTS_DESKTOP_AUDIO_CORE_H_

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace stt_tts_device {
constexpr int kCaptureRate = 16000;
constexpr int kMaxCaptureSamples = 480000;
constexpr int kMaxPlaybackSamples = 192000;

class DeviceError : public std::runtime_error {
 public:
  DeviceError(std::string code, const char* message)
      : std::runtime_error(message), code(std::move(code)) {}
  const std::string code;
};

inline std::vector<int16_t> ToPcm16(const std::vector<float>& samples,
                                   int sample_rate) {
  if (sample_rate < 8000 || sample_rate > 192000 || samples.empty() ||
      samples.size() > static_cast<size_t>(sample_rate)) {
    throw DeviceError("invalidArgument", "Expected at most one second of mono PCM.");
  }
  std::vector<int16_t> result;
  result.reserve(samples.size());
  for (const float sample : samples) {
    if (!std::isfinite(sample)) {
      throw DeviceError("invalidArgument", "Playback PCM must be finite.");
    }
    // Explicit saturation at the float-to-device boundary; no integer overflow.
    result.push_back(static_cast<int16_t>(std::lround(
        std::clamp(static_cast<double>(sample), -1.0, 1.0) *
        (sample < 0 ? 32768.0 : 32767.0))));
  }
  return result;
}

// Every method executes on one owning worker thread. Platform APIs perform
// channel/rate conversion to the requested 16 kHz mono capture format. A device
// unable to supply that format fails explicitly; samples are never relabeled.
class Backend {
 public:
  virtual ~Backend() = default;
  virtual void Open() = 0;
  virtual void StartCapture() = 0;
  virtual size_t ReadCapture(int16_t* samples, size_t capacity) = 0;
  virtual void StopCapture() noexcept = 0;
  virtual std::vector<int16_t> FinishCapture() {
    std::vector<int16_t> tail;
    tail.reserve(2048);
    try {
      std::array<int16_t, 512> samples{};
      for (int batch = 0; batch < 4; ++batch) {
        const size_t count = ReadCapture(samples.data(), samples.size());
        if (count > samples.size()) throw DeviceError("captureFailed", "Invalid final capture buffer.");
        if (count == 0) break;
        tail.insert(tail.end(), samples.begin(), samples.begin() + count);
      }
    } catch (...) { StopCapture(); throw; }
    StopCapture();
    return tail;
  }
  virtual void BeginPlayback(std::vector<int16_t> samples, int rate) = 0;
  virtual bool PumpPlayback() = 0;  // True only after device consumption.
  virtual void FlushPlayback() = 0;
  virtual bool Close() noexcept = 0;
};

enum class Operation { open, start, finish, cancel, play, stop, dispose };
struct Result {
  std::string code;
  std::string message;
  std::vector<float> samples;
};
using Completion = std::function<void(Result)>;
using Poster = std::function<void(std::function<void()>)>;
struct Command {
  Operation operation;
  int value = 0;
  std::vector<float> samples;
  Completion completion;
};

// Native audio callbacks never invoke Flutter. The actor polls small bounded
// driver buffers; Poster transfers completion to the platform/main thread.
class Session {
 public:
  Session(std::unique_ptr<Backend> backend, Poster post)
      : backend_(std::move(backend)), post_(std::move(post)),
        worker_([this] { Run(); }) {}
  Session(const Session&) = delete;
  Session& operator=(const Session&) = delete;
  ~Session() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      stopping_ = true;
    }
    condition_.notify_one();
    worker_.join();
  }

  void Submit(Command command) {
    std::unique_lock<std::mutex> lock(mutex_);
    if (stopping_ || commands_.size() >= 4) {
      lock.unlock();
      Complete(std::move(command.completion),
               {"busy", "Native device command queue is full.", {}});
      return;
    }
    commands_.push_back(std::move(command));
    condition_.notify_one();
  }

 private:
  void Complete(Completion completion, Result result = {}) {
    if (!completion) return;
    post_([completion = std::move(completion), result = std::move(result)]() mutable {
      completion(std::move(result));
    });
  }
  void EndPlayback(Result result = {}) {
    auto completion = std::move(playback_completion_);
    playback_completion_ = nullptr;
    Complete(std::move(completion), std::move(result));
  }
  Result Flush() {
    try { backend_->FlushPlayback(); return {}; }
    catch (...) { return {"playbackFailed", "The device could not acknowledge a playback flush.", {}}; }
  }
  Result Close() {
    backend_->StopCapture();
    auto result = Flush();
    if (!backend_->Close()) {
      result = {"deviceUnavailable", "The operating system did not complete device teardown.", {}};
    }
    EndPlayback(result);
    open_ = false;
    capturing_ = false;
    has_recording_ = false;
    recording_.clear();
    capture_error_ = {};
    return result;
  }
  void Execute(Command command) {
    try {
      if (command.operation == Operation::open) {
        if (!open_) {
          try { backend_->Open(); } catch (...) { backend_->Close(); throw; }
          open_ = true;
        }
      } else if (command.operation == Operation::dispose) {
        Complete(std::move(command.completion), Close());
        return;
      } else {
        if (!open_) throw DeviceError("closed", "The audio device is closed.");
        switch (command.operation) {
          case Operation::start:
            if (has_recording_) throw DeviceError("busy", "A recording is already active.");
            if (command.value < 1 || command.value > kMaxCaptureSamples) {
              throw DeviceError("invalidArgument", "Recording limit must be 1..480000 samples.");
            }
            recording_.clear();
            recording_.reserve(static_cast<size_t>(command.value));
            capture_limit_ = static_cast<size_t>(command.value);
            capture_error_ = {};
            backend_->StartCapture();
            capturing_ = true;
            has_recording_ = true;
            capture_deadline_ = std::chrono::steady_clock::now() +
                std::chrono::microseconds(command.value * 1000000LL / kCaptureRate) +
                std::chrono::milliseconds(250);
            break;
          case Operation::finish: {
            if (!has_recording_) throw DeviceError("closed", "No recording is active.");
            if (capturing_) {
              auto tail = backend_->FinishCapture();
              const size_t accepted = std::min(tail.size(), capture_limit_ - recording_.size());
              for (size_t i = 0; i < accepted; ++i) {
                recording_.push_back(static_cast<float>(tail[i]) / 32768.0f);
              }
            } else backend_->StopCapture();
            capturing_ = false;
            has_recording_ = false;
            if (!capture_error_.code.empty()) {
              recording_.clear();
              Complete(std::move(command.completion), std::move(capture_error_));
            } else {
              Complete(std::move(command.completion), {"", "", std::move(recording_)});
            }
            return;
          }
          case Operation::cancel:
            backend_->StopCapture();
            capturing_ = false;
            has_recording_ = false;
            recording_.clear();
            capture_error_ = {};
            break;
          case Operation::play:
            if (playback_completion_) throw DeviceError("busy", "One playback request is active.");
            backend_->BeginPlayback(ToPcm16(command.samples, command.value), command.value);
            playback_deadline_ = std::chrono::steady_clock::now() +
                std::chrono::microseconds(command.samples.size() * 1000000LL / command.value) +
                std::chrono::seconds(2);
            playback_completion_ = std::move(command.completion);
            return;
          case Operation::stop: {
            auto result = Flush();
            EndPlayback(result);  // Ordered before the stop acknowledgement.
            Complete(std::move(command.completion), std::move(result));
            return;
          }
          case Operation::open:
          case Operation::dispose:
            break;
        }
      }
      Complete(std::move(command.completion));
    } catch (const DeviceError& error) {
      Complete(std::move(command.completion), {error.code, error.what(), {}});
    } catch (...) {
      Complete(std::move(command.completion),
               {"internal", "Native device operation failed.", {}});
    }
  }
  void Pump() {
    if (capturing_) {
      try {
        if (std::chrono::steady_clock::now() > capture_deadline_) {
          throw DeviceError("captureFailed", "Capture stopped advancing before its sample limit.");
        }
        std::array<int16_t, 512> samples{};
        // Drain at most 2048 samples per actor iteration; control commands retain
        // priority even if a driver continuously reports input as available.
        for (int batch = 0; batch < 4 && capturing_; ++batch) {
          const size_t count = backend_->ReadCapture(samples.data(), samples.size());
          if (count > samples.size()) throw DeviceError("captureFailed", "Invalid capture buffer size.");
          if (count == 0) break;
          const size_t accepted = std::min(count, capture_limit_ - recording_.size());
          for (size_t i = 0; i < accepted; ++i) {
            recording_.push_back(static_cast<float>(samples[i]) / 32768.0f);
          }
          if (recording_.size() == capture_limit_) {
            backend_->StopCapture();
            capturing_ = false;
          }
        }
      } catch (const std::exception&) {
        backend_->StopCapture();
        capturing_ = false;
        capture_error_ = {"captureFailed", "Microphone capture failed.", {}};
      }
    }
    if (playback_completion_) {
      try {
        if (std::chrono::steady_clock::now() > playback_deadline_) {
          throw DeviceError("playbackFailed", "Device playback did not complete before its deadline.");
        }
        if (backend_->PumpPlayback()) EndPlayback();
      } catch (const std::exception&) {
        Flush();
        EndPlayback({"playbackFailed", "Device playback failed.", {}});
      }
    }
  }
  void Run() {
    for (;;) {
      std::unique_lock<std::mutex> lock(mutex_);
      condition_.wait_for(lock, std::chrono::milliseconds(5),
                          [this] { return stopping_ || !commands_.empty(); });
      if (stopping_) break;
      if (!commands_.empty()) {
        auto command = std::move(commands_.front());
        commands_.pop_front();
        lock.unlock();
        Execute(std::move(command));
      } else {
        lock.unlock();
      }
      Pump();
    }
    // Engine teardown suppresses platform callbacks through its dispatch gate.
    // Explicit Dart disposal reaches the same cleanup asynchronously above.
    Close();
    std::deque<Command> abandoned;
    { std::lock_guard<std::mutex> lock(mutex_); abandoned.swap(commands_); }
    for (auto& command : abandoned) {
      Complete(std::move(command.completion), {"closed", "Audio engine detached.", {}});
    }
  }
  std::unique_ptr<Backend> backend_;
  Poster post_;
  std::mutex mutex_;
  std::condition_variable condition_;
  std::deque<Command> commands_;
  bool stopping_ = false;
  bool open_ = false;
  bool capturing_ = false;
  bool has_recording_ = false;
  size_t capture_limit_ = 0;
  std::vector<float> recording_;
  Result capture_error_;
  Completion playback_completion_;
  std::chrono::steady_clock::time_point capture_deadline_;
  std::chrono::steady_clock::time_point playback_deadline_;
  std::thread worker_;
};
}  // namespace stt_tts_device
#endif

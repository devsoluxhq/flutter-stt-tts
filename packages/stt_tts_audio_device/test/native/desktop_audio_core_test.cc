#include "../../native/desktop_audio_core.h"
#include <atomic>
#include <cassert>
#include <future>
#include <iostream>
#include <limits>

using namespace stt_tts_device;
namespace {
struct Observations {
  std::atomic<int> opens{0}, closes{0}, flushes{0}, rate{0}, tail_samples{0};
  std::atomic<bool> consumed{false}, flush_error{false}, capture_error{false}, close_error{false};
  std::thread::id main_thread = std::this_thread::get_id();
};
class FakeBackend final : public Backend {
 public:
  explicit FakeBackend(Observations& observations) : observations_(observations) {}
  void Thread() { assert(std::this_thread::get_id() != observations_.main_thread); }
  void Open() override { Thread(); ++observations_.opens; }
  void StartCapture() override { Thread(); recording_ = true; }
  size_t ReadCapture(int16_t* samples, size_t capacity) override {
    Thread();
    if (observations_.capture_error) throw DeviceError("captureFailed", "Disconnected");
    if (!recording_) return 0;
    const size_t size = std::min<size_t>(256, capacity);
    for (size_t i = 0; i < size; ++i) samples[i] = i % 2 == 0 ? -32768 : 32767;
    return size;
  }
  void StopCapture() noexcept override { Thread(); recording_ = false; }
  std::vector<int16_t> FinishCapture() override {
    auto tail = Backend::FinishCapture();
    observations_.tail_samples = static_cast<int>(tail.size());
    return tail;
  }
  void BeginPlayback(std::vector<int16_t> samples, int rate) override {
    Thread(); assert(!samples.empty()); observations_.rate = rate; playing_ = true;
  }
  bool PumpPlayback() override { Thread(); return playing_ && observations_.consumed; }
  void FlushPlayback() override {
    Thread(); ++observations_.flushes;
    if (observations_.flush_error) throw DeviceError("playbackFailed", "No flush acknowledgement");
    playing_ = false;
  }
  bool Close() noexcept override { Thread(); playing_ = false; recording_ = false; ++observations_.closes; return !observations_.close_error; }
 private:
  Observations& observations_;
  bool recording_ = false, playing_ = false;
};
class MainQueue {
 public:
  void Post(std::function<void()> task) { std::lock_guard<std::mutex> lock(mutex_); tasks_.push_back(std::move(task)); }
  void Drain() {
    std::deque<std::function<void()>> tasks;
    { std::lock_guard<std::mutex> lock(mutex_); tasks.swap(tasks_); }
    for (auto& task : tasks) task();
  }
  Result Await(std::future<Result>& result) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(4);
    while (result.wait_for(std::chrono::milliseconds(0)) != std::future_status::ready) {
      assert(std::chrono::steady_clock::now() < deadline);
      Drain();
      std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    return result.get();
  }
 private:
  std::mutex mutex_;
  std::deque<std::function<void()>> tasks_;
};
std::future<Result> Send(Session& session, Operation operation, int value = 0,
                         std::vector<float> samples = {}, std::vector<int>* order = nullptr,
                         int label = 0) {
  auto promise = std::make_shared<std::promise<Result>>();
  auto future = promise->get_future();
  const auto main_thread = std::this_thread::get_id();
  session.Submit({operation, value, std::move(samples),
      [promise, order, label, main_thread](Result result) {
        assert(std::this_thread::get_id() == main_thread);
        if (order) order->push_back(label);
        promise->set_value(std::move(result));
      }});
  return future;
}
}  // namespace

int main() {
  const auto converted = ToPcm16({-10.0f, -1.0f, 0.0f, 1.0f, 10.0f}, 16000);
  assert((converted == std::vector<int16_t>{-32768, -32768, 0, 32767, 32767}));
  for (float value : {std::numeric_limits<float>::quiet_NaN(), std::numeric_limits<float>::infinity()}) {
    bool rejected = false;
    try { ToPcm16({value}, 16000); } catch (const DeviceError& error) { rejected = error.code == "invalidArgument"; }
    assert(rejected);
  }
  bool rejected = false;
  try { ToPcm16(std::vector<float>(16001), 16000); } catch (const DeviceError&) { rejected = true; }
  assert(rejected);
  std::cout << "PASS finite PCM conversion, saturation and one-second bound\n";

  MainQueue main;
  Observations observed;
  {
    Session session(std::make_unique<FakeBackend>(observed),
                    [&](auto callback) { main.Post(std::move(callback)); });
    auto closed = Send(session, Operation::start, 100);
    assert(main.Await(closed).code == "closed");
    auto open = Send(session, Operation::open);
    assert(main.Await(open).code.empty());
    auto start = Send(session, Operation::start, 100);
    assert(main.Await(start).code.empty());
    auto finish = Send(session, Operation::finish);
    auto captured = main.Await(finish);
    assert(captured.code.empty() && captured.samples.size() == 100);
    assert(captured.samples[0] == -1.0f && captured.samples[1] < 1.0f);
    std::cout << "PASS bounded normalized capture retains samples after automatic cap\n";

    auto manual_start = Send(session, Operation::start, 480000);
    assert(main.Await(manual_start).code.empty());
    auto manual_finish = Send(session, Operation::finish);
    auto manual_capture = main.Await(manual_finish);
    assert(manual_capture.code.empty() && observed.tail_samples > 0);
    assert(manual_capture.samples.size() >= static_cast<size_t>(observed.tail_samples));
    assert(manual_capture.samples.back() < 1.0f);
    std::cout << "PASS final pending capture frames are drained within the sample cap\n";

    std::vector<int> order;
    auto play = Send(session, Operation::play, 22050, {0.2f, -0.2f}, &order, 1);
    auto duplicate = Send(session, Operation::play, 22050, {0.1f});
    assert(main.Await(duplicate).code == "busy");
    assert(play.wait_for(std::chrono::milliseconds(0)) != std::future_status::ready);
    auto stop = Send(session, Operation::stop, 0, {}, &order, 2);
    assert(main.Await(stop).code.empty());
    assert(main.Await(play).code.empty());
    assert((order == std::vector<int>{1, 2}));
    assert(observed.rate == 22050);
    std::cout << "PASS stop flushes, resolves active playback first and retains session\n";

    auto consumed = Send(session, Operation::play, 48000, {0.3f});
    observed.consumed = true;
    assert(main.Await(consumed).code.empty());
    observed.consumed = false;
    std::cout << "PASS consumption acknowledgement and requested voice sample rate\n";

    auto failing_play = Send(session, Operation::play, 16000, {0.1f});
    observed.flush_error = true;
    auto failed_stop = Send(session, Operation::stop);
    assert(main.Await(failed_stop).code == "playbackFailed");
    assert(main.Await(failing_play).code == "playbackFailed");
    observed.flush_error = false;
    std::cout << "PASS failed flush never reports successful stop\n";

    observed.capture_error = true;
    auto failing_capture = Send(session, Operation::start, 480000);
    assert(main.Await(failing_capture).code.empty());
    auto failed_capture = Send(session, Operation::finish);
    assert(main.Await(failed_capture).code == "captureFailed");
    observed.capture_error = false;
    std::cout << "PASS capture failure is retained until stopRecording\n";

    auto last_play = Send(session, Operation::play, 16000, {0.1f});
    auto dispose = Send(session, Operation::dispose);
    assert(main.Await(dispose).code.empty());
    assert(main.Await(last_play).code.empty());
    auto reopen = Send(session, Operation::open);
    assert(main.Await(reopen).code.empty());
    assert(observed.opens == 2);
    std::cout << "PASS asynchronous disposal resolves playback and allows a new session\n";
    observed.close_error = true;
    auto failed_close = Send(session, Operation::dispose);
    assert(main.Await(failed_close).code == "deviceUnavailable");
    observed.close_error = false;
    std::cout << "PASS failed operating-system close is not reported as successful disposal\n";
  }
  main.Drain();
  assert(observed.closes >= 2);
  std::cout << "9 portable desktop audio groups passed; no hardware runtime linked.\n";
}

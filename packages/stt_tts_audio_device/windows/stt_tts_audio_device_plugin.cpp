#include "include/stt_tts_audio_device/stt_tts_audio_device_plugin_c_api.h"
#include "winmm_backend.h"
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>
#include <atomic>

namespace {
using flutter::EncodableMap;
using flutter::EncodableValue;
using stt_tts_device::Command;
using stt_tts_device::Operation;
using stt_tts_device::Result;

// A private message-only window avoids depending on application forwarding of
// top-level WindowProc delegates. It is created/destroyed on the platform thread.
class Dispatcher {
 public:
  Dispatcher() {
    class_name_ = L"SttTtsAudioDeviceDispatch_" +
        std::to_wstring(reinterpret_cast<uintptr_t>(this));
    WNDCLASSW window_class{};
    window_class.lpfnWndProc = WindowProc;
    window_class.hInstance = GetModuleHandleW(nullptr);
    window_class.lpszClassName = class_name_.c_str();
    if (RegisterClassW(&window_class) == 0) return;
    registered_ = true;
    window_ = CreateWindowExW(0, class_name_.c_str(), L"", 0, 0, 0, 0, 0,
                              HWND_MESSAGE, nullptr, window_class.hInstance, this);
  }
  ~Dispatcher() { Close(); }
  bool ready() const { return window_ != nullptr; }
  void Post(std::function<void()> callback) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (closed_ || !window_) return;
    callbacks_.push_back(std::move(callback));
    PostMessageW(window_, kDispatch, 0, 0);
  }
  void Close() {
    HWND window;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (closed_) return;
      closed_ = true;
      callbacks_.clear();
      window = window_;
      window_ = nullptr;
    }
    if (window) DestroyWindow(window);
    if (registered_) UnregisterClassW(class_name_.c_str(), GetModuleHandleW(nullptr));
  }
  std::atomic<int> pending{0};
 private:
  static constexpr UINT kDispatch = WM_APP + 1;
  static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_NCCREATE) {
      auto* create = reinterpret_cast<CREATESTRUCTW*>(lparam);
      SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    auto* self = reinterpret_cast<Dispatcher*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (self && message == kDispatch) { self->Drain(); return 0; }
    return DefWindowProcW(window, message, wparam, lparam);
  }
  void Drain() {
    std::deque<std::function<void()>> callbacks;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (closed_) return;
      callbacks.swap(callbacks_);
    }
    for (auto& callback : callbacks) callback();
  }
  std::wstring class_name_;
  HWND window_ = nullptr;
  bool registered_ = false;
  bool closed_ = false;
  std::mutex mutex_;
  std::deque<std::function<void()>> callbacks_;
};

const EncodableValue* Field(const EncodableValue* arguments, const char* key) {
  const auto* map = arguments ? std::get_if<EncodableMap>(arguments) : nullptr;
  if (!map) return nullptr;
  const auto it = map->find(EncodableValue(key));
  return it == map->end() ? nullptr : &it->second;
}
bool Integer(const EncodableValue* arguments, const char* key, int64_t* output) {
  const auto* value = Field(arguments, key);
  if (!value) return false;
  if (const auto* small = std::get_if<int32_t>(value)) { *output = *small; return true; }
  if (const auto* large = std::get_if<int64_t>(value)) { *output = *large; return true; }
  return false;
}

class DevicePlugin final : public flutter::Plugin {
 public:
  explicit DevicePlugin(flutter::PluginRegistrarWindows* registrar)
      : dispatcher_(std::make_shared<Dispatcher>()) {
    const std::weak_ptr<Dispatcher> weak = dispatcher_;
    session_ = std::make_unique<stt_tts_device::Session>(
        std::make_unique<stt_tts_device::WinMmBackend>(),
        [weak](std::function<void()> task) {
          if (auto dispatcher = weak.lock()) dispatcher->Post(std::move(task));
        });
    channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
        registrar->messenger(), "stt_tts_audio_device", &flutter::StandardMethodCodec::GetInstance());
    channel_->SetMethodCallHandler([this](const auto& call, auto result) {
      Handle(call, std::move(result));
    });
  }
  ~DevicePlugin() override {
    channel_->SetMethodCallHandler(nullptr);
    dispatcher_->Close();
    session_.reset();
  }
 private:
  void Handle(const flutter::MethodCall<EncodableValue>& call,
              std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
    if (!dispatcher_->ready()) {
      result->Error("deviceUnavailable", "Windows platform dispatcher is unavailable."); return;
    }
    if (dispatcher_->pending >= 8) {
      result->Error("busy", "Too many pending device operations."); return;
    }
    Command command{};
    bool returns_open = false, returns_recording = false;
    const auto& name = call.method_name();
    if (name == "open") { command.operation = Operation::open; returns_open = true; }
    else if (name == "startRecording") {
      command.operation = Operation::start;
      int64_t limit = 0;
      if (!Integer(call.arguments(), "maxSamples", &limit) || limit < 1 || limit > 480000) {
        result->Error("invalidArgument", "maxSamples must be 1..480000."); return;
      }
      command.value = static_cast<int>(limit);
    } else if (name == "stopRecording") {
      command.operation = Operation::finish; returns_recording = true;
    } else if (name == "cancelRecording") command.operation = Operation::cancel;
    else if (name == "play") {
      command.operation = Operation::play;
      int64_t rate = 0, request_id = 0;
      const auto* value = Field(call.arguments(), "samples");
      const auto* samples = value ? std::get_if<std::vector<float>>(value) : nullptr;
      if (!Integer(call.arguments(), "sampleRate", &rate) || rate < 8000 || rate > 192000 ||
          !Integer(call.arguments(), "requestId", &request_id) || request_id < 0 ||
          !samples || samples->empty() || samples->size() > static_cast<size_t>(rate)) {
        result->Error("invalidArgument", "Expected at most one second of mono Float32 PCM."); return;
      }
      command.samples = *samples;
      command.value = static_cast<int>(rate);
    } else if (name == "stop") command.operation = Operation::stop;
    else if (name == "dispose") command.operation = Operation::dispose;
    else { result->NotImplemented(); return; }
    auto owned_result = std::shared_ptr<flutter::MethodResult<EncodableValue>>(std::move(result));
    const std::weak_ptr<Dispatcher> weak = dispatcher_;
    ++dispatcher_->pending;
    command.completion = [owned_result, weak, returns_open, returns_recording](Result result) {
      if (auto dispatcher = weak.lock()) --dispatcher->pending;
      if (!result.code.empty()) { owned_result->Error(result.code, result.message); return; }
      if (returns_open) {
        owned_result->Success(EncodableValue(EncodableMap{
            {EncodableValue("captureSampleRate"), EncodableValue(16000)},
            {EncodableValue("maxPlaybackSamples"), EncodableValue(192000)}}));
      } else if (returns_recording) {
        owned_result->Success(EncodableValue(std::move(result.samples)));
      } else owned_result->Success();
    };
    session_->Submit(std::move(command));
  }
  std::shared_ptr<Dispatcher> dispatcher_;
  std::unique_ptr<stt_tts_device::Session> session_;
  std::unique_ptr<flutter::MethodChannel<EncodableValue>> channel_;
};
}  // namespace

void SttTtsAudioDevicePluginCApiRegisterWithRegistrar(FlutterDesktopPluginRegistrarRef registrar) {
  auto* windows = flutter::PluginRegistrarManager::GetInstance()
      ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar);
  windows->AddPlugin(std::make_unique<DevicePlugin>(windows));
}

#include "include/stt_tts_audio_device/stt_tts_audio_device_plugin.h"
#include "alsa_backend.h"
#include <atomic>
#include <cstring>

namespace {
using stt_tts_device::Command;
using stt_tts_device::Operation;
using stt_tts_device::Result;
struct DispatchGate { std::atomic<bool> alive{true}; std::atomic<int> pending{0}; };
struct State {
  std::shared_ptr<DispatchGate> gate = std::make_shared<DispatchGate>();
  std::unique_ptr<stt_tts_device::Session> session;
  State() {
    const std::weak_ptr<DispatchGate> weak = gate;
    session = std::make_unique<stt_tts_device::Session>(
        std::make_unique<stt_tts_device::AlsaBackend>(),
        [weak](std::function<void()> callback) {
          // Attaching a source always queues work. g_main_context_invoke can
          // execute inline on a worker that acquires an idle context.
          auto* task = new std::function<void()>([weak, callback = std::move(callback)] {
            const auto gate = weak.lock();
            if (gate && gate->alive) callback();
          });
          GSource* source = g_idle_source_new();
          g_source_set_callback(source, [](gpointer data) -> gboolean {
            (*static_cast<std::function<void()>*>(data))();
            return G_SOURCE_REMOVE;
          }, task, [](gpointer data) { delete static_cast<std::function<void()>*>(data); });
          g_source_attach(source, g_main_context_default());
          g_source_unref(source);
        });
  }
  ~State() { gate->alive = false; session.reset(); }
};
void Error(FlMethodCall* call, const char* code, const char* message) {
  fl_method_call_respond_error(call, code, message, nullptr, nullptr);
}
bool Integer(FlValue* arguments, const char* name, int64_t* out) {
  if (!arguments || fl_value_get_type(arguments) != FL_VALUE_TYPE_MAP) return false;
  FlValue* value = fl_value_lookup_string(arguments, name);
  if (!value || fl_value_get_type(value) != FL_VALUE_TYPE_INT) return false;
  *out = fl_value_get_int(value);
  return true;
}
void Handle(State* state, FlMethodCall* call) {
  if (state->gate->pending >= 8) {
    Error(call, "busy", "Too many pending device operations."); return;
  }
  const char* name = fl_method_call_get_name(call);
  FlValue* arguments = fl_method_call_get_args(call);
  Command command{};
  bool returns_open = false;
  bool returns_recording = false;
  if (std::strcmp(name, "open") == 0) {
    command.operation = Operation::open;
    returns_open = true;
  } else if (std::strcmp(name, "startRecording") == 0) {
    command.operation = Operation::start;
    int64_t limit = 0;
    if (!Integer(arguments, "maxSamples", &limit) || limit < 1 || limit > 480000) {
      Error(call, "invalidArgument", "maxSamples must be 1..480000."); return;
    }
    command.value = static_cast<int>(limit);
  } else if (std::strcmp(name, "stopRecording") == 0) {
    command.operation = Operation::finish;
    returns_recording = true;
  } else if (std::strcmp(name, "cancelRecording") == 0) {
    command.operation = Operation::cancel;
  } else if (std::strcmp(name, "play") == 0) {
    command.operation = Operation::play;
    int64_t rate = 0, request_id = 0;
    if (!Integer(arguments, "sampleRate", &rate) || rate < 8000 || rate > 192000 ||
        !Integer(arguments, "requestId", &request_id) || request_id < 0) {
      Error(call, "invalidArgument", "Invalid playback metadata."); return;
    }
    FlValue* samples = fl_value_lookup_string(arguments, "samples");
    if (!samples || fl_value_get_type(samples) != FL_VALUE_TYPE_FLOAT32_LIST ||
        fl_value_get_length(samples) < 1 ||
        fl_value_get_length(samples) > static_cast<size_t>(rate)) {
      Error(call, "invalidArgument", "Expected at most one second of Float32 PCM."); return;
    }
    const float* data = fl_value_get_float32_list(samples);
    command.samples.assign(data, data + fl_value_get_length(samples));
    command.value = static_cast<int>(rate);
  } else if (std::strcmp(name, "stop") == 0) {
    command.operation = Operation::stop;
  } else if (std::strcmp(name, "dispose") == 0) {
    command.operation = Operation::dispose;
  } else {
    fl_method_call_respond_not_implemented(call, nullptr); return;
  }
  auto owned_call = std::shared_ptr<FlMethodCall>(FL_METHOD_CALL(g_object_ref(call)),
      [](FlMethodCall* value) { g_object_unref(value); });
  const std::weak_ptr<DispatchGate> weak = state->gate;
  ++state->gate->pending;
  command.completion = [owned_call, weak, returns_open, returns_recording](Result result) {
    if (auto gate = weak.lock()) --gate->pending;
    if (!result.code.empty()) {
      Error(owned_call.get(), result.code.c_str(), result.message.c_str()); return;
    }
    g_autoptr(FlValue) value = nullptr;
    if (returns_open) {
      value = fl_value_new_map();
      fl_value_set_string_take(value, "captureSampleRate", fl_value_new_int(16000));
      fl_value_set_string_take(value, "maxPlaybackSamples", fl_value_new_int(192000));
    } else if (returns_recording) {
      value = fl_value_new_float32_list(result.samples.data(), result.samples.size());
    }
    fl_method_call_respond_success(owned_call.get(), value, nullptr);
  };
  state->session->Submit(std::move(command));
}
}  // namespace

typedef struct _SttTtsAudioDevicePlugin {
  GObject parent_instance;
  State* state;
} SttTtsAudioDevicePlugin;
typedef struct _SttTtsAudioDevicePluginClass {
  GObjectClass parent_class;
} SttTtsAudioDevicePluginClass;
G_DEFINE_TYPE(SttTtsAudioDevicePlugin, stt_tts_audio_device_plugin, g_object_get_type())

static void stt_tts_audio_device_plugin_dispose(GObject* object) {
  auto* self = reinterpret_cast<SttTtsAudioDevicePlugin*>(object);
  delete self->state;
  self->state = nullptr;
  G_OBJECT_CLASS(stt_tts_audio_device_plugin_parent_class)->dispose(object);
}
static void stt_tts_audio_device_plugin_class_init(SttTtsAudioDevicePluginClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = stt_tts_audio_device_plugin_dispose;
}
static void stt_tts_audio_device_plugin_init(SttTtsAudioDevicePlugin* self) {
  self->state = new State();
}
void stt_tts_audio_device_plugin_register_with_registrar(FlPluginRegistrar* registrar) {
  auto* self = reinterpret_cast<SttTtsAudioDevicePlugin*>(
      g_object_new(stt_tts_audio_device_plugin_get_type(), nullptr));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar), "stt_tts_audio_device", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel,
      [](FlMethodChannel*, FlMethodCall* call, gpointer data) {
        auto* self = static_cast<SttTtsAudioDevicePlugin*>(data);
        Handle(self->state, call);
      }, g_object_ref(self), g_object_unref);
  g_object_unref(self);
}

//
//  Generated file. Do not edit.
//

// clang-format off

#include "generated_plugin_registrant.h"

#include <flutter_gemma/flutter_gemma_plugin.h>
#include <stt_tts_audio_device/stt_tts_audio_device_plugin.h>

void fl_register_plugins(FlPluginRegistry* registry) {
  g_autoptr(FlPluginRegistrar) flutter_gemma_registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry, "FlutterGemmaPlugin");
  flutter_gemma_plugin_register_with_registrar(flutter_gemma_registrar);
  g_autoptr(FlPluginRegistrar) stt_tts_audio_device_registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry, "SttTtsAudioDevicePlugin");
  stt_tts_audio_device_plugin_register_with_registrar(stt_tts_audio_device_registrar);
}

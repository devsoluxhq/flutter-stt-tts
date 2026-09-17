#ifndef FLUTTER_PLUGIN_STT_TTS_AUDIO_DEVICE_PLUGIN_C_API_H_
#define FLUTTER_PLUGIN_STT_TTS_AUDIO_DEVICE_PLUGIN_C_API_H_
#include <flutter_plugin_registrar.h>
#ifdef FLUTTER_PLUGIN_IMPL
#define FLUTTER_PLUGIN_EXPORT __declspec(dllexport)
#else
#define FLUTTER_PLUGIN_EXPORT __declspec(dllimport)
#endif
#ifdef __cplusplus
extern "C" {
#endif
FLUTTER_PLUGIN_EXPORT void SttTtsAudioDevicePluginCApiRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar);
#ifdef __cplusplus
}
#endif
#endif

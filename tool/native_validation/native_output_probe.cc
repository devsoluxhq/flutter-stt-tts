// Direct native regression probe. Link the actual bridge with fake_sherpa.cc.
// This executable supports ASan/UBSan without injecting them into the Dart VM.
#include "stt_tts_audio.h"

#include <cassert>
#include <cstdio>
#include <filesystem>
#include <string>

extern "C" {
int32_t stt_tts_probe_counter(int32_t which);
void stt_tts_probe_set_faults(int32_t mask);
}

namespace {
void NoTransientOwners() {
  assert(stt_tts_probe_counter(1) == 0);
  assert(stt_tts_probe_counter(2) == 0);
  assert(stt_tts_probe_counter(4) == 0);
}
}  // namespace

int main(int argc, char **argv) {
  assert(argc == 2);
  const std::string file = std::filesystem::absolute(argv[1]).string();
  const std::string directory = std::filesystem::path(file).parent_path().string();
  const std::string missing = file + ".missing-lexicon";
  assert(std::filesystem::is_regular_file(file));

  SttTtsError error{};
  SttTtsAsrConfig asr_config{};
  asr_config.struct_size = sizeof(asr_config);
  asr_config.abi_version = STT_TTS_AUDIO_ABI_VERSION;
  asr_config.family = STT_TTS_ASR_WHISPER;
  asr_config.num_threads = 1;
  asr_config.feature_dim = 80;
  asr_config.encoder_path = file.c_str();
  asr_config.decoder_path = file.c_str();
  asr_config.tokens_path = file.c_str();
  SttTtsAsr *asr = nullptr;
  assert(stt_tts_asr_create(&asr_config, &asr, &error) == STT_TTS_OK);
  const float pcm[] = {0.1f, -0.1f};
  for (const int mask : {32, 64}) {
    stt_tts_probe_set_faults(mask);
    SttTtsText *text = nullptr;
    assert(stt_tts_asr_transcribe(asr, pcm, 2, &text, &error) ==
           STT_TTS_INFERENCE_FAILED);
    assert(text == nullptr);
    NoTransientOwners();
  }
  stt_tts_probe_set_faults(0);
  stt_tts_asr_destroy(asr);
  assert(stt_tts_probe_counter(0) == 0);

  SttTtsTtsConfig tts_config{};
  tts_config.struct_size = sizeof(tts_config);
  tts_config.abi_version = STT_TTS_AUDIO_ABI_VERSION;
  tts_config.num_threads = 1;
  tts_config.model_path = file.c_str();
  tts_config.tokens_path = file.c_str();
  tts_config.lexicon_path = missing.c_str();
  tts_config.espeak_data_dir = directory.c_str();
  tts_config.noise_scale = 0.667f;
  tts_config.noise_scale_w = 0.8f;
  tts_config.length_scale = 1.0f;
  SttTtsTts *tts = nullptr;
  assert(stt_tts_tts_create(&tts_config, &tts, &error) ==
         STT_TTS_INVALID_ARGUMENT);
  assert(tts == nullptr && stt_tts_probe_counter(3) == 0);
  tts_config.lexicon_path = file.c_str();
  assert(stt_tts_tts_create(&tts_config, &tts, &error) == STT_TTS_OK);
  for (const int mask : {8, 16}) {
    stt_tts_probe_set_faults(mask);
    SttTtsAudio *audio = nullptr;
    assert(stt_tts_tts_synthesize(tts, "test", 4, 0, 1.0f, &audio, &error) ==
           STT_TTS_INFERENCE_FAILED);
    assert(audio == nullptr);
    NoTransientOwners();
  }
  stt_tts_probe_set_faults(0);
  stt_tts_tts_destroy(tts);
  assert(stt_tts_probe_counter(3) == 0);
  NoTransientOwners();
  std::puts("PASS native output/config regression probe (5 fault cases).");
  return 0;
}

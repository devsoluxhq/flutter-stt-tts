// Test-only fake for the exact upstream API consumed by the production bridge.
// No real model runtime is linked. Native ownership is observable from Dart.
#include "sherpa-onnx/c-api/c-api.h"

#include <atomic>
#include <cassert>
#include <chrono>
#include <limits>
#include <stdexcept>
#include <string>
#include <thread>

struct SherpaOnnxOfflineRecognizer {};
struct SherpaOnnxOfflineStream {};
struct SherpaOnnxOfflineTts {};

namespace {
std::atomic<int> models{0};
std::atomic<int> streams{0};
std::atomic<int> results{0};
std::atomic<int> tts_models{0};
std::atomic<int> generated{0};
std::atomic<int> delay_ms{0};
std::atomic<int> decode_entries{0};
std::atomic<int> tts_entries{0};
std::atomic<bool> decode_throws{false};
std::atomic<bool> tts_throws{false};
std::atomic<bool> exceed_budget{false};
std::atomic<bool> tts_nan{false};
std::atomic<bool> tts_infinity{false};
std::atomic<bool> asr_oversized{false};
std::atomic<bool> asr_invalid_utf8{false};
}  // namespace

extern "C" {

const char *SherpaOnnxGetVersionStr() { return "1.13.8"; }

const SherpaOnnxOfflineRecognizer *SherpaOnnxCreateOfflineRecognizer(
    const SherpaOnnxOfflineRecognizerConfig *config) {
  assert(config->feat_config.sample_rate == 16000);
  assert(config->model_config.whisper.encoder != nullptr);
  ++models;
  return new SherpaOnnxOfflineRecognizer;
}

void SherpaOnnxDestroyOfflineRecognizer(
    const SherpaOnnxOfflineRecognizer *owner) {
  if (owner != nullptr) {
    --models;
    delete owner;
  }
}

const SherpaOnnxOfflineStream *SherpaOnnxCreateOfflineStream(
    const SherpaOnnxOfflineRecognizer *) {
  ++streams;
  return new SherpaOnnxOfflineStream;
}

void SherpaOnnxDestroyOfflineStream(const SherpaOnnxOfflineStream *owner) {
  if (owner != nullptr) {
    --streams;
    delete owner;
  }
}

void SherpaOnnxAcceptWaveformOffline(const SherpaOnnxOfflineStream *,
                                    int32_t sample_rate, const float *,
                                    int32_t sample_count) {
  assert(sample_rate == 16000 && sample_count > 0);
}

void SherpaOnnxDecodeOfflineStream(const SherpaOnnxOfflineRecognizer *,
                                  const SherpaOnnxOfflineStream *) {
  ++decode_entries;
  std::this_thread::sleep_for(std::chrono::milliseconds(delay_ms.load()));
  if (decode_throws) throw std::runtime_error("Injected decode failure.");
}

const SherpaOnnxOfflineRecognizerResult *SherpaOnnxGetOfflineStreamResult(
    const SherpaOnnxOfflineStream *) {
  static const std::string oversized(1048577, 'x');
  auto *result = new SherpaOnnxOfflineRecognizerResult{};
  result->text = asr_oversized ? oversized.c_str()
                             : asr_invalid_utf8 ? "\xc0\xaf" : "hello";
  ++results;
  return result;
}

void SherpaOnnxDestroyOfflineRecognizerResult(
    const SherpaOnnxOfflineRecognizerResult *owner) {
  if (owner != nullptr) {
    --results;
    delete owner;
  }
}

const SherpaOnnxOfflineTts *SherpaOnnxCreateOfflineTts(
    const SherpaOnnxOfflineTtsConfig *config) {
  assert(config->model.vits.model != nullptr);
  assert(config->max_num_sentences == 1);
  ++tts_models;
  return new SherpaOnnxOfflineTts;
}

void SherpaOnnxDestroyOfflineTts(const SherpaOnnxOfflineTts *owner) {
  if (owner != nullptr) {
    --tts_models;
    delete owner;
  }
}

int32_t SherpaOnnxOfflineTtsSampleRate(const SherpaOnnxOfflineTts *) {
  return 22050;
}

int32_t SherpaOnnxOfflineTtsNumSpeakers(const SherpaOnnxOfflineTts *) {
  return 1;
}

const SherpaOnnxGeneratedAudio *SherpaOnnxOfflineTtsGenerateWithConfig(
    const SherpaOnnxOfflineTts *, const char *,
    const SherpaOnnxGenerationConfig *,
    SherpaOnnxGeneratedAudioProgressCallbackWithArg callback, void *argument) {
  ++tts_entries;
  std::this_thread::sleep_for(std::chrono::milliseconds(delay_ms.load()));
  if (tts_throws) throw std::runtime_error("Injected TTS failure.");
  auto *result = new SherpaOnnxGeneratedAudio{};
  auto *samples = new float[2]{0.1f, -0.1f};
  if (tts_nan) samples[0] = std::numeric_limits<float>::quiet_NaN();
  if (tts_infinity) samples[1] = std::numeric_limits<float>::infinity();
  result->samples = samples;
  result->n = 2;
  result->sample_rate = 22050;
  ++generated;
  if (callback != nullptr) {
    callback(samples, exceed_budget ? 5760001 : 2, 1.0f, argument);
  }
  return result;
}

void SherpaOnnxDestroyOfflineTtsGeneratedAudio(
    const SherpaOnnxGeneratedAudio *owner) {
  if (owner != nullptr) {
    // The actual bridge must copy PCM before it relinquishes this owner.
    const_cast<float *>(owner->samples)[0] = 99.0f;
    delete[] owner->samples;
    delete owner;
    --generated;
  }
}

int32_t stt_tts_probe_counter(int32_t which) {
  switch (which) {
    case 0: return models.load();
    case 1: return streams.load();
    case 2: return results.load();
    case 3: return tts_models.load();
    case 4: return generated.load();
    case 5: return decode_entries.load();
    case 6: return tts_entries.load();
    default: return -1;
  }
}

void stt_tts_probe_set_faults(int32_t mask) {
  decode_throws = (mask & 1) != 0;
  tts_throws = (mask & 2) != 0;
  exceed_budget = (mask & 4) != 0;
  tts_nan = (mask & 8) != 0;
  tts_infinity = (mask & 16) != 0;
  asr_oversized = (mask & 32) != 0;
  asr_invalid_utf8 = (mask & 64) != 0;
}

void stt_tts_probe_set_delay(int32_t value) { delay_ms = value; }

}  // extern "C"

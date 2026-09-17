#include "stt_tts_audio.h"

#include "sherpa-onnx/c-api/c-api.h"

#include <cmath>
#include <cstdio>
#include <cstring>
#include <exception>
#include <filesystem>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <utility>

namespace {

constexpr char kSherpaVersion[] = "1.13.8";
constexpr std::size_t kMaxPathBytes = 16384;
constexpr int32_t kMaxGeneratedSamples = 5760000;

template <typename T, void (*Destroy)(const T *)>
struct SherpaDeleter {
  void operator()(const T *value) const noexcept { Destroy(value); }
};

using AsrPtr = std::unique_ptr<
    const SherpaOnnxOfflineRecognizer,
    SherpaDeleter<SherpaOnnxOfflineRecognizer,
                  SherpaOnnxDestroyOfflineRecognizer>>;
using StreamPtr = std::unique_ptr<
    const SherpaOnnxOfflineStream,
    SherpaDeleter<SherpaOnnxOfflineStream, SherpaOnnxDestroyOfflineStream>>;
using ResultPtr = std::unique_ptr<
    const SherpaOnnxOfflineRecognizerResult,
    SherpaDeleter<SherpaOnnxOfflineRecognizerResult,
                  SherpaOnnxDestroyOfflineRecognizerResult>>;
using TtsPtr = std::unique_ptr<
    const SherpaOnnxOfflineTts,
    SherpaDeleter<SherpaOnnxOfflineTts, SherpaOnnxDestroyOfflineTts>>;
using GeneratedPtr = std::unique_ptr<
    const SherpaOnnxGeneratedAudio,
    SherpaDeleter<SherpaOnnxGeneratedAudio,
                  SherpaOnnxDestroyOfflineTtsGeneratedAudio>>;

int32_t Fail(SttTtsError *error, SttTtsStatus code,
             const char *message) noexcept {
  if (error != nullptr) {
    error->code = static_cast<int32_t>(code);
    std::snprintf(error->message, sizeof(error->message), "%s", message);
  }
  return static_cast<int32_t>(code);
}

template <typename Operation>
int32_t Guard(SttTtsError *error, SttTtsStatus exception_status,
              Operation &&operation) noexcept {
  if (error != nullptr) {
    std::memset(error, 0, sizeof(*error));
  }
  try {
    return operation();
  } catch (const std::bad_alloc &) {
    return Fail(error, STT_TTS_OUT_OF_MEMORY, "Native allocation failed.");
  } catch (const std::exception &exception) {
    return Fail(error, exception_status, exception.what());
  } catch (...) {
    return Fail(error, STT_TTS_INTERNAL_ERROR, "Unknown native exception.");
  }
}

// Validate Unicode scalar values without allocation. Embedded NUL is forbidden
// because sherpa's C API consumes NUL-terminated UTF-8 strings.
bool ValidUtf8(const char *data, std::size_t size) noexcept {
  if (data == nullptr && size != 0) return false;
  std::size_t index = 0;
  while (index < size) {
    const auto first = static_cast<unsigned char>(data[index++]);
    if (first == 0) return false;
    if (first < 0x80) continue;
    uint32_t scalar;
    uint32_t minimum;
    std::size_t continuation;
    if (first >= 0xc2 && first <= 0xdf) {
      scalar = first & 0x1f;
      minimum = 0x80;
      continuation = 1;
    } else if (first >= 0xe0 && first <= 0xef) {
      scalar = first & 0x0f;
      minimum = 0x800;
      continuation = 2;
    } else if (first >= 0xf0 && first <= 0xf4) {
      scalar = first & 0x07;
      minimum = 0x10000;
      continuation = 3;
    } else {
      return false;
    }
    if (continuation > size - index) return false;
    for (std::size_t step = 0; step < continuation; ++step) {
      const auto next = static_cast<unsigned char>(data[index++]);
      if ((next & 0xc0) != 0x80) return false;
      scalar = (scalar << 6) | (next & 0x3f);
    }
    if (scalar < minimum || scalar > 0x10ffff ||
        (scalar >= 0xd800 && scalar <= 0xdfff)) {
      return false;
    }
  }
  return true;
}

bool CopyConfigString(const char *value, std::string &out) {
  if (value == nullptr) {
    out.clear();
    return true;
  }
  // As with any C API, callers must supply readable memory up to the terminator.
  std::size_t size = 0;
  while (size < kMaxPathBytes && value[size] != '\0') ++size;
  if (size == kMaxPathBytes || !ValidUtf8(value, size)) return false;
  out.assign(value, size);
  return true;
}

bool ExistingFile(const std::string &path) {
  if (path.empty()) return false;
  std::error_code error;
  return std::filesystem::is_regular_file(std::filesystem::u8path(path), error)
      && !error;
}

bool ExistingDirectory(const std::string &path) {
  if (path.empty()) return false;
  std::error_code error;
  return std::filesystem::is_directory(std::filesystem::u8path(path), error)
      && !error;
}

bool ExistingFileList(const std::string &paths) {
  if (paths.empty()) return true;
  std::size_t start = 0;
  while (start < paths.size()) {
    const auto end = paths.find(',', start);
    if (!ExistingFile(paths.substr(start, end - start))) return false;
    if (end == std::string::npos) return true;
    start = end + 1;
  }
  return false;  // A trailing separator contains an empty filename.
}

bool CompatibleSherpa() noexcept {
  const auto *version = SherpaOnnxGetVersionStr();
  return version != nullptr && std::strcmp(version, kSherpaVersion) == 0;
}

bool FiniteInRange(float value, float low, float high) noexcept {
  return std::isfinite(value) && value >= low && value <= high;
}

struct AudioBudget {
  int64_t sample_count = 0;
  bool exceeded = false;
};

// This callback runs entirely in native code. Its borrowed audio pointer never
// reaches Dart. It provides a chunk-boundary budget, not an allocator hard cap.
int32_t CheckAudioBudget(const float *, int32_t size, float, void *argument) {
  auto &budget = *static_cast<AudioBudget *>(argument);
  if (size < 0 || size > kMaxGeneratedSamples - budget.sample_count) {
    budget.exceeded = true;
    return 0;
  }
  budget.sample_count += size;
  return 1;
}

}  // namespace

struct SttTtsAsr {
  // Keep configuration strings alive until after model destruction.
  std::string encoder;
  std::string decoder;
  std::string joiner;
  std::string model_path;
  std::string tokens;
  std::string language;
  AsrPtr model;
  std::mutex inference_mutex;
};

struct SttTtsTts {
  std::string model_path;
  std::string tokens;
  std::string lexicon;
  std::string espeak_data;
  std::string rule_fsts;
  std::string rule_fars;
  TtsPtr model;
  int32_t sample_rate = 0;
  int32_t num_speakers = 0;
  std::mutex inference_mutex;
};

struct SttTtsText {
  std::string value;
};

struct SttTtsAudio {
  GeneratedPtr generated;
};

uint32_t stt_tts_audio_abi_version(void) noexcept {
  return STT_TTS_AUDIO_ABI_VERSION;
}

const char *stt_tts_sherpa_version(void) noexcept {
  return SherpaOnnxGetVersionStr();
}

int32_t stt_tts_asr_create(const SttTtsAsrConfig *config, SttTtsAsr **out,
                          SttTtsError *error) noexcept {
  if (out != nullptr) *out = nullptr;
  return Guard(error, STT_TTS_MODEL_LOAD_FAILED, [&]() -> int32_t {
    if (config == nullptr || out == nullptr) {
      return Fail(error, STT_TTS_INVALID_ARGUMENT, "ASR config/output is null.");
    }
    if (config->struct_size != sizeof(SttTtsAsrConfig) ||
        config->abi_version != STT_TTS_AUDIO_ABI_VERSION || !CompatibleSherpa()) {
      return Fail(error, STT_TTS_ABI_MISMATCH,
                  "Expected bridge ABI 1 and sherpa-onnx 1.13.8.");
    }
    if (config->num_threads < 1 || config->num_threads > 8 ||
        (config->feature_dim != 80 && config->feature_dim != 128)) {
      return Fail(error, STT_TTS_INVALID_ARGUMENT,
                  "ASR requires 1..8 threads and 80 or 128 feature bins.");
    }

    auto owner = std::make_unique<SttTtsAsr>();
    if (!CopyConfigString(config->encoder_path, owner->encoder) ||
        !CopyConfigString(config->decoder_path, owner->decoder) ||
        !CopyConfigString(config->joiner_path, owner->joiner) ||
        !CopyConfigString(config->model_path, owner->model_path) ||
        !CopyConfigString(config->tokens_path, owner->tokens) ||
        !CopyConfigString(config->language, owner->language)) {
      return Fail(error, STT_TTS_INVALID_ARGUMENT,
                  "ASR configuration contains invalid UTF-8 or a long path.");
    }
    if (!ExistingFile(owner->tokens)) {
      return Fail(error, STT_TTS_INVALID_ARGUMENT, "ASR tokens file is missing.");
    }

    // Compile against the full pinned header; do not mirror a partial sherpa
    // struct in Dart. Every unselected model sub-config remains zeroed.
    SherpaOnnxOfflineRecognizerConfig native{};
    native.feat_config.sample_rate = 16000;
    native.feat_config.feature_dim = config->feature_dim;
    native.model_config.tokens = owner->tokens.c_str();
    native.model_config.provider = "cpu";
    native.model_config.num_threads = config->num_threads;
    native.model_config.debug = 0;
    native.decoding_method = "greedy_search";

    switch (config->family) {
      case STT_TTS_ASR_WHISPER:
        if (!ExistingFile(owner->encoder) || !ExistingFile(owner->decoder)) {
          return Fail(error, STT_TTS_INVALID_ARGUMENT,
                      "Whisper requires existing encoder and decoder files.");
        }
        native.model_config.whisper.encoder = owner->encoder.c_str();
        native.model_config.whisper.decoder = owner->decoder.c_str();
        native.model_config.whisper.language = owner->language.c_str();
        native.model_config.whisper.task = "transcribe";
        native.model_config.whisper.tail_paddings = -1;
        break;
      case STT_TTS_ASR_ZIPFORMER_TRANSDUCER:
        if (!ExistingFile(owner->encoder) || !ExistingFile(owner->decoder) ||
            !ExistingFile(owner->joiner)) {
          return Fail(error, STT_TTS_INVALID_ARGUMENT,
                      "Zipformer requires encoder, decoder, and joiner files.");
        }
        native.model_config.transducer.encoder = owner->encoder.c_str();
        native.model_config.transducer.decoder = owner->decoder.c_str();
        native.model_config.transducer.joiner = owner->joiner.c_str();
        break;
      case STT_TTS_ASR_ZIPFORMER_CTC:
        if (!ExistingFile(owner->model_path)) {
          return Fail(error, STT_TTS_INVALID_ARGUMENT,
                      "Zipformer CTC model file is missing.");
        }
        native.model_config.zipformer_ctc.model = owner->model_path.c_str();
        break;
      default:
        return Fail(error, STT_TTS_INVALID_ARGUMENT, "Unsupported ASR family.");
    }

    owner->model.reset(SherpaOnnxCreateOfflineRecognizer(&native));
    if (!owner->model) {
      return Fail(error, STT_TTS_MODEL_LOAD_FAILED,
                  "sherpa-onnx rejected the ASR model configuration.");
    }
    *out = owner.release();
    return STT_TTS_OK;
  });
}

int32_t stt_tts_asr_transcribe(SttTtsAsr *asr, const float *pcm,
                              int32_t sample_count, SttTtsText **out,
                              SttTtsError *error) noexcept {
  if (out != nullptr) *out = nullptr;
  return Guard(error, STT_TTS_INFERENCE_FAILED, [&]() -> int32_t {
    if (asr == nullptr || pcm == nullptr || out == nullptr ||
        sample_count < 1 || sample_count > STT_TTS_MAX_PCM_SAMPLES) {
      return Fail(error, STT_TTS_INVALID_ARGUMENT,
                  "Expected a live ASR handle and 1..960000 PCM samples.");
    }
    for (int32_t index = 0; index < sample_count; ++index) {
      if (!FiniteInRange(pcm[index], -1.0f, 1.0f)) {
        return Fail(error, STT_TTS_INVALID_ARGUMENT,
                    "PCM must be finite normalized float32 in [-1, 1].");
      }
    }
    std::lock_guard<std::mutex> lock(asr->inference_mutex);
    StreamPtr stream(SherpaOnnxCreateOfflineStream(asr->model.get()));
    if (!stream) {
      return Fail(error, STT_TTS_INFERENCE_FAILED, "Could not create ASR stream.");
    }
    SherpaOnnxAcceptWaveformOffline(stream.get(), 16000, pcm, sample_count);
    SherpaOnnxDecodeOfflineStream(asr->model.get(), stream.get());
    ResultPtr result(SherpaOnnxGetOfflineStreamResult(stream.get()));
    if (!result || result->text == nullptr) {
      return Fail(error, STT_TTS_INFERENCE_FAILED, "ASR returned no text result.");
    }
    // Apply the same transfer ceiling as the Dart boundary before allocating
    // another copy. The upstream snapshot remains RAII-owned during validation.
    std::size_t size = 0;
    while (size <= STT_TTS_MAX_TRANSCRIPT_BYTES && result->text[size] != '\0') {
      ++size;
    }
    if (size > STT_TTS_MAX_TRANSCRIPT_BYTES || !ValidUtf8(result->text, size)) {
      return Fail(error, STT_TTS_INFERENCE_FAILED,
                  "ASR returned oversized text or invalid UTF-8.");
    }
    auto text = std::make_unique<SttTtsText>();
    text->value.assign(result->text, size);
    *out = text.release();
    return STT_TTS_OK;
  });
}

void stt_tts_asr_destroy(SttTtsAsr *asr) noexcept { delete asr; }

const char *stt_tts_text_data(const SttTtsText *text) noexcept {
  return text == nullptr ? nullptr : text->value.c_str();
}

int32_t stt_tts_text_size(const SttTtsText *text) noexcept {
  return text == nullptr ? 0 : static_cast<int32_t>(text->value.size());
}

void stt_tts_text_destroy(SttTtsText *text) noexcept { delete text; }

int32_t stt_tts_tts_create(const SttTtsTtsConfig *config, SttTtsTts **out,
                          SttTtsError *error) noexcept {
  if (out != nullptr) *out = nullptr;
  return Guard(error, STT_TTS_MODEL_LOAD_FAILED, [&]() -> int32_t {
    if (config == nullptr || out == nullptr) {
      return Fail(error, STT_TTS_INVALID_ARGUMENT, "TTS config/output is null.");
    }
    if (config->struct_size != sizeof(SttTtsTtsConfig) ||
        config->abi_version != STT_TTS_AUDIO_ABI_VERSION || !CompatibleSherpa()) {
      return Fail(error, STT_TTS_ABI_MISMATCH,
                  "Expected bridge ABI 1 and sherpa-onnx 1.13.8.");
    }
    if (config->num_threads < 1 || config->num_threads > 8 ||
        !FiniteInRange(config->noise_scale, 0.0001f, 4.0f) ||
        !FiniteInRange(config->noise_scale_w, 0.0001f, 4.0f) ||
        !FiniteInRange(config->length_scale, 0.25f, 4.0f)) {
      return Fail(error, STT_TTS_INVALID_ARGUMENT,
                  "Invalid TTS thread count or synthesis scale.");
    }

    auto owner = std::make_unique<SttTtsTts>();
    if (!CopyConfigString(config->model_path, owner->model_path) ||
        !CopyConfigString(config->tokens_path, owner->tokens) ||
        !CopyConfigString(config->lexicon_path, owner->lexicon) ||
        !CopyConfigString(config->espeak_data_dir, owner->espeak_data) ||
        !CopyConfigString(config->rule_fsts, owner->rule_fsts) ||
        !CopyConfigString(config->rule_fars, owner->rule_fars)) {
      return Fail(error, STT_TTS_INVALID_ARGUMENT,
                  "TTS configuration contains invalid UTF-8 or a long path.");
    }
    if (!ExistingFile(owner->model_path) || !ExistingFile(owner->tokens) ||
        (!owner->espeak_data.empty() &&
         !ExistingDirectory(owner->espeak_data)) ||
        (!owner->lexicon.empty() && !ExistingFile(owner->lexicon)) ||
        (owner->espeak_data.empty() && !ExistingFile(owner->lexicon)) ||
        !ExistingFileList(owner->rule_fsts) ||
        !ExistingFileList(owner->rule_fars)) {
      return Fail(error, STT_TTS_INVALID_ARGUMENT,
                  "TTS requires model/tokens and valid lexicon or espeak data.");
    }

    SherpaOnnxOfflineTtsConfig native{};
    native.model.vits.model = owner->model_path.c_str();
    native.model.vits.tokens = owner->tokens.c_str();
    native.model.vits.lexicon = owner->lexicon.c_str();
    native.model.vits.data_dir = owner->espeak_data.c_str();
    native.model.vits.noise_scale = config->noise_scale;
    native.model.vits.noise_scale_w = config->noise_scale_w;
    native.model.vits.length_scale = config->length_scale;
    native.model.provider = "cpu";
    native.model.num_threads = config->num_threads;
    native.model.debug = 0;
    native.rule_fsts = owner->rule_fsts.c_str();
    native.rule_fars = owner->rule_fars.c_str();
    native.max_num_sentences = 1;
    native.silence_scale = 0.2f;
    owner->model.reset(SherpaOnnxCreateOfflineTts(&native));
    if (!owner->model) {
      return Fail(error, STT_TTS_MODEL_LOAD_FAILED,
                  "sherpa-onnx rejected the VITS/Piper model configuration.");
    }
    owner->sample_rate = SherpaOnnxOfflineTtsSampleRate(owner->model.get());
    owner->num_speakers = SherpaOnnxOfflineTtsNumSpeakers(owner->model.get());
    if (owner->sample_rate < 8000 || owner->sample_rate > 192000 ||
        owner->num_speakers < 1) {
      return Fail(error, STT_TTS_MODEL_LOAD_FAILED,
                  "TTS model has an invalid output rate or speaker count.");
    }
    *out = owner.release();
    return STT_TTS_OK;
  });
}

int32_t stt_tts_tts_sample_rate(const SttTtsTts *tts) noexcept {
  return tts == nullptr ? 0 : tts->sample_rate;
}

int32_t stt_tts_tts_num_speakers(const SttTtsTts *tts) noexcept {
  return tts == nullptr ? 0 : tts->num_speakers;
}

int32_t stt_tts_tts_synthesize(SttTtsTts *tts, const char *text,
                              int32_t text_size, int32_t speaker_id,
                              float speed, SttTtsAudio **out,
                              SttTtsError *error) noexcept {
  if (out != nullptr) *out = nullptr;
  return Guard(error, STT_TTS_INFERENCE_FAILED, [&]() -> int32_t {
    if (tts == nullptr || out == nullptr || text == nullptr || text_size < 1 ||
        text_size > STT_TTS_MAX_TEXT_BYTES ||
        !FiniteInRange(speed, 0.25f, 4.0f)) {
      return Fail(error, STT_TTS_INVALID_ARGUMENT,
                  "Expected a TTS handle, 1..4096 UTF-8 bytes and speed .25..4.");
    }
    if (speaker_id < 0 || speaker_id >= tts->num_speakers ||
        !ValidUtf8(text, static_cast<std::size_t>(text_size))) {
      return Fail(error, STT_TTS_INVALID_ARGUMENT,
                  "Unsupported speaker ID, invalid UTF-8, or embedded NUL.");
    }
    const std::string input(text, static_cast<std::size_t>(text_size));
    std::lock_guard<std::mutex> lock(tts->inference_mutex);
    SherpaOnnxGenerationConfig generation{};
    generation.sid = speaker_id;
    generation.speed = speed;
    generation.silence_scale = 0.2f;
    AudioBudget budget;
    GeneratedPtr generated(SherpaOnnxOfflineTtsGenerateWithConfig(
        tts->model.get(), input.c_str(), &generation, CheckAudioBudget, &budget));
    if (budget.exceeded || !generated || generated->samples == nullptr ||
        generated->n < 1 || generated->n > kMaxGeneratedSamples ||
        generated->sample_rate != tts->sample_rate) {
      return Fail(error, STT_TTS_INFERENCE_FAILED,
                  "TTS returned empty, oversized, or inconsistent audio.");
    }
    for (int32_t index = 0; index < generated->n; ++index) {
      if (!std::isfinite(generated->samples[index])) {
        return Fail(error, STT_TTS_INFERENCE_FAILED,
                    "TTS returned nonfinite PCM samples.");
      }
    }
    // Do not copy this buffer. The wrapper owns the entire sherpa C result.
    auto audio = std::make_unique<SttTtsAudio>();
    audio->generated = std::move(generated);
    *out = audio.release();
    return STT_TTS_OK;
  });
}

void stt_tts_tts_destroy(SttTtsTts *tts) noexcept { delete tts; }

const float *stt_tts_audio_samples(const SttTtsAudio *audio) noexcept {
  return audio == nullptr ? nullptr : audio->generated->samples;
}

int32_t stt_tts_audio_sample_count(const SttTtsAudio *audio) noexcept {
  return audio == nullptr ? 0 : audio->generated->n;
}

int32_t stt_tts_audio_sample_rate(const SttTtsAudio *audio) noexcept {
  return audio == nullptr ? 0 : audio->generated->sample_rate;
}

void stt_tts_audio_destroy(SttTtsAudio *audio) noexcept { delete audio; }

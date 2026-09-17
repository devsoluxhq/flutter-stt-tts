#ifndef STT_TTS_AUDIO_H_
#define STT_TTS_AUDIO_H_

#include <stdint.h>

#if defined(_WIN32)
#if defined(STT_TTS_AUDIO_BUILD)
#define STT_TTS_API __declspec(dllexport)
#else
#define STT_TTS_API __declspec(dllimport)
#endif
#elif defined(__APPLE__)
#define STT_TTS_API __attribute__((visibility("default"), used))
#else
#define STT_TTS_API __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
#define STT_TTS_NOEXCEPT noexcept
extern "C" {
#else
#define STT_TTS_NOEXCEPT
#endif

#define STT_TTS_AUDIO_ABI_VERSION 1u
#define STT_TTS_ERROR_MESSAGE_CAPACITY 512
#define STT_TTS_MAX_PCM_SAMPLES 960000
#define STT_TTS_MAX_TEXT_BYTES 4096
#define STT_TTS_MAX_TRANSCRIPT_BYTES 1048576

typedef enum SttTtsStatus {
  STT_TTS_OK = 0,
  STT_TTS_INVALID_ARGUMENT = 1,
  STT_TTS_ABI_MISMATCH = 2,
  STT_TTS_MODEL_LOAD_FAILED = 3,
  STT_TTS_INFERENCE_FAILED = 4,
  STT_TTS_OUT_OF_MEMORY = 5,
  STT_TTS_INTERNAL_ERROR = 6
} SttTtsStatus;

typedef enum SttTtsAsrFamily {
  STT_TTS_ASR_WHISPER = 1,
  STT_TTS_ASR_ZIPFORMER_TRANSDUCER = 2,
  STT_TTS_ASR_ZIPFORMER_CTC = 3
} SttTtsAsrFamily;

typedef struct SttTtsError {
  int32_t code;
  char message[STT_TTS_ERROR_MESSAGE_CAPACITY];
} SttTtsError;

/* All paths are existing local UTF-8 filesystem paths. Configuration strings
 * are copied during create and may be released immediately after it returns.
 * CPU is the fixed provider in ABI v1. Model manifest validation is upstream
 * of this interface; raw asset names are not native filesystem paths. */
typedef struct SttTtsAsrConfig {
  uint32_t struct_size;
  uint32_t abi_version;
  int32_t family;
  int32_t num_threads;
  int32_t feature_dim;
  const char *encoder_path;
  const char *decoder_path;
  const char *joiner_path;
  const char *model_path;
  const char *tokens_path;
  const char *language;
} SttTtsAsrConfig;

typedef struct SttTtsTtsConfig {
  uint32_t struct_size;
  uint32_t abi_version;
  int32_t num_threads;
  const char *model_path;
  const char *tokens_path;
  const char *lexicon_path;
  const char *espeak_data_dir;
  const char *rule_fsts;
  const char *rule_fars;
  float noise_scale;
  float noise_scale_w;
  float length_scale;
} SttTtsTtsConfig;

typedef struct SttTtsAsr SttTtsAsr;
typedef struct SttTtsTts SttTtsTts;
typedef struct SttTtsText SttTtsText;
typedef struct SttTtsAudio SttTtsAudio;

STT_TTS_API uint32_t stt_tts_audio_abi_version(void) STT_TTS_NOEXCEPT;
STT_TTS_API const char *stt_tts_sherpa_version(void) STT_TTS_NOEXCEPT;

/* Returns a status code. All out pointers are set to NULL before fallible work.
 * error may be NULL; otherwise it is caller-owned and reset on every call.
 * Every blocking inference belongs on a worker isolate, never the UI isolate.
 * Each model handle has one owner; destroy must follow completion of all calls.
 * Never use a handle after destroy, nor free it with a different allocator. */
STT_TTS_API int32_t stt_tts_asr_create(
    const SttTtsAsrConfig *config, SttTtsAsr **out,
    SttTtsError *error) STT_TTS_NOEXCEPT;
STT_TTS_API int32_t stt_tts_asr_transcribe(
    SttTtsAsr *asr, const float *pcm, int32_t sample_count,
    SttTtsText **out, SttTtsError *error) STT_TTS_NOEXCEPT;
STT_TTS_API void stt_tts_asr_destroy(SttTtsAsr *asr) STT_TTS_NOEXCEPT;

/* Input: 16,000 Hz mono finite float32 in [-1, 1], 1..960000 samples.
 * Text data is UTF-8, NUL-terminated; size excludes that terminator and is at
 * most STT_TTS_MAX_TRANSCRIPT_BYTES. Oversized native text is rejected before
 * this bridge copies it into an owned result.
 * Borrowed data remains valid only until the matching text_destroy. */
STT_TTS_API const char *stt_tts_text_data(
    const SttTtsText *text) STT_TTS_NOEXCEPT;
STT_TTS_API int32_t stt_tts_text_size(
    const SttTtsText *text) STT_TTS_NOEXCEPT;
STT_TTS_API void stt_tts_text_destroy(SttTtsText *text) STT_TTS_NOEXCEPT;

STT_TTS_API int32_t stt_tts_tts_create(
    const SttTtsTtsConfig *config, SttTtsTts **out,
    SttTtsError *error) STT_TTS_NOEXCEPT;
STT_TTS_API int32_t stt_tts_tts_sample_rate(
    const SttTtsTts *tts) STT_TTS_NOEXCEPT;
STT_TTS_API int32_t stt_tts_tts_num_speakers(
    const SttTtsTts *tts) STT_TTS_NOEXCEPT;
/* text_size: explicit UTF-8 byte count, 1..4096, excluding a NUL terminator.
 * Embedded NUL and invalid UTF-8 are rejected. The text need not be terminated.
 * speaker_id must be a supported zero-based ID; speed is finite in [0.25, 4].
 * Synthesis is synchronous and cannot be forcibly interrupted by this ABI. */
STT_TTS_API int32_t stt_tts_tts_synthesize(
    SttTtsTts *tts, const char *text, int32_t text_size,
    int32_t speaker_id, float speed, SttTtsAudio **out,
    SttTtsError *error) STT_TTS_NOEXCEPT;
STT_TTS_API void stt_tts_tts_destroy(SttTtsTts *tts) STT_TTS_NOEXCEPT;

/* Samples are borrowed from the owning sherpa C result. No native PCM copy is
 * added by this bridge. Borrowed samples expire at audio_destroy. A safe Dart
 * Float32List convenience method MUST copy them before destroying the result.
 * Every returned sample is finite. Output gain is model-specific; the playback
 * adapter applies its clipping/limiting policy when converting to device PCM.
 * Always use the returned sample rate: it is generally different from 16 kHz. */
STT_TTS_API const float *stt_tts_audio_samples(
    const SttTtsAudio *audio) STT_TTS_NOEXCEPT;
STT_TTS_API int32_t stt_tts_audio_sample_count(
    const SttTtsAudio *audio) STT_TTS_NOEXCEPT;
STT_TTS_API int32_t stt_tts_audio_sample_rate(
    const SttTtsAudio *audio) STT_TTS_NOEXCEPT;
STT_TTS_API void stt_tts_audio_destroy(SttTtsAudio *audio) STT_TTS_NOEXCEPT;

#ifdef __cplusplus
}
#endif

#endif  /* STT_TTS_AUDIO_H_ */

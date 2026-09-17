#include "stt_tts_openai.h"
// Keep a real dependency edge so AGP packages the imported Rust shared library.
uint32_t stt_tts_openai_packaging_abi(void) { return stt_openai_abi_version(); }

#ifndef STT_TTS_OPENAI_H
#define STT_TTS_OPENAI_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

// ABI 1. A handle and every call on it belong to exactly one Dart worker isolate.
// Request data is copied during start. No Rust task retains caller memory.
// UTF-8 prompt <=64 KiB; JSON request <=400 KiB including worst-case escapes.
// poll never blocks: event 0=pending, 1=UTF-8 delta, 2=done, 100+error=failure.
// status 0=success, -1=invalid argument/state, -2=panic, -3=buffer too small.
// Each output length is <= capacity on success. The caller owns its buffer.
// start rejects a second job; cancel aborts and drops the old receiver.
// destroy cancels and releases the handle; its pointer must never be reused.
typedef struct SttOpenAiContext SttOpenAiContext;
uint32_t stt_openai_abi_version(void);
SttOpenAiContext *stt_openai_create(void);
int32_t stt_openai_start(SttOpenAiContext *, const uint8_t *, size_t);
int32_t stt_openai_poll(SttOpenAiContext *, uint8_t *, size_t,
                       size_t *written, uint32_t *event);
int32_t stt_openai_cancel(SttOpenAiContext *);
void stt_openai_destroy(SttOpenAiContext *);

// Native failure values, stable across Dart and Rust.
// 1=authentication, 2=permissionDenied, 3=network, 4=timeout,
// 5=rateLimited, 6=unavailable, 7=configuration, 8=contentRefused,
// 9=protocol, 10=resourceLimit, 11=cancelled, 12=internal.
#ifdef __cplusplus
}
#endif
#endif

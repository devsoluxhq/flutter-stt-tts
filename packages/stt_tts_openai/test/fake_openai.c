// Deterministic ABI test double. This does not test Rust, TLS or OpenAI.
#include "../native/include/stt_tts_openai.h"
#include <stdlib.h>
#include <string.h>
#include <stdatomic.h>
struct SttOpenAiContext { int cursor; int mode; int active; };
static _Atomic int live_contexts;
int stt_openai_test_live_contexts(void) { return atomic_load(&live_contexts); }
uint32_t stt_openai_abi_version(void) { return 1; }
SttOpenAiContext *stt_openai_create(void) {
  SttOpenAiContext *p = calloc(1, sizeof(*p));
  if (p) atomic_fetch_add(&live_contexts, 1);
  return p;
}
int32_t stt_openai_start(SttOpenAiContext *p, const uint8_t *s, size_t n) {
  if (!p || !s || p->active || n > 400 * 1024) return -1;
  char *copy = malloc(n + 1);
  if (!copy) return -1;
  memcpy(copy, s, n); copy[n] = 0;
  p->mode = strstr(copy, "test-refusal") ? 8 : strstr(copy, "test-network") ? 3 : strstr(copy, "test-pending") ? 99 : 0;
  free(copy); p->cursor = 0; p->active = 1; return 0;
}
int32_t stt_openai_poll(SttOpenAiContext *p, uint8_t *s, size_t n, size_t *written, uint32_t *event) {
  if (!p || !s || !written || !event || !p->active) return -1;
  *written = 0; *event = 0;
  if (p->mode == 99) return 0;
  if (p->mode) { *event = (uint32_t)(100 + p->mode); p->active = 0; return 0; }
  const char *text = p->cursor == 0 ? "Hello. " : "Gr\303\274\303\237e.";
  if (p->cursor++ >= 2) { *event = 2; p->active = 0; return 0; }
  size_t length = strlen(text);
  if (length > n) return -3;
  memcpy(s, text, length); *written = length; *event = 1; return 0;
}
int32_t stt_openai_cancel(SttOpenAiContext *p) { if (!p) return -1; p->active = 0; return 0; }
void stt_openai_destroy(SttOpenAiContext *p) { if (p) { atomic_fetch_sub(&live_contexts, 1); free(p); } }

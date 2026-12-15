/* kestrel-core C ABI. Hand-written for the scaffold; cbindgen generation is tracked in the backlog. */
#ifndef KESTREL_H
#define KESTREL_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct KestrelBuffer KestrelBuffer;

const char *kestrel_version(void);
KestrelBuffer *kestrel_buffer_new(void);
void kestrel_buffer_free(KestrelBuffer *buf);
bool kestrel_buffer_insert(KestrelBuffer *buf, size_t char_idx, const char *utf8);
size_t kestrel_buffer_len_chars(const KestrelBuffer *buf);

#ifdef __cplusplus
}
#endif

#endif /* KESTREL_H */

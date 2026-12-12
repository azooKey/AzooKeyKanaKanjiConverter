#ifndef AZK_RECURRENT_CHECKPOINT_H
#define AZK_RECURRENT_CHECKPOINT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// AZK4 v1 is the Desktop trial's lossily compressed RWKV-7 checkpoint format.
size_t azk_rwkv7_int4_size(size_t native_size);
bool azk_rwkv7_is_int4(const uint8_t *input, size_t size);
size_t azk_rwkv7_native_size(const uint8_t *input, size_t size);
bool azk_rwkv7_pack_int4(const uint8_t *input, size_t size, uint8_t *output, size_t capacity);
bool azk_rwkv7_unpack_int4(const uint8_t *input, size_t size, uint8_t *output, size_t capacity);

#ifdef __cplusplus
}
#endif

#endif

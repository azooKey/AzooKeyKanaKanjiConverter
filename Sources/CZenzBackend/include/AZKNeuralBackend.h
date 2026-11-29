#ifndef AZK_NEURAL_BACKEND_H
#define AZK_NEURAL_BACKEND_H

// Private implementation detail of AZKKC. Standalone use is unsupported.
// The C API and ABI have no compatibility guarantees across releases.
// Use the backend binary pinned by the matching AZKKC release.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct azk_model azk_model;
typedef struct azk_context azk_context;

// Pointers and serialized state belong to the backend that created them.
// The logits buffer is valid until the next decode or context destruction.
typedef struct {
    uint32_t size;
    const char *revision;
    azk_model *(*load_model)(const char *path, bool cpu_only);
    void (*free_model)(azk_model *);
    int32_t (*vocab_size)(const azk_model *);
    int32_t (*bos)(const azk_model *);
    int32_t (*eos)(const azk_model *);
    int32_t (*tokenize)(const azk_model *, const char *, int32_t, int32_t *, int32_t, bool add_bos);
    int32_t (*token_piece)(const azk_model *, int32_t, char *, int32_t);
    azk_context *(*create_context)(azk_model *, int32_t threads, bool recurrent_history, bool cpu_only);
    void (*free_context)(azk_context *);
    int32_t (*decode)(azk_context *, const int32_t *, int32_t count, int32_t position, int32_t sequence, int32_t logits_start);
    float *(*logits)(azk_context *);
    bool (*remove_sequence)(azk_context *, int32_t sequence, int32_t start, int32_t end);
    void (*copy_sequence)(azk_context *, int32_t source, int32_t target, int32_t start, int32_t end);
    int32_t (*sequence_position)(azk_context *, int32_t sequence);
    size_t (*state_size)(azk_context *, int32_t sequence);
    size_t (*read_state)(azk_context *, uint8_t *, size_t, int32_t sequence);
    size_t (*write_state)(azk_context *, const uint8_t *, size_t, int32_t sequence);
} azk_neural_api_v1;

typedef const azk_neural_api_v1 *(*azk_neural_entry_v1)(void);

#ifdef __cplusplus
extern "C" {
#endif
const azk_neural_api_v1 *azk_neural_backend_v1(void);
const azk_neural_api_v1 *azk_linked_neural_backend_v1(void);
#ifdef __cplusplus
}
#endif

#endif

#include "AZKNeuralBackend.h"

#if !defined(AZK_ZENZ_BACKEND_ENABLED) && !defined(AZK_NAGAMOCHI_BACKEND)

const azk_neural_api_v1 *azk_linked_neural_backend_v1(void) {
    return NULL;
}

#else

#if defined(AZK_ZENZ_BUNDLED_LLAMA) || defined(AZK_NAGAMOCHI_BACKEND)
#include "llama.h"
#include "ggml-backend.h"
#define AZK_ENTRY azk_neural_backend_v1
#if defined(AZK_NAGAMOCHI_BACKEND)
#define AZK_REVISION "b9637-azookey.1"
#else
#define AZK_REVISION "b4846"
#endif
#else
#if defined(__APPLE__)
#include <llama/llama.h>
#include <llama/ggml-backend.h>
#else
#include "../llama.cpp/llama.h"
#include "../llama.cpp/ggml-backend.h"
#endif
#define AZK_ENTRY azk_linked_neural_backend_v1
#define AZK_REVISION "linked"
#endif

#include <stdlib.h>
#if defined(_WIN32)
#include <windows.h>
#else
#include <pthread.h>
#endif

#define AZK_BATCH_SIZE 512

struct azk_context {
    struct llama_context *llama;
    struct llama_batch batch;
};

#if defined(_WIN32)
static BOOL CALLBACK initialize(PINIT_ONCE once, PVOID param, PVOID *context) {
    (void)once;
    (void)param;
    (void)context;
    llama_backend_init();
    return TRUE;
}

static void initialize_backend(void) {
    static INIT_ONCE initialized = INIT_ONCE_STATIC_INIT;
    InitOnceExecuteOnce(&initialized, initialize, NULL, NULL);
}
#else
static void initialize_backend(void) {
    static pthread_once_t initialized = PTHREAD_ONCE_INIT;
    pthread_once(&initialized, llama_backend_init);
}
#endif

static azk_model *load_model(const char *path, bool cpu_only) {
    initialize_backend();
    struct llama_model_params params = llama_model_default_params();
    params.use_mmap = true;
    ggml_backend_dev_t cpu_devices[] = { NULL, NULL };
    if (cpu_only) {
        cpu_devices[0] = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU);
        if (!cpu_devices[0]) {
            return NULL;
        }
        params.devices = cpu_devices;
        params.n_gpu_layers = 0;
        params.split_mode = LLAMA_SPLIT_MODE_NONE;
    }
    struct llama_model *model = llama_model_load_from_file(path, params);
    if (!model) {
        return NULL;
    }
    if (!llama_model_get_vocab(model)
#if defined(AZK_NAGAMOCHI_BACKEND)
            || !llama_model_is_recurrent(model)
#endif
    ) {
        llama_model_free(model);
        return NULL;
    }
    return (azk_model *)model;
}

static void free_model(azk_model *model) {
    llama_model_free((struct llama_model *)model);
}

static const struct llama_vocab *vocab(const azk_model *model) {
    return llama_model_get_vocab((const struct llama_model *)model);
}

static int32_t vocab_size(const azk_model *model) {
    return llama_vocab_n_tokens(vocab(model));
}

static int32_t bos(const azk_model *model) {
    return llama_vocab_bos(vocab(model));
}

static int32_t eos(const azk_model *model) {
    return llama_vocab_eos(vocab(model));
}

static int32_t tokenize(const azk_model *model, const char *text, int32_t length, int32_t *tokens, int32_t capacity, bool add_bos) {
    return llama_tokenize(vocab(model), text, length, tokens, capacity, add_bos, false);
}

static int32_t token_piece(const azk_model *model, int32_t token, char *buffer, int32_t capacity) {
    return llama_token_to_piece(vocab(model), token, buffer, capacity, 0, false);
}

static azk_context *create_context(azk_model *model, int32_t threads, bool recurrent_history, bool cpu_only) {
    struct llama_context_params params = llama_context_default_params();
    params.n_ctx = 512;
    params.n_batch = AZK_BATCH_SIZE;
    params.n_threads = threads;
    params.n_threads_batch = threads;
    params.no_perf = true;
    params.offload_kqv = !cpu_only;
#if defined(AZK_NAGAMOCHI_BACKEND)
    // Evaluation and prediction, plus prompt, live, staging, and checkpoint state
    // when the caller opts in to the Desktop history path.
    params.n_seq_max = recurrent_history ? 6 : 2;
    if (recurrent_history) {
        params.n_ctx = AZK_BATCH_SIZE * params.n_seq_max;
    }
    params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED;
    params.n_ubatch = 256;
#else
    if (recurrent_history) {
        return NULL;
    }
    params.flash_attn = true;
    params.n_ubatch = 64;
#endif
    struct llama_context *llama = llama_init_from_model((struct llama_model *)model, params);
    if (!llama) {
        return NULL;
    }
    azk_context *context = malloc(sizeof(*context));
    if (!context) {
        llama_free(llama);
        return NULL;
    }
    context->llama = llama;
    context->batch = llama_batch_init(AZK_BATCH_SIZE, 0, 1);
    return context;
}

static void free_context(azk_context *context) {
    llama_batch_free(context->batch);
    llama_free(context->llama);
    free(context);
}

static int32_t decode(azk_context *context, const int32_t *tokens, int32_t count, int32_t position, int32_t sequence, int32_t logits_start) {
    if (count <= 0 || count > AZK_BATCH_SIZE) {
        return -1;
    }
    struct llama_batch *batch = &context->batch;
    batch->n_tokens = count;
    for (int32_t i = 0; i < count; ++i) {
        batch->token[i] = tokens[i];
        batch->pos[i] = position + i;
        batch->n_seq_id[i] = 1;
        batch->seq_id[i][0] = sequence;
        batch->logits[i] = i >= logits_start;
    }
    return llama_decode(context->llama, *batch);
}

static float *logits(azk_context *context) {
    return llama_get_logits(context->llama);
}

static bool remove_sequence(azk_context *context, int32_t sequence, int32_t start, int32_t end) {
#if defined(AZK_NAGAMOCHI_BACKEND)
    return llama_memory_seq_rm(llama_get_memory(context->llama), sequence, start, end);
#else
    return llama_kv_cache_seq_rm(context->llama, sequence, start, end);
#endif
}

static void copy_sequence(azk_context *context, int32_t source, int32_t target, int32_t start, int32_t end) {
#if defined(AZK_NAGAMOCHI_BACKEND)
    llama_memory_seq_cp(llama_get_memory(context->llama), source, target, start, end);
#else
    llama_kv_cache_seq_cp(context->llama, source, target, start, end);
#endif
}

static int32_t sequence_position(azk_context *context, int32_t sequence) {
#if defined(AZK_NAGAMOCHI_BACKEND)
    return llama_memory_seq_pos_max(llama_get_memory(context->llama), sequence);
#else
    return llama_kv_cache_seq_pos_max(context->llama, sequence);
#endif
}

static size_t state_size(azk_context *context, int32_t sequence) {
    return llama_state_seq_get_size(context->llama, sequence);
}

static size_t read_state(azk_context *context, uint8_t *buffer, size_t size, int32_t sequence) {
    return llama_state_seq_get_data(context->llama, buffer, size, sequence);
}

static size_t write_state(azk_context *context, const uint8_t *buffer, size_t size, int32_t sequence) {
    size_t written = llama_state_seq_set_data(context->llama, buffer, size, sequence);
    llama_synchronize(context->llama);
    return written;
}

const azk_neural_api_v1 *AZK_ENTRY(void) {
    static const azk_neural_api_v1 api = {
        .size = sizeof(azk_neural_api_v1),
        .revision = AZK_REVISION,
        .load_model = load_model,
        .free_model = free_model,
        .vocab_size = vocab_size,
        .bos = bos,
        .eos = eos,
        .tokenize = tokenize,
        .token_piece = token_piece,
        .create_context = create_context,
        .free_context = free_context,
        .decode = decode,
        .logits = logits,
        .remove_sequence = remove_sequence,
        .copy_sequence = copy_sequence,
        .sequence_position = sequence_position,
        .state_size = state_size,
        .read_state = read_state,
        .write_state = write_state,
    };
    return &api;
}

#endif

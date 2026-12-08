#include "cua_shims.h"

#include <dlfcn.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#if defined(__has_include) && __has_include(<llama.h>)
#define CUA_HAS_LLAMA_HEADER 1
#include <llama.h>
#else
#define CUA_HAS_LLAMA_HEADER 0
#endif

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

#if CUA_HAS_LLAMA_HEADER

typedef void (*fn_log_set)(ggml_log_callback, void *);
typedef void (*fn_backend_init)(void);
typedef struct llama_model_params (*fn_model_default_params)(void);
typedef struct llama_context_params (*fn_context_default_params)(void);
typedef struct llama_sampler_chain_params (*fn_sampler_chain_default_params)(void);
typedef struct llama_model * (*fn_model_load_from_file)(const char *, struct llama_model_params);
typedef void (*fn_model_free)(struct llama_model *);
typedef struct llama_context * (*fn_init_from_model)(struct llama_model *, struct llama_context_params);
typedef void (*fn_free)(struct llama_context *);
typedef const struct llama_vocab * (*fn_model_get_vocab)(const struct llama_model *);
typedef int32_t (*fn_vocab_n_tokens)(const struct llama_vocab *);
typedef bool (*fn_vocab_is_eog)(const struct llama_vocab *, llama_token);
typedef int32_t (*fn_tokenize)(const struct llama_vocab *, const char *, int32_t, llama_token *, int32_t, bool, bool);
typedef int32_t (*fn_token_to_piece)(const struct llama_vocab *, llama_token, char *, int32_t, int32_t, bool);
typedef struct llama_batch (*fn_batch_get_one)(llama_token *, int32_t);
typedef int32_t (*fn_decode)(struct llama_context *, struct llama_batch);
typedef float * (*fn_get_logits_ith)(struct llama_context *, int32_t);
typedef llama_memory_t (*fn_get_memory)(const struct llama_context *);
typedef void (*fn_memory_clear)(llama_memory_t, bool);
typedef struct llama_sampler * (*fn_sampler_chain_init)(struct llama_sampler_chain_params);
typedef void (*fn_sampler_chain_add)(struct llama_sampler *, struct llama_sampler *);
typedef struct llama_sampler * (*fn_sampler_init_grammar)(const struct llama_vocab *, const char *, const char *);
typedef struct llama_sampler * (*fn_sampler_init_greedy)(void);
typedef llama_token (*fn_sampler_sample)(struct llama_sampler *, struct llama_context *, int32_t);
typedef void (*fn_sampler_accept)(struct llama_sampler *, llama_token);
typedef void (*fn_sampler_free)(struct llama_sampler *);

typedef struct {
    void *handle;
    bool  probed;
    bool  ready;
    bool  backend_started;

    fn_log_set                      log_set;
    fn_backend_init                 backend_init;
    fn_model_default_params         model_default_params;
    fn_context_default_params       context_default_params;
    fn_sampler_chain_default_params sampler_chain_default_params;
    fn_model_load_from_file         model_load_from_file;
    fn_model_free                   model_free;
    fn_init_from_model              init_from_model;
    fn_free                         free_ctx;
    fn_model_get_vocab              model_get_vocab;
    fn_vocab_n_tokens               vocab_n_tokens;
    fn_vocab_is_eog                 vocab_is_eog;
    fn_tokenize                     tokenize;
    fn_token_to_piece               token_to_piece;
    fn_batch_get_one                batch_get_one;
    fn_decode                       decode;
    fn_get_logits_ith               get_logits_ith;
    fn_get_memory                   get_memory;
    fn_memory_clear                 memory_clear;
    fn_sampler_chain_init           sampler_chain_init;
    fn_sampler_chain_add            sampler_chain_add;
    fn_sampler_init_grammar         sampler_init_grammar;
    fn_sampler_init_greedy          sampler_init_greedy;
    fn_sampler_sample               sampler_sample;
    fn_sampler_accept               sampler_accept;
    fn_sampler_free                 sampler_free;

    struct llama_model   *model;
    struct llama_context *ctx;
} LlamaDyn;

static LlamaDyn g_llama;

#define LOAD_SYM(field, name) do { \
    g_llama.field = dlsym(g_llama.handle, name); \
    if (!g_llama.field) return false; \
} while (0)

static void quiet_llama_log(enum ggml_log_level level, const char *text, void *user_data) {
    (void)level; (void)text; (void)user_data;
}

static bool llama_ensure_loaded_lib(void) {
    if (g_llama.probed) return g_llama.ready;
    g_llama.probed = true;

    const char *env_path = getenv("DIRI_CUA_LLAMA_LIB");
    const char *cands[] = {
        env_path,
        "/opt/homebrew/lib/libllama.dylib",
        "/usr/local/lib/libllama.dylib",
        "libllama.dylib",
        "libllama.so",
    };
    for (size_t i = 0; i < sizeof(cands) / sizeof(cands[0]); i++) {
        if (!cands[i] || !cands[i][0]) continue;
        g_llama.handle = dlopen(cands[i], RTLD_LAZY | RTLD_LOCAL);
        if (g_llama.handle) break;
    }
    if (!g_llama.handle) return false;

    g_llama.log_set = dlsym(g_llama.handle, "llama_log_set");
    LOAD_SYM(backend_init, "llama_backend_init");
    LOAD_SYM(model_default_params, "llama_model_default_params");
    LOAD_SYM(context_default_params, "llama_context_default_params");
    LOAD_SYM(sampler_chain_default_params, "llama_sampler_chain_default_params");
    LOAD_SYM(model_load_from_file, "llama_model_load_from_file");
    LOAD_SYM(model_free, "llama_model_free");
    LOAD_SYM(init_from_model, "llama_init_from_model");
    LOAD_SYM(free_ctx, "llama_free");
    LOAD_SYM(model_get_vocab, "llama_model_get_vocab");
    LOAD_SYM(vocab_n_tokens, "llama_vocab_n_tokens");
    LOAD_SYM(vocab_is_eog, "llama_vocab_is_eog");
    LOAD_SYM(tokenize, "llama_tokenize");
    LOAD_SYM(token_to_piece, "llama_token_to_piece");
    LOAD_SYM(batch_get_one, "llama_batch_get_one");
    LOAD_SYM(decode, "llama_decode");
    LOAD_SYM(get_logits_ith, "llama_get_logits_ith");
    LOAD_SYM(get_memory, "llama_get_memory");
    LOAD_SYM(memory_clear, "llama_memory_clear");
    LOAD_SYM(sampler_chain_init, "llama_sampler_chain_init");
    LOAD_SYM(sampler_chain_add, "llama_sampler_chain_add");
    LOAD_SYM(sampler_init_grammar, "llama_sampler_init_grammar");
    LOAD_SYM(sampler_init_greedy, "llama_sampler_init_greedy");
    LOAD_SYM(sampler_sample, "llama_sampler_sample");
    LOAD_SYM(sampler_accept, "llama_sampler_accept");
    LOAD_SYM(sampler_free, "llama_sampler_free");

    // Silence llama.cpp logs so MCP stdio stdout/stderr stays 100% clean.
    if (g_llama.log_set) g_llama.log_set(quiet_llama_log, NULL);
    g_llama.ready = true;
    return true;
}

static float token_softmax_prob(const float *logits, int32_t n_vocab, llama_token tok) {
    if (!logits || tok < 0 || tok >= n_vocab) return 0.5f;
    float max_l = logits[0];
    for (int32_t i = 1; i < n_vocab; i++) {
        if (logits[i] > max_l) max_l = logits[i];
    }
    double sum = 0.0;
    for (int32_t i = 0; i < n_vocab; i++) {
        sum += exp((double)(logits[i] - max_l));
    }
    if (sum <= 0.0) return 0.5f;
    double p = exp((double)(logits[tok] - max_l)) / sum;
    if (p < 1e-6) p = 1e-6;
    if (p > 1.0) p = 1.0;
    return (float)p;
}

bool cua_llama_is_available(void) {
    return llama_ensure_loaded_lib();
}

void cua_llama_unload_model(void) {
    if (!g_llama.ready) return;
    if (g_llama.ctx) {
        g_llama.free_ctx(g_llama.ctx);
        g_llama.ctx = NULL;
    }
    if (g_llama.model) {
        g_llama.model_free(g_llama.model);
        g_llama.model = NULL;
    }
}

bool cua_llama_is_loaded(void) {
    return g_llama.ready && g_llama.model != NULL && g_llama.ctx != NULL;
}

bool cua_llama_load_model(const char *gguf_path, int32_t n_ctx, int32_t n_gpu_layers) {
    if (!gguf_path || !gguf_path[0]) return false;
    if (!llama_ensure_loaded_lib()) return false;
    if (!g_llama.backend_started) {
        g_llama.backend_init();
        g_llama.backend_started = true;
    }

    cua_llama_unload_model();

    struct llama_model_params mp = g_llama.model_default_params();
    mp.n_gpu_layers = (n_gpu_layers != 0) ? n_gpu_layers : 99; // Offload to Apple Silicon Metal / CUDA / Vulkan

    g_llama.model = g_llama.model_load_from_file(gguf_path, mp);
    if (!g_llama.model) return false;

    struct llama_context_params cp = g_llama.context_default_params();
    cp.n_ctx = (uint32_t)(n_ctx > 256 ? n_ctx : 2048);
    cp.n_batch = 512;
    cp.n_threads = 4;

    g_llama.ctx = g_llama.init_from_model(g_llama.model, cp);
    if (!g_llama.ctx) {
        g_llama.model_free(g_llama.model);
        g_llama.model = NULL;
        return false;
    }
    return true;
}

CuaLlamaResult cua_llama_infer_constrained(
    const char *prompt,
    const char *gbnf_grammar,
    int32_t max_tokens
) {
    CuaLlamaResult res;
    memset(&res, 0, sizeof(res));
    res.available = llama_ensure_loaded_lib();
    if (!res.available) {
        strlcpy(res.error, "libllama not found", sizeof(res.error));
        return res;
    }
    if (!g_llama.model || !g_llama.ctx) {
        strlcpy(res.error, "no local System-1 GGUF model loaded", sizeof(res.error));
        return res;
    }
    if (!prompt || !prompt[0]) {
        strlcpy(res.error, "empty prompt", sizeof(res.error));
        return res;
    }

    double t0 = now_ms();
    const struct llama_vocab *vocab = g_llama.model_get_vocab(g_llama.model);
    int32_t n_vocab = g_llama.vocab_n_tokens(vocab);

    // Clear KV cache for stateless fast action classification across shared agents
    g_llama.memory_clear(g_llama.get_memory(g_llama.ctx), true);

    llama_token tokens[2048];
    int32_t n_prompt = g_llama.tokenize(vocab, prompt, (int32_t)strlen(prompt), tokens, 2048, true, true);
    if (n_prompt <= 0) {
        strlcpy(res.error, "prompt tokenization failed", sizeof(res.error));
        return res;
    }

    if (g_llama.decode(g_llama.ctx, g_llama.batch_get_one(tokens, n_prompt)) != 0) {
        strlcpy(res.error, "llama_decode failed on prompt", sizeof(res.error));
        return res;
    }

    struct llama_sampler *chain = g_llama.sampler_chain_init(g_llama.sampler_chain_default_params());
    if (gbnf_grammar && gbnf_grammar[0]) {
        struct llama_sampler *gram = g_llama.sampler_init_grammar(vocab, gbnf_grammar, "root");
        if (gram) g_llama.sampler_chain_add(chain, gram);
    }
    g_llama.sampler_chain_add(chain, g_llama.sampler_init_greedy());

    int32_t limit = (max_tokens > 0 && max_tokens <= 24) ? max_tokens : 10;
    size_t out_len = 0;
    double logp_sum = 0.0;
    int32_t emitted = 0;

    for (int32_t step = 0; step < limit; step++) {
        llama_token tok = g_llama.sampler_sample(chain, g_llama.ctx, -1);
        if (g_llama.vocab_is_eog(vocab, tok)) break;

        const float *logits = g_llama.get_logits_ith(g_llama.ctx, -1);
        float p = token_softmax_prob(logits, n_vocab, tok);
        logp_sum += log((double)p);
        emitted++;

        g_llama.sampler_accept(chain, tok);

        char piece[64];
        int32_t pn = g_llama.token_to_piece(vocab, tok, piece, (int32_t)sizeof(piece) - 1, 0, false);
        if (pn > 0) {
            for (int32_t j = 0; j < pn && out_len + 1 < sizeof(res.output); j++) {
                if (piece[j] == '\n' || piece[j] == '\r') {
                    step = limit;
                    break;
                }
                res.output[out_len++] = piece[j];
            }
            res.output[out_len] = '\0';
        }
        if (step >= limit) break;

        if (g_llama.decode(g_llama.ctx, g_llama.batch_get_one(&tok, 1)) != 0) {
            break;
        }
    }

    g_llama.sampler_free(chain);

    res.ok = (out_len > 0);
    res.confidence = (emitted > 0) ? (float)exp(logp_sum / (double)emitted) : 0.0f;
    res.latency_ms = (float)(now_ms() - t0);
    return res;
}

#else

bool cua_llama_is_available(void) { return false; }
bool cua_llama_load_model(const char *gguf_path, int32_t n_ctx, int32_t n_gpu_layers) {
    (void)gguf_path; (void)n_ctx; (void)n_gpu_layers; return false;
}
void cua_llama_unload_model(void) {}
bool cua_llama_is_loaded(void) { return false; }
CuaLlamaResult cua_llama_infer_constrained(const char *prompt, const char *gbnf_grammar, int32_t max_tokens) {
    (void)prompt; (void)gbnf_grammar; (void)max_tokens;
    CuaLlamaResult res;
    memset(&res, 0, sizeof(res));
    res.available = false;
    strlcpy(res.error, "built without llama.h", sizeof(res.error));
    return res;
}

#endif

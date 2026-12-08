#ifndef DIRI_CUA_SHIMS_H
#define DIRI_CUA_SHIMS_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ── Cross-Platform HAL Structures (C ABI shared by macOS / Linux / Windows) ──

typedef struct {
    bool accessibility;
    bool screen_recording;
} CuaPermissions;

typedef struct {
    uint32_t window_id;
    int32_t  pid;
    float    x, y, w, h;
    bool     is_onscreen;
    bool     is_iphone_mirror;
    char     app_name[128];
    char     title[256];
    char     bundle_id[128];
} CuaWindowInfo;

enum {
    CUA_ROLE_GENERIC     = 0,
    CUA_ROLE_BUTTON      = 1,
    CUA_ROLE_LINK        = 2,
    CUA_ROLE_TEXT_FIELD  = 3,
    CUA_ROLE_CHECKBOX    = 4,
    CUA_ROLE_SELECT      = 5,
    CUA_ROLE_TAB         = 6,
    CUA_ROLE_MENU_ITEM   = 7,
    CUA_ROLE_IMAGE       = 8,
    CUA_ROLE_STATIC_TEXT = 9,
    CUA_ROLE_SCROLL_AREA = 10,
};

enum {
    CUA_FLAG_FOCUSABLE   = 1 << 0,
    CUA_FLAG_FOCUSED     = 1 << 1,
    CUA_FLAG_ENABLED     = 1 << 2,
    CUA_FLAG_CHECKED     = 1 << 3,
    CUA_FLAG_EDITABLE    = 1 << 4,
    CUA_FLAG_SCROLLABLE  = 1 << 5,
    CUA_FLAG_OCR_DERIVED = 1 << 6,
};

typedef struct {
    uint64_t native_id;
    uint16_t parent_idx;
    uint8_t  role;
    uint8_t  flags;
    float    x, y, w, h; // Normalized 0..1 relative to window/surface viewport
    char     label[160];
    char     value[160];
} CuaRawNode;

typedef struct {
    char udid[64];
    char name[128];
    char runtime[64];
    bool booted;
} CuaSimInfo;

enum {
    CUA_MOTION_MOVE   = 0,
    CUA_MOTION_CLICK  = 1,
    CUA_MOTION_FILL   = 2,
    CUA_MOTION_SCROLL = 3,
    CUA_MOTION_SWIPE  = 4,
    CUA_MOTION_HIDE   = 5,
};

typedef struct {
    uint32_t agent_slot;
    uint8_t  kind;
    float    screen_x, screen_y;
    float    target_x, target_y, target_w, target_h;
    uint32_t rgba; // 0xRRGGBBAA
    char     agent_label[32];
} CuaCursorOverlayEvent;

// ── Platform HAL (macOS implemented now; Linux / Windows drop into same ABI) ─

CuaPermissions cua_hal_check_permissions(void);
uint64_t       cua_hal_process_rss_bytes(void);

int32_t cua_hal_list_windows(CuaWindowInfo *out, int32_t cap);
int32_t cua_hal_read_ax_tree(
    int32_t pid,
    uint32_t window_id,
    CuaRawNode *out,
    int32_t cap,
    int32_t max_depth,
    int32_t timeout_ms
);
bool cua_hal_ax_press(int32_t pid, uint64_t native_id);
bool cua_hal_ax_set_value(int32_t pid, uint64_t native_id, const char *value);

// Captures a single window via ScreenCaptureKit (works even when occluded) and
// runs Apple Vision OCR on the Neural Engine to produce clickable Ui_Nodes.
int32_t cua_hal_capture_window_ocr(
    uint32_t window_id,
    int32_t max_w,
    int32_t max_h,
    CuaRawNode *out,
    int32_t cap
);

// Targeted background input (CGEventPostToPid — avoids hijacking global cursor)
bool cua_hal_post_mouse(int32_t pid, uint32_t window_id, float norm_x, float norm_y, bool is_right, bool is_double);
bool cua_hal_post_scroll(int32_t pid, uint32_t window_id, float norm_x, float norm_y, float dx, float dy);
bool cua_hal_post_key(int32_t pid, uint16_t keycode, uint32_t mods);
bool cua_hal_post_text(int32_t pid, const char *utf8_text);
bool cua_hal_post_swipe(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms);

// Optional GPU-composited click-through cursor overlay (CALayer + CASpringAnimation, 0% idle CPU)
void cua_hal_cursor_overlay(const CuaCursorOverlayEvent *ev);

// ── iOS Simulator HAL (Headless CoreSimulator / simctl + Vision OCR) ─────────

int32_t cua_sim_list(CuaSimInfo *out, int32_t cap);
bool    cua_sim_any_booted(void);
bool    cua_sim_boot_headless(const char *udid);
int32_t cua_sim_observe_ocr(const char *udid, CuaRawNode *out, int32_t cap);
bool    cua_sim_tap(const char *udid, float norm_x, float norm_y);
bool    cua_sim_swipe(const char *udid, float x0, float y0, float x1, float y1, uint16_t duration_ms);
bool    cua_sim_type_text(const char *udid, const char *utf8_text);
bool    cua_sim_open_url(const char *udid, const char *url);

// ── Local System-1 Inference Shim (Cross-platform dlopen libllama.cpp) ───────

typedef struct {
    bool  ok;
    bool  available;
    float confidence; // Geometric mean probability (0.0 .. 1.0) of emitted action tokens
    float latency_ms;
    char  output[128];
    char  error[160];
} CuaLlamaResult;

bool           cua_llama_is_available(void);
bool           cua_llama_load_model(const char *gguf_path, int32_t n_ctx, int32_t n_gpu_layers);
void           cua_llama_unload_model(void);
bool           cua_llama_is_loaded(void);
CuaLlamaResult cua_llama_infer_constrained(
    const char *prompt,
    const char *gbnf_grammar,
    int32_t max_tokens
);

#ifdef __cplusplus
}
#endif

#endif // DIRI_CUA_SHIMS_H

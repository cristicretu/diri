#ifndef DIRI_PLUGIN_VM_BRIDGE_H
#define DIRI_PLUGIN_VM_BRIDGE_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Fast-path native GPU UI/draw opcodes (zero JSON serialization on the 120Hz render path).
typedef enum {
    DIRI_PUI_RECT         = 1,  // f[0..5]: x, y, w, h, radius, border_w; c0: fill; c1: border
    DIRI_PUI_LINE         = 2,  // f[0..4]: x0, y0, x1, y1, width; c0: color
    DIRI_PUI_CURVE        = 3,  // f[0..8]: x0, y0, cx0, cy0, cx1, cy1, x1, y1, width; c0: color
    DIRI_PUI_TEXT         = 4,  // f[0..5]: x, y, max_w, pt, style, align; c0: color; s0: text
    DIRI_PUI_TEXT_MEASURE = 5,  // f[0..1]: pt, style; s0: text -> out_f0 = width
    DIRI_PUI_CLIP_PUSH    = 6,  // f[0..3]: x, y, w, h
    DIRI_PUI_CLIP_POP     = 7,
    DIRI_PUI_BUTTON       = 8,  // f[0..5]: x, y, w, h, variant, disabled; s0: id; s1: label -> 1 if clicked
    DIRI_PUI_TAB          = 9,  // f[0..4]: x, y, w, h, active; s0: id; s1: label -> 1 if clicked
    DIRI_PUI_ROW          = 10, // f[0..4]: x, y, w, h, selected; s0: id -> bit0=clicked, bit1=hovered
    DIRI_PUI_PILL         = 11, // f[0..3]: x, y, h, tone; s0: label -> out_f0 = drawn width
    DIRI_PUI_DIVIDER      = 12, // f[0..2]: x, y, w
    DIRI_PUI_INPUT        = 13, // f[0..3]: x, y, w, h; s0: id; s1: placeholder -> out_buf=value, ret bit0=submitted, bit1=changed
    DIRI_PUI_CHECKBOX     = 14, // f[0..2]: x, y, checked; s0: id; s1: label -> 1 if toggled
    DIRI_PUI_METRIC       = 15, // f[0..4]: x, y, w, h, tone; s0: label; s1: value; s2: delta
    DIRI_PUI_SURFACE      = 16, // f[0..5]: x, y, w, h, level, radius
    DIRI_PUI_ICON         = 17, // f[0..3]: x, y, size, icon_id; c0: color
    DIRI_PUI_THEME_COLOR  = 18, // f[0]: token_id -> ret = packed RGBA (R<<24|G<<16|B<<8|A)
    DIRI_PUI_SET_CURSOR   = 19, // f[0]: cursor_kind
    DIRI_PUI_SCROLL_INFO  = 20, // f[0..3]: x, y, w, h; f[4]: content_h -> out_f0 = scroll_y
    DIRI_PUI_INPUT_CLEAR  = 21, // s0: id -> clears native Text_Field contents
} DiriPluginUiOp;

typedef struct {
    float f[10];
    uint32_t c0;
    uint32_t c1;
    const char *s0;
    int32_t s0_len;
    const char *s1;
    int32_t s1_len;
    const char *s2;
    int32_t s2_len;
    float out_f0;
    char *out_buf;
    int32_t out_cap;
    int32_t out_len;
} DiriPluginUiArgs;

// Returns integer result (0/1 for clicks, packed RGBA for theme color, -1 on error).
typedef int32_t (*DiriPluginUiFn)(void *user_data, int32_t op, DiriPluginUiArgs *args);

// Structured capability-gated host call (JSON in -> JSON out).
// Returns 0 on ok, non-zero on denied/error (error message written to out_buf).
typedef int32_t (*DiriPluginHostFn)(
    void *user_data,
    const char *op_name,
    int32_t op_len,
    const char *arg_json,
    int32_t arg_len,
    char *out_buf,
    int32_t out_cap,
    int32_t *out_len
);

// ── QuickJS-NG Sandboxed VM ──────────────────────────────────────────────────

typedef struct DiriQjsVm DiriQjsVm;

DiriQjsVm *diri_qjs_new(size_t mem_limit_bytes, size_t stack_limit_bytes,
                        DiriPluginUiFn ui_fn, DiriPluginHostFn host_fn, void *user_data);
void diri_qjs_free(DiriQjsVm *vm);

// Loads plugin source code, seals eval/Function/dynamic import, and runs top-level init.
// Returns 0 on success, non-zero on error/timeout/OOM (message in err_buf).
int32_t diri_qjs_load(DiriQjsVm *vm, const char *code, size_t code_len,
                      const char *filename, uint32_t budget_ms,
                      char *err_buf, int32_t err_cap);

// Calls an exported hook on `globalThis.plugin[fn_name](arg_json)` (or globalThis[fn_name]).
// Returns 0 on success, 1 if function not defined, <0 on runtime error/timeout/OOM.
int32_t diri_qjs_call(DiriQjsVm *vm, const char *fn_name,
                      const char *arg_json, int32_t arg_len,
                      uint32_t budget_ms,
                      char *out_buf, int32_t out_cap, int32_t *out_len,
                      char *err_buf, int32_t err_cap);

size_t diri_qjs_mem_used(DiriQjsVm *vm);

// ── wasm3 Sandboxed VM ───────────────────────────────────────────────────────

typedef struct DiriWasmVm DiriWasmVm;

DiriWasmVm *diri_wasm_new(uint64_t mem_limit_bytes,
                          DiriPluginUiFn ui_fn, DiriPluginHostFn host_fn, void *user_data);
void diri_wasm_free(DiriWasmVm *vm);

// Validates, parses, links ONLY the `diri` import module (zero WASI/libc), and loads the module.
// Returns 0 on success, non-zero on error.
int32_t diri_wasm_load(DiriWasmVm *vm, const uint8_t *wasm_bytes, size_t wasm_len,
                       uint64_t gas_limit, char *err_buf, int32_t err_cap);

// Calls an exported WASM function `fn_name(arg0, arg1) -> i32` with a fresh gas budget.
// Returns 0 on success, 1 if export missing, <0 on trap/out-of-gas/error.
int32_t diri_wasm_call_ii(DiriWasmVm *vm, const char *fn_name,
                          uint64_t gas_budget, int32_t arg0, int32_t arg1,
                          int32_t *out_ret, char *err_buf, int32_t err_cap);

// Calls an exported WASM function `fn_name() -> i32` with a fresh gas budget.
int32_t diri_wasm_call_v(DiriWasmVm *vm, const char *fn_name,
                         uint64_t gas_budget, int32_t *out_ret,
                         char *err_buf, int32_t err_cap);

uint64_t diri_wasm_mem_used(DiriWasmVm *vm);

#ifdef __cplusplus
}
#endif

#endif // DIRI_PLUGIN_VM_BRIDGE_H

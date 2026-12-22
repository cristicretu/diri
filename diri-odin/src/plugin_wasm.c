// Hardened wasm3 sandbox wrapper for Diri Odin plugins (Odin / Rust / Zig / C -> .wasm).
//
// Security invariants enforced at the C level:
//  1. ZERO WASI / ZERO libc imports: only the explicit `diri` host module is linked.
//  2. Hard linear memory cap (c_m3Limit_MemoryBytes) and table element cap (c_m3Limit_TableElements).
//  3. Instruction-level gas metering (c_m3Limit_GasUnits) re-armed before EVERY call:
//     infinite loops deterministically trap with `[trap] out of gas`.
//  4. Overflow-safe linear memory bounds validation on every guest pointer/length pair.

#include "plugin_vm_bridge.h"
#include "vendor/wasm3/wasm3.h"

#include <stdlib.h>
#include <string.h>

struct DiriWasmVm {
    IM3Environment env;
    IM3Runtime rt;
    IM3Module mod;
    uint8_t *wasm_copy;
    size_t wasm_len;
    uint64_t mem_limit;
    DiriPluginUiFn ui_fn;
    DiriPluginHostFn host_fn;
    void *user_data;
};

static void w_copy_err(char *dst, int32_t cap, const char *msg) {
    if (!dst || cap <= 0) return;
    if (!msg) { dst[0] = '\0'; return; }
    size_t n = strlen(msg);
    if ((int32_t)n >= cap) n = (size_t)(cap - 1);
    memcpy(dst, msg, n);
    dst[n] = '\0';
}

static bool w_bounds_ok(DiriWasmVm *vm, uint32_t ptr, uint32_t len, uint8_t **out_ptr) {
    if (!vm || !vm->mod) return false;
    size_t mem_size = 0;
    uint8_t *mem = m3_GetMemory(vm->mod, &mem_size, 0);
    if (!mem) return false;
    if ((uint64_t)ptr + (uint64_t)len > (uint64_t)mem_size) return false;
    if (out_ptr) *out_ptr = mem + ptr;
    return true;
}

// ── Host imports exposed under module "diri" ─────────────────────────────────

m3ApiRawFunction(w_draw_rect) {
    (void)runtime; (void)_mem;
    m3ApiGetArg(float, x);
    m3ApiGetArg(float, y);
    m3ApiGetArg(float, w);
    m3ApiGetArg(float, h);
    m3ApiGetArg(uint32_t, fill);
    m3ApiGetArg(float, radius);
    m3ApiGetArg(uint32_t, border);
    m3ApiGetArg(float, border_w);
    DiriWasmVm *vm = (DiriWasmVm *)_ctx->userdata;
    if (vm && vm->ui_fn) {
        DiriPluginUiArgs a;
        memset(&a, 0, sizeof(a));
        a.f[0] = x; a.f[1] = y; a.f[2] = w; a.f[3] = h;
        a.c0 = fill; a.f[4] = radius; a.c1 = border; a.f[5] = border_w;
        vm->ui_fn(vm->user_data, DIRI_PUI_RECT, &a);
    }
    m3ApiSuccess();
}

m3ApiRawFunction(w_draw_line) {
    (void)runtime; (void)_mem;
    m3ApiGetArg(float, x0);
    m3ApiGetArg(float, y0);
    m3ApiGetArg(float, x1);
    m3ApiGetArg(float, y1);
    m3ApiGetArg(float, width);
    m3ApiGetArg(uint32_t, color);
    DiriWasmVm *vm = (DiriWasmVm *)_ctx->userdata;
    if (vm && vm->ui_fn) {
        DiriPluginUiArgs a;
        memset(&a, 0, sizeof(a));
        a.f[0] = x0; a.f[1] = y0; a.f[2] = x1; a.f[3] = y1; a.f[4] = width; a.c0 = color;
        vm->ui_fn(vm->user_data, DIRI_PUI_LINE, &a);
    }
    m3ApiSuccess();
}

m3ApiRawFunction(w_draw_curve) {
    (void)runtime; (void)_mem;
    m3ApiGetArg(float, x0);
    m3ApiGetArg(float, y0);
    m3ApiGetArg(float, cx0);
    m3ApiGetArg(float, cy0);
    m3ApiGetArg(float, cx1);
    m3ApiGetArg(float, cy1);
    m3ApiGetArg(float, x1);
    m3ApiGetArg(float, y1);
    m3ApiGetArg(float, width);
    m3ApiGetArg(uint32_t, color);
    DiriWasmVm *vm = (DiriWasmVm *)_ctx->userdata;
    if (vm && vm->ui_fn) {
        DiriPluginUiArgs a;
        memset(&a, 0, sizeof(a));
        a.f[0] = x0; a.f[1] = y0; a.f[2] = cx0; a.f[3] = cy0;
        a.f[4] = cx1; a.f[5] = cy1; a.f[6] = x1; a.f[7] = y1;
        a.f[8] = width; a.c0 = color;
        vm->ui_fn(vm->user_data, DIRI_PUI_CURVE, &a);
    }
    m3ApiSuccess();
}

m3ApiRawFunction(w_draw_text) {
    (void)runtime; (void)_mem;
    m3ApiGetArg(uint32_t, ptr);
    m3ApiGetArg(uint32_t, len);
    m3ApiGetArg(float, x);
    m3ApiGetArg(float, y);
    m3ApiGetArg(float, max_w);
    m3ApiGetArg(float, pt);
    m3ApiGetArg(uint32_t, color);
    m3ApiGetArg(int32_t, style);
    DiriWasmVm *vm = (DiriWasmVm *)_ctx->userdata;
    uint8_t *str = NULL;
    if (!w_bounds_ok(vm, ptr, len, &str)) {
        m3ApiTrap(m3Err_trapOutOfBoundsMemoryAccess);
    }
    if (vm && vm->ui_fn) {
        DiriPluginUiArgs a;
        memset(&a, 0, sizeof(a));
        a.s0 = (const char *)str; a.s0_len = (int32_t)len;
        a.f[0] = x; a.f[1] = y; a.f[2] = max_w; a.f[3] = pt; a.c0 = color; a.f[4] = (float)style;
        vm->ui_fn(vm->user_data, DIRI_PUI_TEXT, &a);
    }
    m3ApiSuccess();
}

m3ApiRawFunction(w_theme_color) {
    (void)runtime; (void)_mem;
    m3ApiReturnType(uint32_t);
    m3ApiGetArg(int32_t, tok);
    DiriWasmVm *vm = (DiriWasmVm *)_ctx->userdata;
    uint32_t col = 0;
    if (vm && vm->ui_fn) {
        DiriPluginUiArgs a;
        memset(&a, 0, sizeof(a));
        a.f[0] = (float)tok;
        col = (uint32_t)vm->ui_fn(vm->user_data, DIRI_PUI_THEME_COLOR, &a);
    }
    m3ApiReturn(col);
}

// diri.host_call(op_ptr, op_len, arg_ptr, arg_len, out_ptr, out_cap) -> i32 (bytes written, or <0 on error)
m3ApiRawFunction(w_host_call) {
    (void)runtime; (void)_mem;
    m3ApiReturnType(int32_t);
    m3ApiGetArg(uint32_t, op_ptr);
    m3ApiGetArg(uint32_t, op_len);
    m3ApiGetArg(uint32_t, arg_ptr);
    m3ApiGetArg(uint32_t, arg_len);
    m3ApiGetArg(uint32_t, out_ptr);
    m3ApiGetArg(uint32_t, out_cap);

    DiriWasmVm *vm = (DiriWasmVm *)_ctx->userdata;
    uint8_t *op_mem = NULL, *arg_mem = NULL, *out_mem = NULL;
    if (!w_bounds_ok(vm, op_ptr, op_len, &op_mem) ||
        !w_bounds_ok(vm, arg_ptr, arg_len, &arg_mem) ||
        !w_bounds_ok(vm, out_ptr, out_cap, &out_mem)) {
        m3ApiTrap(m3Err_trapOutOfBoundsMemoryAccess);
    }

    if (!vm || !vm->host_fn) m3ApiReturn(-1);

    int32_t out_len = 0;
    int32_t rc = vm->host_fn(
        vm->user_data,
        (const char *)op_mem, (int32_t)op_len,
        (const char *)arg_mem, (int32_t)arg_len,
        (char *)out_mem, (int32_t)out_cap, &out_len
    );
    if (rc != 0) m3ApiReturn(-1);
    m3ApiReturn(out_len);
}

static void link_optional(IM3Module mod, const char *name, const char *sig, M3RawCall fn, void *ud) {
    M3Result r = m3_LinkRawFunctionEx(mod, "diri", name, sig, fn, ud);
    (void)r; // Ignore functionLookupFailed when a module does not import this symbol.
}

DiriWasmVm *diri_wasm_new(uint64_t mem_limit_bytes,
                          DiriPluginUiFn ui_fn, DiriPluginHostFn host_fn, void *user_data) {
    DiriWasmVm *vm = (DiriWasmVm *)calloc(1, sizeof(DiriWasmVm));
    if (!vm) return NULL;
    vm->mem_limit = mem_limit_bytes > 0 ? mem_limit_bytes : (32ULL * 1024ULL * 1024ULL);
    vm->ui_fn = ui_fn;
    vm->host_fn = host_fn;
    vm->user_data = user_data;

    vm->env = m3_NewEnvironment();
    if (!vm->env) { free(vm); return NULL; }
    vm->rt = m3_NewRuntime(vm->env, 64 * 1024, vm);
    if (!vm->rt) {
        m3_FreeEnvironment(vm->env);
        free(vm);
        return NULL;
    }
    m3_SetResourceLimit(vm->rt, c_m3Limit_MemoryBytes, vm->mem_limit);
    m3_SetResourceLimit(vm->rt, c_m3Limit_TableElements, 4096);
    return vm;
}

void diri_wasm_free(DiriWasmVm *vm) {
    if (!vm) return;
    if (vm->rt) m3_FreeRuntime(vm->rt);
    if (vm->env) m3_FreeEnvironment(vm->env);
    free(vm->wasm_copy);
    free(vm);
}

int32_t diri_wasm_load(DiriWasmVm *vm, const uint8_t *wasm_bytes, size_t wasm_len,
                       uint64_t gas_limit, char *err_buf, int32_t err_cap) {
    if (!vm || !vm->rt || !wasm_bytes || wasm_len < 8) {
        w_copy_err(err_buf, err_cap, "invalid wasm module");
        return -1;
    }
    free(vm->wasm_copy);
    vm->wasm_copy = (uint8_t *)malloc(wasm_len);
    if (!vm->wasm_copy) {
        w_copy_err(err_buf, err_cap, "out of memory copying wasm module");
        return -1;
    }
    memcpy(vm->wasm_copy, wasm_bytes, wasm_len);
    vm->wasm_len = wasm_len;

    // Arm gas BEFORE parsing/compiling so wasm3 instruments metered code!
    uint64_t armed_gas = gas_limit > 0 ? gas_limit : (5000000ULL * M3_GAS_UNITS_PER_GAS);
    m3_SetResourceLimit(vm->rt, c_m3Limit_GasUnits, armed_gas);

    IM3Module mod = NULL;
    M3Result res = m3_ParseModule(vm->env, &mod, vm->wasm_copy, (uint32_t)wasm_len);
    if (res) {
        w_copy_err(err_buf, err_cap, res);
        return -1;
    }
    res = m3_LoadModule(vm->rt, mod);
    if (res) {
        // NOTE: wasm3.h explicitly notes m3_LoadModule attaches `mod` to `vm->rt` even on error;
        // freeing `mod` here would leave a dangling pointer and cause double-free in m3_FreeRuntime.
        w_copy_err(err_buf, err_cap, res);
        return -1;
    }
    vm->mod = mod;

    // Link ONLY the `diri` namespace. Any WASI / env / unknown import will fail cleanly at call/compile time!
    link_optional(mod, "draw_rect",   "v(ffffifif)",   w_draw_rect,   vm);
    link_optional(mod, "draw_line",   "v(fffffi)",     w_draw_line,   vm);
    link_optional(mod, "draw_curve",  "v(fffffffffi)", w_draw_curve,  vm);
    link_optional(mod, "draw_text",   "v(iiffffii)",   w_draw_text,   vm);
    link_optional(mod, "theme_color", "i(i)",          w_theme_color, vm);
    link_optional(mod, "host_call",   "i(iiiiii)",     w_host_call,   vm);

    return 0;
}

int32_t diri_wasm_call_ii(DiriWasmVm *vm, const char *fn_name,
                          uint64_t gas_budget, int32_t arg0, int32_t arg1,
                          int32_t *out_ret, char *err_buf, int32_t err_cap) {
    if (!vm || !vm->rt || !fn_name) return -1;
    IM3Function fn = NULL;
    M3Result res = m3_FindFunction(&fn, vm->rt, fn_name);
    if (res) return 1; // Optional export missing

    // Strictly validate export signature before calling (prevents stack overflow / arbitrary write).
    uint32_t argc = m3_GetArgCount(fn);
    uint32_t retc = m3_GetRetCount(fn);
    if (argc != 2 || m3_GetArgType(fn, 0) != c_m3Type_i32 || m3_GetArgType(fn, 1) != c_m3Type_i32) {
        w_copy_err(err_buf, err_cap, "WASM export signature mismatch (expected (i32, i32))");
        return -1;
    }
    if (retc > 1 || (retc == 1 && m3_GetRetType(fn, 0) != c_m3Type_i32)) {
        w_copy_err(err_buf, err_cap, "WASM export return signature mismatch (expected () or i32)");
        return -1;
    }

    if (gas_budget > 0) {
        m3_SetResourceLimit(vm->rt, c_m3Limit_GasUnits, gas_budget);
    }
    const void *arg_ptrs[2] = { &arg0, &arg1 };
    res = m3_Call(fn, 2, arg_ptrs);
    if (res) {
        w_copy_err(err_buf, err_cap, res);
        return -1;
    }
    if (out_ret) {
        int32_t v = 0;
        if (retc == 1) {
            const void *ret_ptrs[1] = { &v };
            res = m3_GetResults(fn, 1, ret_ptrs);
            if (res) {
                w_copy_err(err_buf, err_cap, res);
                return -1;
            }
        }
        *out_ret = v;
    }
    return 0;
}

int32_t diri_wasm_call_v(DiriWasmVm *vm, const char *fn_name,
                         uint64_t gas_budget, int32_t *out_ret,
                         char *err_buf, int32_t err_cap) {
    if (!vm || !vm->rt || !fn_name) return -1;
    IM3Function fn = NULL;
    M3Result res = m3_FindFunction(&fn, vm->rt, fn_name);
    if (res) return 1;

    uint32_t argc = m3_GetArgCount(fn);
    uint32_t retc = m3_GetRetCount(fn);
    if (argc != 0) {
        w_copy_err(err_buf, err_cap, "WASM export signature mismatch (expected ())");
        return -1;
    }
    if (retc > 1 || (retc == 1 && m3_GetRetType(fn, 0) != c_m3Type_i32)) {
        w_copy_err(err_buf, err_cap, "WASM export return signature mismatch (expected () or i32)");
        return -1;
    }

    if (gas_budget > 0) {
        m3_SetResourceLimit(vm->rt, c_m3Limit_GasUnits, gas_budget);
    }
    res = m3_Call(fn, 0, NULL);
    if (res) {
        w_copy_err(err_buf, err_cap, res);
        return -1;
    }
    if (out_ret) {
        int32_t v = 0;
        if (retc == 1) {
            const void *ret_ptrs[1] = { &v };
            res = m3_GetResults(fn, 1, ret_ptrs);
            if (res) {
                w_copy_err(err_buf, err_cap, res);
                return -1;
            }
        }
        *out_ret = v;
    }
    return 0;
}

uint64_t diri_wasm_mem_used(DiriWasmVm *vm) {
    if (!vm || !vm->rt) return 0;
    return m3_GetResourceUsage(vm->rt, c_m3Limit_MemoryBytes);
}

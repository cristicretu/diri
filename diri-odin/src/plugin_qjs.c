// Hardened QuickJS-NG sandbox wrapper for Diri Odin plugins.
//
// Security invariants enforced at the C level:
//  1. NO quickjs-libc: zero os, std, fs, fetch, process, or require bindings.
//  2. Dynamic code generation disabled: eval, Function, AsyncFunction, GeneratorFunction,
//     AsyncGeneratorFunction constructors are neutered BEFORE plugin code runs, and
//     module loading always fails closed.
//  3. Hard per-call wall-clock deadline via JS_SetInterruptHandler (cannot freeze 120Hz UI).
//  4. Hard heap memory cap (JS_SetMemoryLimit) and call stack cap (JS_SetMaxStackSize).
//  5. Frozen `diri` bridge object: plugins cannot tamper with host binding references.

#include "plugin_vm_bridge.h"
#include "vendor/quickjs/quickjs.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
static uint64_t diri_qjs_now_ns(void) {
    static LARGE_INTEGER freq = {0};
    if (freq.QuadPart == 0) QueryPerformanceFrequency(&freq);
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    uint64_t q = (uint64_t)now.QuadPart;
    uint64_t f = (uint64_t)freq.QuadPart;
    if (f == 0) return 0;
    return (q / f) * 1000000000ULL + ((q % f) * 1000000000ULL) / f;
}
#else
#include <time.h>
static uint64_t diri_qjs_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}
#endif

struct DiriQjsVm {
    JSRuntime *rt;
    JSContext *ctx;
    DiriPluginUiFn ui_fn;
    DiriPluginHostFn host_fn;
    void *user_data;
    uint64_t deadline_ns;
    bool timed_out;
    char host_buf[512 * 1024]; // Reusable host reply buffer (zero malloc per call)
};

static void copy_err(char *dst, int32_t cap, const char *msg) {
    if (!dst || cap <= 0) return;
    if (!msg) { dst[0] = '\0'; return; }
    size_t n = strlen(msg);
    if ((int32_t)n >= cap) n = (size_t)(cap - 1);
    memcpy(dst, msg, n);
    dst[n] = '\0';
}

static void extract_js_exception(DiriQjsVm *vm, char *err_buf, int32_t err_cap) {
    if (vm->timed_out) {
        copy_err(err_buf, err_cap, "plugin exceeded execution time budget");
        JSValue exc = JS_GetException(vm->ctx);
        JS_FreeValue(vm->ctx, exc);
        return;
    }
    JSValue exc = JS_GetException(vm->ctx);
    const char *str = JS_ToCString(vm->ctx, exc);
    if (str) {
        copy_err(err_buf, err_cap, str);
        JS_FreeCString(vm->ctx, str);
    } else {
        copy_err(err_buf, err_cap, "plugin runtime error");
    }
    JS_FreeValue(vm->ctx, exc);
}

static int qjs_interrupt_cb(JSContext *ctx, void *opaque) {
    (void)ctx;
    DiriQjsVm *vm = (DiriQjsVm *)opaque;
    if (!vm || vm->deadline_ns == 0) return 0;
    if (diri_qjs_now_ns() >= vm->deadline_ns) {
        vm->timed_out = true;
        return 1;
    }
    return 0;
}

static JSModuleDef *qjs_deny_module_loader(JSContext *ctx, const char *module_name, void *opaque) {
    (void)opaque;
    JS_ThrowReferenceError(ctx, "module loading is disabled in Diri plugin sandbox: %s", module_name ? module_name : "");
    return NULL;
}

static JSValue qjs_blocked_codegen(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val; (void)argc; (void)argv;
    return JS_ThrowTypeError(ctx, "SecurityError: dynamic code evaluation (eval/Function) is disabled in Diri plugins");
}

// ── Fast-path UI/Draw bindings (zero JSON) ───────────────────────────────────

static float arg_f(JSContext *ctx, int argc, JSValueConst *argv, int idx, float def_val) {
    if (idx >= argc) return def_val;
    double d = 0;
    if (JS_ToFloat64(ctx, &d, argv[idx]) != 0) {
        JSValue exc = JS_GetException(ctx);
        JS_FreeValue(ctx, exc);
        return def_val;
    }
    return (float)d;
}

static uint32_t arg_u32(JSContext *ctx, int argc, JSValueConst *argv, int idx, uint32_t def_val) {
    if (idx >= argc) return def_val;
    uint32_t v = 0;
    if (JS_ToUint32(ctx, &v, argv[idx]) != 0) {
        JSValue exc = JS_GetException(ctx);
        JS_FreeValue(ctx, exc);
        return def_val;
    }
    return v;
}

static int32_t arg_i32(JSContext *ctx, int argc, JSValueConst *argv, int idx, int32_t def_val) {
    if (idx >= argc) return def_val;
    int32_t v = 0;
    if (JS_ToInt32(ctx, &v, argv[idx]) != 0) {
        JSValue exc = JS_GetException(ctx);
        JS_FreeValue(ctx, exc);
        return def_val;
    }
    return v;
}

static JSValue qjs_ui_call(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv, int magic) {
    (void)this_val;
    DiriQjsVm *vm = (DiriQjsVm *)JS_GetContextOpaque(ctx);
    if (!vm || !vm->ui_fn) return JS_UNDEFINED;

    DiriPluginUiArgs a;
    memset(&a, 0, sizeof(a));
    const char *s0 = NULL, *s1 = NULL, *s2 = NULL;
    size_t l0 = 0, l1 = 0, l2 = 0;
    int32_t res = 0;
    JSValue ret = JS_UNDEFINED;

    switch (magic) {
    case DIRI_PUI_RECT:
        a.f[0] = arg_f(ctx, argc, argv, 0, 0);
        a.f[1] = arg_f(ctx, argc, argv, 1, 0);
        a.f[2] = arg_f(ctx, argc, argv, 2, 0);
        a.f[3] = arg_f(ctx, argc, argv, 3, 0);
        a.c0   = arg_u32(ctx, argc, argv, 4, 0);
        a.f[4] = arg_f(ctx, argc, argv, 5, 0); // radius
        a.c1   = arg_u32(ctx, argc, argv, 6, 0); // border
        a.f[5] = arg_f(ctx, argc, argv, 7, 0); // border_w
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    case DIRI_PUI_LINE:
        a.f[0] = arg_f(ctx, argc, argv, 0, 0);
        a.f[1] = arg_f(ctx, argc, argv, 1, 0);
        a.f[2] = arg_f(ctx, argc, argv, 2, 0);
        a.f[3] = arg_f(ctx, argc, argv, 3, 0);
        a.f[4] = arg_f(ctx, argc, argv, 4, 1.5f);
        a.c0   = arg_u32(ctx, argc, argv, 5, 0xFFFFFFFFu);
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    case DIRI_PUI_CURVE:
        for (int i = 0; i < 8; i++) a.f[i] = arg_f(ctx, argc, argv, i, 0);
        a.f[8] = arg_f(ctx, argc, argv, 8, 1.5f);
        a.c0   = arg_u32(ctx, argc, argv, 9, 0xFFFFFFFFu);
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    case DIRI_PUI_TEXT:
        if (argc > 0 && !JS_IsNull(argv[0]) && !JS_IsUndefined(argv[0]))
            s0 = JS_ToCStringLen(ctx, &l0, argv[0]);
        a.s0 = s0; a.s0_len = (int32_t)l0;
        a.f[0] = arg_f(ctx, argc, argv, 1, 0);
        a.f[1] = arg_f(ctx, argc, argv, 2, 0);
        a.f[2] = arg_f(ctx, argc, argv, 3, 0);    // max_w (0 = unlimited)
        a.f[3] = arg_f(ctx, argc, argv, 4, 13.0f); // pt
        a.c0   = arg_u32(ctx, argc, argv, 5, 0);   // color (0 = theme.text)
        a.f[4] = arg_f(ctx, argc, argv, 6, 0);     // style
        a.f[5] = arg_f(ctx, argc, argv, 7, 0);     // align
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    case DIRI_PUI_TEXT_MEASURE:
        if (argc > 0) s0 = JS_ToCStringLen(ctx, &l0, argv[0]);
        a.s0 = s0; a.s0_len = (int32_t)l0;
        a.f[0] = arg_f(ctx, argc, argv, 1, 13.0f);
        a.f[1] = arg_f(ctx, argc, argv, 2, 0);
        vm->ui_fn(vm->user_data, magic, &a);
        ret = JS_NewFloat64(ctx, (double)a.out_f0);
        break;
    case DIRI_PUI_CLIP_PUSH:
        for (int i = 0; i < 4; i++) a.f[i] = arg_f(ctx, argc, argv, i, 0);
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    case DIRI_PUI_CLIP_POP:
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    case DIRI_PUI_BUTTON:
        if (argc > 0) s0 = JS_ToCStringLen(ctx, &l0, argv[0]);
        if (argc > 1) s1 = JS_ToCStringLen(ctx, &l1, argv[1]);
        a.s0 = s0; a.s0_len = (int32_t)l0;
        a.s1 = s1; a.s1_len = (int32_t)l1;
        a.f[0] = arg_f(ctx, argc, argv, 2, 0);
        a.f[1] = arg_f(ctx, argc, argv, 3, 0);
        a.f[2] = arg_f(ctx, argc, argv, 4, 80);
        a.f[3] = arg_f(ctx, argc, argv, 5, 30);
        a.f[4] = arg_f(ctx, argc, argv, 6, 1); // variant (0=Primary,1=Secondary,2=Outline,3=Ghost)
        a.f[5] = arg_f(ctx, argc, argv, 7, 0); // disabled
        res = vm->ui_fn(vm->user_data, magic, &a);
        ret = JS_NewBool(ctx, res != 0);
        break;
    case DIRI_PUI_TAB:
        if (argc > 0) s0 = JS_ToCStringLen(ctx, &l0, argv[0]);
        if (argc > 1) s1 = JS_ToCStringLen(ctx, &l1, argv[1]);
        a.s0 = s0; a.s0_len = (int32_t)l0;
        a.s1 = s1; a.s1_len = (int32_t)l1;
        a.f[0] = arg_f(ctx, argc, argv, 2, 0);
        a.f[1] = arg_f(ctx, argc, argv, 3, 0);
        a.f[2] = arg_f(ctx, argc, argv, 4, 80);
        a.f[3] = arg_f(ctx, argc, argv, 5, 28);
        a.f[4] = (argc > 6 && JS_ToBool(ctx, argv[6])) ? 1.0f : 0.0f;
        res = vm->ui_fn(vm->user_data, magic, &a);
        ret = JS_NewBool(ctx, res != 0);
        break;
    case DIRI_PUI_ROW:
        if (argc > 0) s0 = JS_ToCStringLen(ctx, &l0, argv[0]);
        a.s0 = s0; a.s0_len = (int32_t)l0;
        a.f[0] = arg_f(ctx, argc, argv, 1, 0);
        a.f[1] = arg_f(ctx, argc, argv, 2, 0);
        a.f[2] = arg_f(ctx, argc, argv, 3, 0);
        a.f[3] = arg_f(ctx, argc, argv, 4, 34);
        a.f[4] = (argc > 5 && JS_ToBool(ctx, argv[5])) ? 1.0f : 0.0f;
        res = vm->ui_fn(vm->user_data, magic, &a);
        ret = JS_NewInt32(ctx, res);
        break;
    case DIRI_PUI_PILL:
        if (argc > 0) s0 = JS_ToCStringLen(ctx, &l0, argv[0]);
        a.s0 = s0; a.s0_len = (int32_t)l0;
        a.f[0] = arg_f(ctx, argc, argv, 1, 0);
        a.f[1] = arg_f(ctx, argc, argv, 2, 0);
        a.f[2] = arg_f(ctx, argc, argv, 3, 20);
        a.f[3] = arg_f(ctx, argc, argv, 4, 0); // tone
        vm->ui_fn(vm->user_data, magic, &a);
        ret = JS_NewFloat64(ctx, (double)a.out_f0);
        break;
    case DIRI_PUI_DIVIDER:
        a.f[0] = arg_f(ctx, argc, argv, 0, 0);
        a.f[1] = arg_f(ctx, argc, argv, 1, 0);
        a.f[2] = arg_f(ctx, argc, argv, 2, 0);
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    case DIRI_PUI_INPUT: {
        if (argc > 0) s0 = JS_ToCStringLen(ctx, &l0, argv[0]);
        if (argc > 1) s1 = JS_ToCStringLen(ctx, &l1, argv[1]);
        a.s0 = s0; a.s0_len = (int32_t)l0;
        a.s1 = s1; a.s1_len = (int32_t)l1;
        a.f[0] = arg_f(ctx, argc, argv, 2, 0);
        a.f[1] = arg_f(ctx, argc, argv, 3, 0);
        a.f[2] = arg_f(ctx, argc, argv, 4, 200);
        a.f[3] = arg_f(ctx, argc, argv, 5, 32);
        a.out_buf = vm->host_buf;
        a.out_cap = (int32_t)sizeof(vm->host_buf);
        res = vm->ui_fn(vm->user_data, magic, &a);
        JSValue obj = JS_NewObject(ctx);
        JS_SetPropertyStr(ctx, obj, "value", JS_NewStringLen(ctx, vm->host_buf, (size_t)a.out_len));
        JS_SetPropertyStr(ctx, obj, "submitted", JS_NewBool(ctx, (res & 1) != 0));
        JS_SetPropertyStr(ctx, obj, "changed", JS_NewBool(ctx, (res & 2) != 0));
        ret = obj;
        break;
    }
    case DIRI_PUI_CHECKBOX:
        if (argc > 0) s0 = JS_ToCStringLen(ctx, &l0, argv[0]);
        if (argc > 1) s1 = JS_ToCStringLen(ctx, &l1, argv[1]);
        a.s0 = s0; a.s0_len = (int32_t)l0;
        a.s1 = s1; a.s1_len = (int32_t)l1;
        a.f[0] = arg_f(ctx, argc, argv, 2, 0);
        a.f[1] = arg_f(ctx, argc, argv, 3, 0);
        a.f[2] = (argc > 4 && JS_ToBool(ctx, argv[4])) ? 1.0f : 0.0f;
        res = vm->ui_fn(vm->user_data, magic, &a);
        ret = JS_NewBool(ctx, res != 0);
        break;
    case DIRI_PUI_METRIC:
        if (argc > 0) s0 = JS_ToCStringLen(ctx, &l0, argv[0]);
        if (argc > 1) s1 = JS_ToCStringLen(ctx, &l1, argv[1]);
        if (argc > 2 && !JS_IsNull(argv[2]) && !JS_IsUndefined(argv[2]))
            s2 = JS_ToCStringLen(ctx, &l2, argv[2]);
        a.s0 = s0; a.s0_len = (int32_t)l0;
        a.s1 = s1; a.s1_len = (int32_t)l1;
        a.s2 = s2; a.s2_len = (int32_t)l2;
        a.f[0] = arg_f(ctx, argc, argv, 3, 0);
        a.f[1] = arg_f(ctx, argc, argv, 4, 0);
        a.f[2] = arg_f(ctx, argc, argv, 5, 140);
        a.f[3] = arg_f(ctx, argc, argv, 6, 56);
        a.f[4] = arg_f(ctx, argc, argv, 7, 0);
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    case DIRI_PUI_SURFACE:
        for (int i = 0; i < 6; i++) a.f[i] = arg_f(ctx, argc, argv, i, 0);
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    case DIRI_PUI_ICON:
        a.f[0] = arg_f(ctx, argc, argv, 0, 0);
        a.f[1] = arg_f(ctx, argc, argv, 1, 0);
        a.f[2] = arg_f(ctx, argc, argv, 2, 14);
        a.f[3] = arg_f(ctx, argc, argv, 3, 0);
        a.c0   = arg_u32(ctx, argc, argv, 4, 0);
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    case DIRI_PUI_THEME_COLOR:
        a.f[0] = (float)arg_i32(ctx, argc, argv, 0, 0);
        res = vm->ui_fn(vm->user_data, magic, &a);
        ret = JS_NewUint32(ctx, (uint32_t)res);
        break;
    case DIRI_PUI_SET_CURSOR:
        a.f[0] = (float)arg_i32(ctx, argc, argv, 0, 0);
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    case DIRI_PUI_SCROLL_INFO:
        for (int i = 0; i < 5; i++) a.f[i] = arg_f(ctx, argc, argv, i, 0);
        vm->ui_fn(vm->user_data, magic, &a);
        ret = JS_NewFloat64(ctx, (double)a.out_f0);
        break;
    case DIRI_PUI_INPUT_CLEAR:
        if (argc > 0) s0 = JS_ToCStringLen(ctx, &l0, argv[0]);
        a.s0 = s0; a.s0_len = (int32_t)l0;
        vm->ui_fn(vm->user_data, magic, &a);
        break;
    }

    if (s0) JS_FreeCString(ctx, s0);
    if (s1) JS_FreeCString(ctx, s1);
    if (s2) JS_FreeCString(ctx, s2);
    return ret;
}

static JSValue qjs_host_call(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    DiriQjsVm *vm = (DiriQjsVm *)JS_GetContextOpaque(ctx);
    if (!vm || !vm->host_fn || argc < 1) {
        return JS_ThrowTypeError(ctx, "host_call requires an operation name");
    }
    size_t op_len = 0;
    const char *op = JS_ToCStringLen(ctx, &op_len, argv[0]);
    if (!op) return JS_EXCEPTION;

    const char *arg_str = "{}";
    size_t arg_len = 2;
    JSValue json_val = JS_UNDEFINED;
    bool free_arg = false;
    if (argc >= 2 && !JS_IsUndefined(argv[1]) && !JS_IsNull(argv[1])) {
        if (JS_IsString(argv[1])) {
            arg_str = JS_ToCStringLen(ctx, &arg_len, argv[1]);
            if (!arg_str) { JS_FreeCString(ctx, op); return JS_EXCEPTION; }
            free_arg = true;
        } else {
            json_val = JS_JSONStringify(ctx, argv[1], JS_UNDEFINED, JS_UNDEFINED);
            if (JS_IsException(json_val)) {
                JS_FreeCString(ctx, op);
                return JS_EXCEPTION;
            }
            if (JS_IsString(json_val)) {
                arg_str = JS_ToCStringLen(ctx, &arg_len, json_val);
                if (!arg_str) {
                    JS_FreeValue(ctx, json_val);
                    JS_FreeCString(ctx, op);
                    return JS_EXCEPTION;
                }
                free_arg = true;
            }
        }
    }

    // Pause the JS CPU deadline while blocked inside a host C/Odin call (e.g. git subprocess or SQLite)
    // so host I/O latency never falsely trips the JS execution time budget. Host ops enforce their own timeouts.
    uint64_t saved_rem = 0;
    bool had_deadline = false;
    if (vm->deadline_ns != 0) {
        uint64_t now = diri_qjs_now_ns();
        saved_rem = (vm->deadline_ns > now) ? (vm->deadline_ns - now) : 1;
        vm->deadline_ns = 0;
        had_deadline = true;
    }

    int32_t out_len = 0;
    int32_t rc = vm->host_fn(
        vm->user_data,
        op, (int32_t)op_len,
        arg_str ? arg_str : "{}", (int32_t)arg_len,
        vm->host_buf, (int32_t)sizeof(vm->host_buf) - 1, &out_len
    );

    if (had_deadline) {
        vm->deadline_ns = diri_qjs_now_ns() + saved_rem;
    }

    JS_FreeCString(ctx, op);
    if (free_arg && arg_str) JS_FreeCString(ctx, arg_str);
    if (!JS_IsUndefined(json_val)) JS_FreeValue(ctx, json_val);

    if (out_len < 0) out_len = 0;
    if (out_len >= (int32_t)sizeof(vm->host_buf)) out_len = (int32_t)sizeof(vm->host_buf) - 1;
    vm->host_buf[out_len] = '\0';

    if (rc != 0) {
        return JS_ThrowTypeError(ctx, "%s", out_len > 0 ? vm->host_buf : "permission denied or host call failed");
    }
    if (out_len == 0) return JS_NULL;
    JSValue parsed = JS_ParseJSON(ctx, vm->host_buf, (size_t)out_len, "<host>");
    if (JS_IsException(parsed)) {
        JSValue exc = JS_GetException(ctx);
        JS_FreeValue(ctx, exc);
        return JS_NewStringLen(ctx, vm->host_buf, (size_t)out_len);
    }
    return parsed;
}

static void seal_sandbox(JSContext *ctx) {
    JSValue global = JS_GetGlobalObject(ctx);

    // Replace globalThis.eval and globalThis.Function with throwing stubs and seal them.
    JSValue blocked = JS_NewCFunction(ctx, qjs_blocked_codegen, "blocked", 0);
    JSAtom eval_atom = JS_NewAtom(ctx, "eval");
    JSAtom fn_atom = JS_NewAtom(ctx, "Function");

    JS_DefinePropertyValue(ctx, global, eval_atom, JS_DupValue(ctx, blocked), 0);
    JS_DefinePropertyValue(ctx, global, fn_atom, JS_DupValue(ctx, blocked), 0);

    // Also neuter Function.prototype.constructor, AsyncFunction, GeneratorFunction, AsyncGeneratorFunction
    static const char *seal_src =
        "(function(blocked) {\n"
        "  'use strict';\n"
        "  const protos = [\n"
        "    Object.getPrototypeOf(function(){}),\n"
        "    Object.getPrototypeOf(async function(){}),\n"
        "    Object.getPrototypeOf(function*(){}),\n"
        "    Object.getPrototypeOf(async function*(){})\n"
        "  ];\n"
        "  for (const p of protos) {\n"
        "    try {\n"
        "      Object.defineProperty(p, 'constructor', {\n"
        "        value: blocked, writable: false, enumerable: false, configurable: false\n"
        "      });\n"
        "    } catch (_) {}\n"
        "  }\n"
        "})\n";

    JSValue fn = JS_Eval(ctx, seal_src, strlen(seal_src), "<seal>", JS_EVAL_TYPE_GLOBAL);
    if (!JS_IsException(fn)) {
        JSValue r = JS_Call(ctx, fn, JS_UNDEFINED, 1, &blocked);
        JS_FreeValue(ctx, r);
    } else {
        JSValue exc = JS_GetException(ctx);
        JS_FreeValue(ctx, exc);
    }
    JS_FreeValue(ctx, fn);

    JS_FreeAtom(ctx, eval_atom);
    JS_FreeAtom(ctx, fn_atom);
    JS_FreeValue(ctx, blocked);
    JS_FreeValue(ctx, global);
}

static void bind_diri_api(JSContext *ctx) {
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue diri = JS_NewObject(ctx);
    JSValue draw = JS_NewObject(ctx);
    JSValue ui   = JS_NewObject(ctx);

    // draw.*
    JS_SetPropertyStr(ctx, draw, "rect",        JS_NewCFunctionMagic(ctx, qjs_ui_call, "rect", 8, JS_CFUNC_generic_magic, DIRI_PUI_RECT));
    JS_SetPropertyStr(ctx, draw, "line",        JS_NewCFunctionMagic(ctx, qjs_ui_call, "line", 6, JS_CFUNC_generic_magic, DIRI_PUI_LINE));
    JS_SetPropertyStr(ctx, draw, "curve",       JS_NewCFunctionMagic(ctx, qjs_ui_call, "curve", 10, JS_CFUNC_generic_magic, DIRI_PUI_CURVE));
    JS_SetPropertyStr(ctx, draw, "text",        JS_NewCFunctionMagic(ctx, qjs_ui_call, "text", 8, JS_CFUNC_generic_magic, DIRI_PUI_TEXT));
    JS_SetPropertyStr(ctx, draw, "textMeasure", JS_NewCFunctionMagic(ctx, qjs_ui_call, "textMeasure", 3, JS_CFUNC_generic_magic, DIRI_PUI_TEXT_MEASURE));
    JS_SetPropertyStr(ctx, draw, "clipPush",    JS_NewCFunctionMagic(ctx, qjs_ui_call, "clipPush", 4, JS_CFUNC_generic_magic, DIRI_PUI_CLIP_PUSH));
    JS_SetPropertyStr(ctx, draw, "clipPop",     JS_NewCFunctionMagic(ctx, qjs_ui_call, "clipPop", 0, JS_CFUNC_generic_magic, DIRI_PUI_CLIP_POP));
    JS_SetPropertyStr(ctx, draw, "icon",        JS_NewCFunctionMagic(ctx, qjs_ui_call, "icon", 5, JS_CFUNC_generic_magic, DIRI_PUI_ICON));

    // ui.*
    JS_SetPropertyStr(ctx, ui, "button",     JS_NewCFunctionMagic(ctx, qjs_ui_call, "button", 8, JS_CFUNC_generic_magic, DIRI_PUI_BUTTON));
    JS_SetPropertyStr(ctx, ui, "tab",        JS_NewCFunctionMagic(ctx, qjs_ui_call, "tab", 7, JS_CFUNC_generic_magic, DIRI_PUI_TAB));
    JS_SetPropertyStr(ctx, ui, "row",        JS_NewCFunctionMagic(ctx, qjs_ui_call, "row", 6, JS_CFUNC_generic_magic, DIRI_PUI_ROW));
    JS_SetPropertyStr(ctx, ui, "pill",       JS_NewCFunctionMagic(ctx, qjs_ui_call, "pill", 5, JS_CFUNC_generic_magic, DIRI_PUI_PILL));
    JS_SetPropertyStr(ctx, ui, "divider",    JS_NewCFunctionMagic(ctx, qjs_ui_call, "divider", 3, JS_CFUNC_generic_magic, DIRI_PUI_DIVIDER));
    JS_SetPropertyStr(ctx, ui, "input",      JS_NewCFunctionMagic(ctx, qjs_ui_call, "input", 6, JS_CFUNC_generic_magic, DIRI_PUI_INPUT));
    JS_SetPropertyStr(ctx, ui, "checkbox",   JS_NewCFunctionMagic(ctx, qjs_ui_call, "checkbox", 5, JS_CFUNC_generic_magic, DIRI_PUI_CHECKBOX));
    JS_SetPropertyStr(ctx, ui, "metric",     JS_NewCFunctionMagic(ctx, qjs_ui_call, "metric", 8, JS_CFUNC_generic_magic, DIRI_PUI_METRIC));
    JS_SetPropertyStr(ctx, ui, "surface",    JS_NewCFunctionMagic(ctx, qjs_ui_call, "surface", 6, JS_CFUNC_generic_magic, DIRI_PUI_SURFACE));
    JS_SetPropertyStr(ctx, ui, "themeColor", JS_NewCFunctionMagic(ctx, qjs_ui_call, "themeColor", 1, JS_CFUNC_generic_magic, DIRI_PUI_THEME_COLOR));
    JS_SetPropertyStr(ctx, ui, "setCursor",  JS_NewCFunctionMagic(ctx, qjs_ui_call, "setCursor", 1, JS_CFUNC_generic_magic, DIRI_PUI_SET_CURSOR));
    JS_SetPropertyStr(ctx, ui, "scroll",     JS_NewCFunctionMagic(ctx, qjs_ui_call, "scroll", 5, JS_CFUNC_generic_magic, DIRI_PUI_SCROLL_INFO));
    JS_SetPropertyStr(ctx, ui, "clearInput", JS_NewCFunctionMagic(ctx, qjs_ui_call, "clearInput", 1, JS_CFUNC_generic_magic, DIRI_PUI_INPUT_CLEAR));

    JS_SetPropertyStr(ctx, diri, "draw", draw);
    JS_SetPropertyStr(ctx, diri, "ui", ui);
    JS_SetPropertyStr(ctx, diri, "call", JS_NewCFunction(ctx, qjs_host_call, "call", 2));

    // Attach ergonomic frozen wrappers for all capability-gated host APIs.
    JS_SetPropertyStr(ctx, global, "diri", diri);

    static const char *helpers_src =
        "(function() {\n"
        "  'use strict';\n"
        "  const d = globalThis.diri;\n"
        "  const c = d.call;\n"
        "  d.theme = {\n"
        "    color: (tok) => d.ui.themeColor(tok),\n"
        "    BG: 0, SURFACE: 1, ELEVATED: 2, BORDER: 3, BORDER_STRONG: 4,\n"
        "    TEXT: 5, TEXT_SECONDARY: 6, TEXT_MUTED: 7, ACCENT: 8,\n"
        "    GOOD: 9, WARN: 10, BAD: 11, HOVER: 12, ACTIVE: 13,\n"
        "    PRIMARY_BG: 14, PRIMARY_FG: 15,\n"
        "    SERIES_0: 16, SERIES_1: 17, SERIES_2: 18, SERIES_3: 19,\n"
        "    SERIES_4: 20, SERIES_5: 21, SERIES_6: 22, SERIES_7: 23\n"
        "  };\n"
        "  d.storage = {\n"
        "    get: (key, scope) => c('storage.get', { key, scope: scope || 'global' }),\n"
        "    set: (key, value, scope) => c('storage.set', { key, value, scope: scope || 'global' }),\n"
        "    del: (key, scope) => c('storage.del', { key, scope: scope || 'global' }),\n"
        "    list: (prefix, scope) => c('storage.list', { prefix: prefix || '', scope: scope || 'global' })\n"
        "  };\n"
        "  d.threads = {\n"
        "    list: (opts) => c('threads.list', opts || {}),\n"
        "    active: () => c('threads.active', {}),\n"
        "    send: (thread_id, text, meta) => c('threads.send', { thread_id, text, meta: meta || {} })\n"
        "  };\n"
        "  d.events = {\n"
        "    list: (opts) => c('events.list', opts || {})\n"
        "  };\n"
        "  d.notes = {\n"
        "    list: () => c('notes.list', {})\n"
        "  };\n"
        "  d.schedules = {\n"
        "    list: () => c('schedules.list', {})\n"
        "  };\n"
        "  d.nav = {\n"
        "    openThread: (id) => c('nav.open_thread', { id }),\n"
        "    openNote: (id) => c('nav.open_note', { id }),\n"
        "    openDiff: (cwd, sha) => c('nav.open_diff', { cwd: cwd || '', sha: sha || '' }),\n"
        "    openFile: (path, line) => c('nav.open_file', { path, line: line || 1 }),\n"
        "    openUrl: (url) => c('nav.open_url', { url })\n"
        "  };\n"
        "  d.git = {\n"
        "    log: (cwd, limit) => c('git.log', { cwd: cwd || '', limit: limit || 80 }),\n"
        "    status: (cwd) => c('git.status', { cwd: cwd || '' }),\n"
        "    branches: (cwd) => c('git.branches', { cwd: cwd || '' })\n"
        "  };\n"
        "  d.exec = (bin, argv, cwd) => c('exec', { bin, argv: argv || [], cwd: cwd || '' });\n"
        "  d.mcp = {\n"
        "    call: (server, tool, args) => c('mcp.call', { server, tool, args: args || {} })\n"
        "  };\n"
        "  d.fs = {\n"
        "    read: (relPath) => c('fs.read', { path: relPath })\n"
        "  };\n"
        "  for (const k of Object.keys(d)) {\n"
        "    if (d[k] && typeof d[k] === 'object') Object.freeze(d[k]);\n"
        "  }\n"
        "  Object.freeze(d);\n"
        "  Object.defineProperty(globalThis, 'diri', { value: d, writable: false, configurable: false });\n"
        "})();\n";

    JSValue r = JS_Eval(ctx, helpers_src, strlen(helpers_src), "<diri-api>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(r)) {
        JSValue exc = JS_GetException(ctx);
        JS_FreeValue(ctx, exc);
    }
    JS_FreeValue(ctx, r);
    JS_FreeValue(ctx, global);
}

DiriQjsVm *diri_qjs_new(size_t mem_limit_bytes, size_t stack_limit_bytes,
                        DiriPluginUiFn ui_fn, DiriPluginHostFn host_fn, void *user_data) {
    DiriQjsVm *vm = (DiriQjsVm *)calloc(1, sizeof(DiriQjsVm));
    if (!vm) return NULL;
    vm->ui_fn = ui_fn;
    vm->host_fn = host_fn;
    vm->user_data = user_data;

    vm->rt = JS_NewRuntime();
    if (!vm->rt) { free(vm); return NULL; }

    if (mem_limit_bytes > 0) JS_SetMemoryLimit(vm->rt, mem_limit_bytes);
    if (stack_limit_bytes > 0) JS_SetMaxStackSize(vm->rt, stack_limit_bytes);
    JS_SetInterruptHandler(vm->rt, qjs_interrupt_cb, vm);
    JS_SetModuleLoaderFunc(vm->rt, NULL, qjs_deny_module_loader, vm);

    vm->ctx = JS_NewContext(vm->rt);
    if (!vm->ctx) {
        JS_FreeRuntime(vm->rt);
        free(vm);
        return NULL;
    }
    JS_SetContextOpaque(vm->ctx, vm);
    bind_diri_api(vm->ctx);
    seal_sandbox(vm->ctx);
    return vm;
}

void diri_qjs_free(DiriQjsVm *vm) {
    if (!vm) return;
    if (vm->ctx) JS_FreeContext(vm->ctx);
    if (vm->rt) JS_FreeRuntime(vm->rt);
    free(vm);
}

int32_t diri_qjs_load(DiriQjsVm *vm, const char *code, size_t code_len,
                      const char *filename, uint32_t budget_ms,
                      char *err_buf, int32_t err_cap) {
    if (!vm || !vm->ctx || !code) {
        copy_err(err_buf, err_cap, "invalid VM or empty source");
        return -1;
    }
    char *nul_code = (char *)malloc(code_len + 1);
    if (!nul_code) {
        copy_err(err_buf, err_cap, "out of memory");
        return -1;
    }
    memcpy(nul_code, code, code_len);
    nul_code[code_len] = '\0';

    JS_UpdateStackTop(vm->rt); // the app calls in from frames of different depths
    vm->timed_out = false;
    vm->deadline_ns = budget_ms > 0 ? diri_qjs_now_ns() + (uint64_t)budget_ms * 1000000ULL : 0;

    JSValue val = JS_Eval(vm->ctx, nul_code, code_len, filename ? filename : "plugin.js", JS_EVAL_TYPE_GLOBAL);
    vm->deadline_ns = 0;
    free(nul_code);

    if (JS_IsException(val)) {
        extract_js_exception(vm, err_buf, err_cap);
        JS_FreeValue(vm->ctx, val);
        return -1;
    }
    JS_FreeValue(vm->ctx, val);
    return 0;
}

int32_t diri_qjs_call(DiriQjsVm *vm, const char *fn_name,
                      const char *arg_json, int32_t arg_len,
                      uint32_t budget_ms,
                      char *out_buf, int32_t out_cap, int32_t *out_len,
                      char *err_buf, int32_t err_cap) {
    if (out_len) *out_len = 0;
    if (!vm || !vm->ctx || !fn_name) return -1;

    // Arm wall-clock deadline BEFORE any property lookup / getter / Proxy / JSON stringify!
    JS_UpdateStackTop(vm->rt); // the app calls in from frames of different depths
    vm->timed_out = false;
    vm->deadline_ns = budget_ms > 0 ? diri_qjs_now_ns() + (uint64_t)budget_ms * 1000000ULL : 0;

    JSValue global = JS_GetGlobalObject(vm->ctx);
    JSValue target = JS_GetPropertyStr(vm->ctx, global, "plugin");
    if (JS_IsException(target)) {
        vm->deadline_ns = 0;
        extract_js_exception(vm, err_buf, err_cap);
        JS_FreeValue(vm->ctx, global);
        return -1;
    }
    JSValue fn = JS_UNDEFINED;
    JSValue this_obj = global;

    if (JS_IsObject(target)) {
        fn = JS_GetPropertyStr(vm->ctx, target, fn_name);
        if (JS_IsException(fn)) {
            vm->deadline_ns = 0;
            extract_js_exception(vm, err_buf, err_cap);
            JS_FreeValue(vm->ctx, target);
            JS_FreeValue(vm->ctx, global);
            return -1;
        }
        this_obj = target;
    }
    if (!JS_IsFunction(vm->ctx, fn)) {
        JS_FreeValue(vm->ctx, fn);
        fn = JS_GetPropertyStr(vm->ctx, global, fn_name);
        if (JS_IsException(fn)) {
            vm->deadline_ns = 0;
            extract_js_exception(vm, err_buf, err_cap);
            JS_FreeValue(vm->ctx, target);
            JS_FreeValue(vm->ctx, global);
            return -1;
        }
        this_obj = global;
    }
    if (!JS_IsFunction(vm->ctx, fn)) {
        vm->deadline_ns = 0;
        JS_FreeValue(vm->ctx, fn);
        JS_FreeValue(vm->ctx, target);
        JS_FreeValue(vm->ctx, global);
        return 1; // Not defined (optional hook)
    }

    JSValue arg = JS_UNDEFINED;
    if (arg_json && arg_len > 0) {
        char stack_arg[1024];
        char *buf = (size_t)arg_len < sizeof(stack_arg) ? stack_arg : (char *)malloc((size_t)arg_len + 1);
        if (buf) {
            memcpy(buf, arg_json, (size_t)arg_len);
            buf[arg_len] = '\0';
            arg = JS_ParseJSON(vm->ctx, buf, (size_t)arg_len, "<arg>");
            if (JS_IsException(arg)) {
                JSValue exc = JS_GetException(vm->ctx);
                JS_FreeValue(vm->ctx, exc);
                arg = JS_NewStringLen(vm->ctx, buf, (size_t)arg_len);
            }
            if (buf != stack_arg) free(buf);
        }
    }

    JSValue res = JS_Call(vm->ctx, fn, this_obj, JS_IsUndefined(arg) ? 0 : 1, &arg);

    JS_FreeValue(vm->ctx, arg);
    JS_FreeValue(vm->ctx, fn);
    JS_FreeValue(vm->ctx, target);
    JS_FreeValue(vm->ctx, global);

    if (JS_IsException(res)) {
        vm->deadline_ns = 0;
        extract_js_exception(vm, err_buf, err_cap);
        JS_FreeValue(vm->ctx, res);
        return -1;
    }

    if (out_buf && out_cap > 0 && !JS_IsUndefined(res) && !JS_IsNull(res)) {
        if (JS_IsString(res)) {
            size_t slen = 0;
            const char *s = JS_ToCStringLen(vm->ctx, &slen, res);
            if (s) {
                int32_t n = (int32_t)slen < out_cap - 1 ? (int32_t)slen : out_cap - 1;
                memcpy(out_buf, s, (size_t)n);
                out_buf[n] = '\0';
                if (out_len) *out_len = n;
                JS_FreeCString(vm->ctx, s);
            }
        } else {
            JSValue jv = JS_JSONStringify(vm->ctx, res, JS_UNDEFINED, JS_UNDEFINED);
            if (JS_IsException(jv)) {
                vm->deadline_ns = 0;
                extract_js_exception(vm, err_buf, err_cap);
                JS_FreeValue(vm->ctx, jv);
                JS_FreeValue(vm->ctx, res);
                return -1;
            }
            if (JS_IsString(jv)) {
                size_t slen = 0;
                const char *s = JS_ToCStringLen(vm->ctx, &slen, jv);
                if (s) {
                    int32_t n = (int32_t)slen < out_cap - 1 ? (int32_t)slen : out_cap - 1;
                    memcpy(out_buf, s, (size_t)n);
                    out_buf[n] = '\0';
                    if (out_len) *out_len = n;
                    JS_FreeCString(vm->ctx, s);
                }
            }
            JS_FreeValue(vm->ctx, jv);
        }
    }

    vm->deadline_ns = 0;
    JS_FreeValue(vm->ctx, res);
    return 0;
}

size_t diri_qjs_mem_used(DiriQjsVm *vm) {
    if (!vm || !vm->rt) return 0;
    JSMemoryUsage usage;
    JS_ComputeMemoryUsage(vm->rt, &usage);
    return (size_t)usage.memory_used_size;
}

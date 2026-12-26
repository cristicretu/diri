// QuickJS for a plugin's own process (plugin_host.odin): one runtime, the native functions
// plugin_api.js builds the `diri` object from, and calls into what it returns.
//
// quickjs-libc is not linked: there is no os, std, file or network module to reach.

#include "vendor/quickjs/quickjs.h"

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

uint64_t diri_plugin_cpu_ns(void);         // plugin_sandbox.c
void diri_plugin_cpu_limit(uint32_t ms);

// Plugin_Js_Args in plugin_host.odin.
typedef struct {
    double f[10];
    uint32_t c[2];
    const char *s[3];
    size_t n[3];
    const char *out; // Input: its text
    size_t out_n;
} Args;

typedef double (*UiFn)(void *user, int32_t op, Args *a);
typedef double (*NameFn)(void *user, int32_t kind, const char *s, size_t n); // "mono" or "#ff8800" to its number
typedef void (*SendFn)(void *user, int32_t what, double id, const char *a, size_t an, const char *b, size_t bn);

enum { SEND_CALL, SEND_LOG, SEND_ERROR, SEND_FAIL };
enum { FN_INIT, FN_RENDER, FN_KEY, FN_POINTER, FN_WHEEL, FN_SETTLE, FN_EVENT, FN_TICK, FN_NEXT, FN_SHOWN, FN_CONTEXT, FN_COUNT };
static const char *const FN_NAMES[FN_COUNT] = {"init", "render", "key", "pointer", "wheel", "settle", "event", "tick", "next", "shown", "context"};

#define CALL_NUMS 5
#define LOOSE_MAX 16

typedef struct {
    JSRuntime *rt;
    JSContext *ctx;
    UiFn ui;
    NameFn name;
    SendFn send;
    void *user;
    JSValue fns[FN_COUNT];
    JSValue loose[LOOSE_MAX]; // promises rejected with nobody listening, so far
    JSValue loose_why[LOOSE_MAX];
    int loose_n;
    uint64_t cpu_end;
    bool too_long;
    char err[2048];
    char *out;
    size_t out_n;
} DiriQjs;

// ── Functions that draw or answer at once ────────────────────────────────────
//
// args, in order: s text  f number  b yes/no  c colour (number, "muted", "#rrggbb")
//                 k theme colour  y text style  a alignment  v button variant  t tone  i icon  u cursor
// Texts, colours and numbers each fill their own slots of Args. ret: v nothing  n number  b yes/no
// u colour  i {value, submitted, changed}.

typedef struct {
    const char *group, *name, *args;
    char ret;
    double def[10]; // by number slot, when an argument is missing
} Fn;

// Same order as Plugin_Op_Kind.
static const Fn UI_FNS[] = {
    {"draw", "rect", "ffffcfcf", 'v', {0}},
    {"draw", "line", "fffffc", 'v', {0, 0, 0, 0, 1.5}},
    {"draw", "curve", "fffffffffc", 'v', {0, 0, 0, 0, 0, 0, 0, 0, 1.5}},
    {"draw", "text", "sffffcya", 'v', {0, 0, 0, 13}},
    {"draw", "clipPush", "ffff", 'v', {0}},
    {"draw", "clipPop", "", 'v', {0}},
    {"ui", "button", "ssffffvb", 'b', {0, 0, 80, 30, 1}},
    {"ui", "tab", "ssffffb", 'b', {0, 0, 80, 28}},
    {"ui", "row", "sffffb", 'n', {0, 0, 0, 34}},
    {"ui", "pill", "sffft", 'n', {0, 0, 20}},
    {"ui", "divider", "fff", 'v', {0}},
    {"ui", "input", "ssffff", 'i', {0, 0, 200, 32}},
    {"ui", "checkbox", "ssffb", 'b', {0}},
    {"ui", "metric", "sssfffft", 'v', {0, 0, 140, 56}},
    {"ui", "surface", "ffffff", 'v', {0, 0, 0, 0, 1, 10}},
    {"draw", "icon", "fffic", 'v', {0, 0, 14}},
    {"ui", "scroll", "fffff", 'n', {0}},
    {"draw", "image", "ffffff", 'v', {0}}, // and the number of the picture (plugin_api.js)
    {"ui", "hit", "sffff", 'b', {0}},
    {"draw", "textMeasure", "sfy", 'n', {13}},
    {"ui", "themeColor", "k", 'u', {5}},
    {"ui", "setCursor", "u", 'v', {0}},
    {"ui", "hovered", "s", 'b', {0}},
    {"ui", "setInput", "ss", 'v', {0}},
    {"ui", "scrollTo", "ff", 'v', {0}},
};
#define UI_FN_COUNT ((int)(sizeof UI_FNS / sizeof UI_FNS[0]))

static JSValue ui_call(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv, int op) {
    (void)this_val;
    DiriQjs *vm = JS_GetContextOpaque(ctx);
    const Fn *fn = &UI_FNS[op];
    Args a;
    memset(&a, 0, sizeof a);
    memcpy(a.f, fn->def, sizeof a.f);
    int nf = 0, nc = 0, ns = 0;
    JSValue ret = JS_UNDEFINED;
    for (int i = 0; fn->args[i]; i++) {
        char want = fn->args[i];
        bool given = i < argc && !JS_IsUndefined(argv[i]) && !JS_IsNull(argv[i]);
        if (want == 's') {
            if (given && !(a.s[ns] = JS_ToCStringLen(ctx, &a.n[ns], argv[i]))) goto failed;
            ns++;
        } else if (want == 'b') {
            if (given) a.f[nf] = JS_ToBool(ctx, argv[i]) > 0;
            nf++;
        } else {
            double d = want == 'c' ? 0 : a.f[nf];
            if (given && want != 'f' && JS_IsString(argv[i])) {
                size_t n;
                const char *s = JS_ToCStringLen(ctx, &n, argv[i]);
                if (!s) goto failed;
                d = vm->name(vm->user, want, s, n);
                if (d < 0) JS_ThrowTypeError(ctx, "%s.%s: no such name: %s", fn->group, fn->name, s);
                JS_FreeCString(ctx, s);
                if (d < 0) goto failed;
            } else if (given && JS_ToFloat64(ctx, &d, argv[i]) != 0) {
                goto failed;
            }
            if (want == 'c') a.c[nc++] = d >= 0 && d <= 4294967295.0 ? (uint32_t)d : 0;
            else a.f[nf++] = d;
        }
    }
    double r = vm->ui(vm->user, op, &a);
    switch (fn->ret) {
    case 'n': ret = JS_NewFloat64(ctx, r); break;
    case 'u': ret = JS_NewUint32(ctx, (uint32_t)r); break;
    case 'b': ret = JS_NewBool(ctx, r != 0); break;
    case 'i':
        ret = JS_NewObject(ctx);
        JS_SetPropertyStr(ctx, ret, "value", JS_NewStringLen(ctx, a.out ? a.out : "", a.out ? a.out_n : 0));
        JS_SetPropertyStr(ctx, ret, "changed", JS_NewBool(ctx, ((int)r & 1) != 0));
        JS_SetPropertyStr(ctx, ret, "submitted", JS_NewBool(ctx, ((int)r & 2) != 0));
        break;
    }
    goto done;
failed:
    ret = JS_EXCEPTION;
done:
    for (int i = 0; i < 3; i++) if (a.s[i]) JS_FreeCString(ctx, a.s[i]);
    return ret;
}

// send(what, id, a, b): a call to Diri, or a line for the author.
static JSValue send_call(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv, int what) {
    (void)this_val;
    DiriQjs *vm = JS_GetContextOpaque(ctx);
    double id = 0;
    size_t an = 0, bn = 0;
    if (argc < 3 || JS_ToFloat64(ctx, &id, argv[0]) != 0) return JS_EXCEPTION;
    const char *a = JS_ToCStringLen(ctx, &an, argv[1]);
    const char *b = a ? JS_ToCStringLen(ctx, &bn, argv[2]) : NULL;
    if (b) vm->send(vm->user, what, id, a, an, b, bn);
    if (a) JS_FreeCString(ctx, a);
    if (!b) return JS_EXCEPTION;
    JS_FreeCString(ctx, b);
    return JS_UNDEFINED;
}

// ── Running plugin code ──────────────────────────────────────────────────────

static int over_budget(JSContext *ctx, void *opaque) {
    (void)ctx;
    DiriQjs *vm = opaque;
    if (vm->cpu_end == 0 || diri_plugin_cpu_ns() < vm->cpu_end) return 0;
    vm->too_long = true;
    return 1;
}

static void budget(DiriQjs *vm, uint32_t ms) {
    vm->cpu_end = ms ? diri_plugin_cpu_ns() + (uint64_t)ms * 1000000ull : 0;
    // The engine only looks at the budget between steps of the plugin's code. One step that never
    // ends (a search through a huge text) is stopped with the process.
    diri_plugin_cpu_limit(ms ? ms + ms / 2 + 250 : 0);
}

// The message, and where it happened: "TypeError: x is not a function (plugin.js:12:3)".
static void describe(DiriQjs *vm, JSValue exc, char *dst, size_t cap) {
    JSContext *ctx = vm->ctx;
    const char *msg = JS_ToCString(ctx, exc);
    if (!msg) JS_FreeValue(ctx, JS_GetException(ctx));
    snprintf(dst, cap, "%s", msg ? msg : "unknown error");
    if (msg) JS_FreeCString(ctx, msg);
    if (!JS_IsObject(exc)) return;
    JSValue st = JS_GetPropertyStr(ctx, exc, "stack");
    if (JS_IsException(st)) {
        JS_FreeValue(ctx, JS_GetException(ctx));
        return;
    }
    const char *stack = JS_IsString(st) ? JS_ToCString(ctx, st) : NULL;
    if (JS_IsString(st) && !stack) JS_FreeValue(ctx, JS_GetException(ctx));
    if (stack) {
        const char *open = strchr(stack, '(');
        const char *close = open ? strchr(open, ')') : NULL;
        while (close && !memchr(open, ':', (size_t)(close - open))) { // "(native)": one of the engine's own
            open = strchr(close, '(');
            close = open ? strchr(open, ')') : NULL;
        }
        size_t n = strlen(dst);
        if (close && close - open < 200 && n + 210 < cap) snprintf(dst + n, cap - n, " %.*s", (int)(close - open + 1), open);
        JS_FreeCString(ctx, stack);
    }
    JS_FreeValue(ctx, st);
}

static int32_t failed(DiriQjs *vm) {
    JSValue exc = JS_GetException(vm->ctx);
    vm->err[0] = 0;
    if (!vm->too_long || JS_IsObject(exc)) describe(vm, exc, vm->err, sizeof vm->err);
    JS_FreeValue(vm->ctx, exc);
    return -1;
}

static void on_rejection(JSContext *ctx, JSValueConst promise, JSValueConst reason, bool is_handled, void *opaque) {
    DiriQjs *vm = opaque;
    if (!is_handled) {
        if (vm->loose_n == LOOSE_MAX) return;
        vm->loose[vm->loose_n] = JS_DupValue(ctx, promise);
        vm->loose_why[vm->loose_n++] = JS_DupValue(ctx, reason);
        return;
    }
    for (int i = 0; i < vm->loose_n; i++) {
        if (JS_VALUE_GET_PTR(vm->loose[i]) != JS_VALUE_GET_PTR(promise)) continue;
        JS_FreeValue(ctx, vm->loose[i]);
        JS_FreeValue(ctx, vm->loose_why[i]);
        vm->loose_n--;
        vm->loose[i] = vm->loose[vm->loose_n];
        vm->loose_why[i] = vm->loose_why[vm->loose_n];
        return;
    }
}

// What `await` and `then` left to do. A rejection nobody caught by then is told to the author.
static int32_t run_jobs(DiriQjs *vm) {
    JSContext *ctx;
    int r;
    // Each may only add another, too short for the engine to look at the budget in.
    for (unsigned n = 1; (r = JS_ExecutePendingJob(vm->rt, &ctx)) > 0; n++) {
        if (vm->too_long || (n % 32 == 0 && over_budget(ctx, vm))) return failed(vm);
    }
    if (r < 0) return failed(vm); // what a function throws is a rejection: this is time or memory running out
    // Snapshot and clear before calling describe(), whose toString()/stack getter can run plugin JS
    // and synchronously invoke on_rejection(is_handled=true) via .catch().
    JSValue loose[LOOSE_MAX], why[LOOSE_MAX];
    int loose_n = vm->loose_n;
    for (int i = 0; i < loose_n; i++) {
        loose[i] = vm->loose[i];
        why[i] = vm->loose_why[i];
    }
    vm->loose_n = 0;
    for (int i = 0; i < loose_n; i++) {
        char msg[1024];
        describe(vm, why[i], msg, sizeof msg);
        vm->send(vm->user, SEND_ERROR, 0, msg, strlen(msg), "", 0);
        JS_FreeValue(vm->ctx, loose[i]);
        JS_FreeValue(vm->ctx, why[i]);
    }
    return 0;
}

const char *diri_qjs_error(DiriQjs *vm) { return vm->err; }
int32_t diri_qjs_too_long(DiriQjs *vm) { return vm->too_long; }

// 0, or -1 with diri_qjs_error. `num` and `out` get what the function returned; `out` holds until
// the next call.
int32_t diri_qjs_call(DiriQjs *vm, int32_t which, const char *a, size_t an, const char *b, size_t bn, const double *nums,
                      uint32_t budget_ms, double *num, const char **out, size_t *out_n) {
    JSContext *ctx = vm->ctx;
    vm->too_long = false;
    budget(vm, budget_ms);
    JSValue argv[2 + CALL_NUMS] = {JS_NewStringLen(ctx, a ? a : "", a ? an : 0), JS_NewStringLen(ctx, b ? b : "", b ? bn : 0)};
    for (int i = 0; i < CALL_NUMS; i++) argv[2 + i] = JS_NewFloat64(ctx, nums[i]);
    JSValue r = JS_Call(ctx, vm->fns[which], JS_UNDEFINED, 2 + CALL_NUMS, argv);
    for (int i = 0; i < 2 + CALL_NUMS; i++) JS_FreeValue(ctx, argv[i]);
    int32_t rc = JS_IsException(r) ? failed(vm) : 0;
    if (rc == 0 && num) *num = 0;
    if (rc == 0 && num && JS_IsNumber(r)) JS_ToFloat64(ctx, num, r);
    if (rc == 0 && out) {
        free(vm->out);
        vm->out = NULL;
        vm->out_n = 0;
        const char *s = JS_IsString(r) ? JS_ToCStringLen(ctx, &vm->out_n, r) : NULL;
        if (s) {
            vm->out = malloc(vm->out_n + 1);
            if (vm->out) memcpy(vm->out, s, vm->out_n + 1);
            else vm->out_n = 0;
            JS_FreeCString(ctx, s);
        }
        *out = vm->out;
        *out_n = vm->out_n;
    }
    JS_FreeValue(ctx, r);
    if (rc == 0) rc = run_jobs(vm);
    if (rc == 0 && vm->too_long) rc = failed(vm); // an async function made a rejection of it
    budget(vm, 0);
    return rc;
}

static int32_t eval(DiriQjs *vm, const char *code, size_t n, const char *name, JSValue *out) {
    JSValue r = JS_Eval(vm->ctx, code, n, name, JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(r)) return failed(vm);
    if (out) *out = r;
    else JS_FreeValue(vm->ctx, r);
    return 0;
}

// `code` ends with a zero byte that `n` leaves out (JS_Eval reads it).
int32_t diri_qjs_load(DiriQjs *vm, const char *code, size_t n, const char *name, uint32_t budget_ms) {
    vm->too_long = false;
    budget(vm, budget_ms);
    int32_t rc = eval(vm, code, n, name, NULL);
    if (rc == 0) rc = run_jobs(vm);
    budget(vm, 0);
    return rc;
}

static JSModuleDef *no_modules(JSContext *ctx, const char *name, void *opaque) {
    (void)opaque;
    JS_ThrowReferenceError(ctx, "import is not available, bundle %s into the plugin's file", name);
    return NULL;
}

DiriQjs *diri_qjs_new(size_t memory, size_t stack, const char *api, size_t api_n, UiFn ui, NameFn name, SendFn send, void *user) {
    DiriQjs *vm = calloc(1, sizeof *vm);
    if (!vm) return NULL;
    vm->ui = ui;
    vm->name = name;
    vm->send = send;
    vm->user = user;
    vm->rt = JS_NewRuntime();
    vm->ctx = vm->rt ? JS_NewContext(vm->rt) : NULL;
    if (!vm->ctx) return NULL;
    JS_SetMemoryLimit(vm->rt, memory);
    JS_SetMaxStackSize(vm->rt, stack);
    JS_SetInterruptHandler(vm->rt, over_budget, vm);
    JS_SetModuleLoaderFunc(vm->rt, NULL, no_modules, NULL);
    JS_SetHostPromiseRejectionTracker(vm->rt, on_rejection, vm);
    JS_SetContextOpaque(vm->ctx, vm);

    JSContext *ctx = vm->ctx;
    JSValue native = JS_NewObject(ctx);
    JSValue draw = JS_NewObject(ctx), uio = JS_NewObject(ctx);
    for (int i = 0; i < UI_FN_COUNT; i++)
        JS_SetPropertyStr(ctx, UI_FNS[i].group[0] == 'd' ? draw : uio, UI_FNS[i].name,
                          JS_NewCFunctionMagic(ctx, ui_call, UI_FNS[i].name, (int)strlen(UI_FNS[i].args), JS_CFUNC_generic_magic, i));
    JS_SetPropertyStr(ctx, native, "draw", draw);
    JS_SetPropertyStr(ctx, native, "ui", uio);
    static const char *const sends[] = {"call", "log", "error", "fail"};
    for (int i = 0; i < 4; i++) JS_SetPropertyStr(ctx, native, sends[i], JS_NewCFunctionMagic(ctx, send_call, sends[i], 3, JS_CFUNC_generic_magic, i));

    JSValue make = JS_UNDEFINED;
    int32_t rc = eval(vm, api, api_n, "diri", &make);
    if (rc == 0) {
        JSValue fns = JS_Call(ctx, make, JS_UNDEFINED, 1, &native);
        if (JS_IsException(fns)) rc = failed(vm);
        for (int i = 0; rc == 0 && i < FN_COUNT; i++) vm->fns[i] = JS_GetPropertyStr(ctx, fns, FN_NAMES[i]);
        JS_FreeValue(ctx, fns);
    }
    JS_FreeValue(ctx, make);
    JS_FreeValue(ctx, native);
    if (rc != 0) fprintf(stderr, "plugin_api.js: %s\n", vm->err);
    return rc == 0 ? vm : NULL;
}

// Exposes C ABI sizes, offsets and dispatch-table counts so tests verify the Odin bridge stays in lockstep.
void diri_qjs_abi_info(size_t out[10]) {
    size_t max_f = 0, max_c = 0, max_s = 0;
    for (int i = 0; i < UI_FN_COUNT; i++) {
        size_t nf = 0, nc = 0, ns = 0;
        for (const char *p = UI_FNS[i].args; *p; p++) {
            if (*p == 's') ns++;
            else if (*p == 'c') nc++;
            else nf++;
        }
        if (nf > max_f) max_f = nf;
        if (nc > max_c) max_c = nc;
        if (ns > max_s) max_s = ns;
    }
    out[0] = sizeof(Args);
    out[1] = offsetof(Args, c);
    out[2] = offsetof(Args, s);
    out[3] = offsetof(Args, n);
    out[4] = offsetof(Args, out);
    out[5] = offsetof(Args, out_n);
    out[6] = (size_t)UI_FN_COUNT;
    out[7] = (size_t)FN_COUNT;
    out[8] = (max_f <= 10 && max_c <= 2 && max_s <= 3) ? 1 : 0;
    out[9] = 4; // SEND_CALL..SEND_FAIL
}

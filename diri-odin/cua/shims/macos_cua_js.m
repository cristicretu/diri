// Native macOS persistent JavaScript REPL powered by Apple JavaScriptCore.framework.
// Zero external dependencies, sub-millisecond eval, synchronous Odin host bridge,
// persistent global state across turns, and async/await Promise settling.

#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <JavaScriptCore/JavaScriptCore.h>

#include "cua_shims.h"
#include <stdlib.h>
#include <string.h>

typedef struct {
    JSGlobalContextRef  js_ctx;
    cua_js_host_call_fn host_cb;
    void               *userdata;
} CuaJsContext;

// Thread-local active context for host bridge callbacks (each MCP server runs single-threaded).
static _Thread_local CuaJsContext *t_active_js = NULL;

char *cua_js_strdup(const char *s, int32_t len) {
    if (!s || len <= 0) {
        char *empty = (char *)malloc(1);
        if (empty) empty[0] = '\0';
        return empty;
    }
    char *out = (char *)malloc((size_t)len + 1);
    if (!out) return NULL;
    memcpy(out, s, (size_t)len);
    out[len] = '\0';
    return out;
}

static char *js_string_to_cstr(JSStringRef jstr) {
    if (!jstr) return cua_js_strdup("", 0);
    size_t max_sz = JSStringGetMaximumUTF8CStringSize(jstr);
    char *buf = (char *)malloc(max_sz > 0 ? max_sz : 1);
    if (!buf) return NULL;
    JSStringGetUTF8CString(jstr, buf, max_sz);
    return buf;
}

static char *js_value_to_cstr(JSContextRef ctx, JSValueRef val) {
    if (!val) return cua_js_strdup("", 0);
    JSStringRef s = JSValueToStringCopy(ctx, val, NULL);
    if (!s) return cua_js_strdup("", 0);
    char *out = js_string_to_cstr(s);
    JSStringRelease(s);
    return out;
}

static char *js_format_exception(JSContextRef ctx, JSValueRef exc) {
    if (!exc) return cua_js_strdup("JavaScript error", 16);
    if (JSValueIsObject(ctx, exc)) {
        JSObjectRef obj = JSValueToObject(ctx, exc, NULL);
        if (obj) {
            JSStringRef kStack = JSStringCreateWithUTF8CString("stack");
            JSValueRef vStack = JSObjectGetProperty(ctx, obj, kStack, NULL);
            JSStringRelease(kStack);
            char *msg = js_value_to_cstr(ctx, exc);
            if (vStack && !JSValueIsUndefined(ctx, vStack) && !JSValueIsNull(ctx, vStack)) {
                char *stk = js_value_to_cstr(ctx, vStack);
                if (stk && stk[0] != '\0') {
                    size_t mlen = msg ? strlen(msg) : 0;
                    size_t slen = strlen(stk);
                    char *both = (char *)malloc(mlen + slen + 2);
                    if (both) {
                        if (mlen > 0) memcpy(both, msg, mlen);
                        both[mlen] = '\n';
                        memcpy(both + mlen + 1, stk, slen + 1);
                        free(msg);
                        free(stk);
                        return both;
                    }
                }
                free(stk);
            }
            return msg;
        }
    }
    return js_value_to_cstr(ctx, exc);
}

static JSValueRef host_bridge_trampoline(
    JSContextRef ctx,
    JSObjectRef function,
    JSObjectRef thisObject,
    size_t argumentCount,
    const JSValueRef arguments[],
    JSValueRef *exception
) {
    (void)function;
    (void)thisObject;
    CuaJsContext *c = t_active_js;
    if (!c || !c->host_cb) {
        JSStringRef err = JSStringCreateWithUTF8CString("host bridge unavailable");
        JSValueRef ev = JSValueMakeString(ctx, err);
        JSStringRelease(err);
        if (exception) *exception = ev;
        return JSValueMakeUndefined(ctx);
    }
    char *op = (argumentCount >= 1) ? js_value_to_cstr(ctx, arguments[0]) : cua_js_strdup("", 0);
    char *arg_json = (argumentCount >= 2) ? js_value_to_cstr(ctx, arguments[1]) : cua_js_strdup("{}", 2);

    char *res = c->host_cb(op ? op : "", arg_json ? arg_json : "{}", c->userdata);
    free(op);
    free(arg_json);

    if (!res) {
        return JSValueMakeNull(ctx);
    }
    JSStringRef js_res = JSStringCreateWithUTF8CString(res);
    free(res);
    JSValueRef out = JSValueMakeString(ctx, js_res);
    JSStringRelease(js_res);
    return out;
}

static bool install_bridge_and_prelude(CuaJsContext *c, const char *prelude_js) {
    if (!c || !c->js_ctx) return false;
    JSObjectRef global = JSContextGetGlobalObject(c->js_ctx);

    JSStringRef fn_name = JSStringCreateWithUTF8CString("__diriHost");
    JSObjectRef fn = JSObjectMakeFunctionWithCallback(c->js_ctx, fn_name, host_bridge_trampoline);
    JSObjectSetProperty(c->js_ctx, global, fn_name, fn, kJSPropertyAttributeDontDelete, NULL);
    JSStringRelease(fn_name);

    if (prelude_js && prelude_js[0] != '\0') {
        CuaJsContext *prev = t_active_js;
        t_active_js = c;
        JSStringRef src = JSStringCreateWithUTF8CString(prelude_js);
        JSValueRef exc = NULL;
        JSEvaluateScript(c->js_ctx, src, NULL, NULL, 1, &exc);
        JSStringRelease(src);
        t_active_js = prev;
        if (exc) {
            return false;
        }
    }
    return true;
}

void *cua_js_create(const char *prelude_js, cua_js_host_call_fn cb, void *userdata) {
    CuaJsContext *c = (CuaJsContext *)calloc(1, sizeof(CuaJsContext));
    if (!c) return NULL;
    c->js_ctx = JSGlobalContextCreate(NULL);
    c->host_cb = cb;
    c->userdata = userdata;
    if (!c->js_ctx) {
        free(c);
        return NULL;
    }
    if (!install_bridge_and_prelude(c, prelude_js)) {
        JSGlobalContextRelease(c->js_ctx);
        free(c);
        return NULL;
    }
    return c;
}

void cua_js_destroy(void *ptr) {
    if (!ptr) return;
    CuaJsContext *c = (CuaJsContext *)ptr;
    if (c->js_ctx) {
        JSGlobalContextRelease(c->js_ctx);
        c->js_ctx = NULL;
    }
    free(c);
}

bool cua_js_reset(void *ptr, const char *prelude_js) {
    if (!ptr) return false;
    CuaJsContext *c = (CuaJsContext *)ptr;
    if (c->js_ctx) {
        JSGlobalContextRelease(c->js_ctx);
    }
    c->js_ctx = JSGlobalContextCreate(NULL);
    if (!c->js_ctx) return false;
    return install_bridge_and_prelude(c, prelude_js);
}

static char *drain_repl_logs(JSContextRef ctx) {
    JSStringRef s = JSStringCreateWithUTF8CString(
        "(() => { const L = globalThis.__diriLogs || []; globalThis.__diriLogs = []; return L.join('\\n').slice(0, 8000); })()"
    );
    JSValueRef exc = NULL;
    JSValueRef v = JSEvaluateScript(ctx, s, NULL, NULL, 1, &exc);
    JSStringRelease(s);
    if (exc || !v) return cua_js_strdup("", 0);
    return js_value_to_cstr(ctx, v);
}

static char *serialize_repl_value(JSContextRef ctx, JSValueRef val) {
    if (!val || JSValueIsUndefined(ctx, val)) {
        return cua_js_strdup("undefined", 9);
    }
    JSObjectRef global = JSContextGetGlobalObject(ctx);
    JSStringRef kFmt = JSStringCreateWithUTF8CString("__diriFormatVal");
    JSValueRef vFmt = JSObjectGetProperty(ctx, global, kFmt, NULL);
    JSStringRelease(kFmt);
    if (vFmt && JSValueIsObject(ctx, vFmt)) {
        JSObjectRef fn = JSValueToObject(ctx, vFmt, NULL);
        if (fn && JSObjectIsFunction(ctx, fn)) {
            JSValueRef args[1] = { val };
            JSValueRef exc = NULL;
            JSValueRef out = JSObjectCallAsFunction(ctx, fn, global, 1, args, &exc);
            if (!exc && out) {
                return js_value_to_cstr(ctx, out);
            }
        }
    }
    return js_value_to_cstr(ctx, val);
}

CuaJsEvalResult cua_js_eval(void *ptr, const char *code, int32_t timeout_ms) {
    CuaJsEvalResult res;
    memset(&res, 0, sizeof(res));
    if (!ptr || !code) {
        res.error = cua_js_strdup("invalid repl context", 20);
        return res;
    }
    CuaJsContext *c = (CuaJsContext *)ptr;
    if (!c->js_ctx) {
        res.error = cua_js_strdup("repl context destroyed", 22);
        return res;
    }

    CuaJsContext *prev = t_active_js;
    t_active_js = c;

    JSContextRef ctx = c->js_ctx;
    JSObjectRef global = JSContextGetGlobalObject(ctx);

    // Prepare code via prelude helper: keeps direct global evaluation for sync snippets
    // (preserving const/let/var natively) and wraps top-level await snippets into an async IIFE
    // that persists top-level bindings onto globalThis.
    char *prepared = NULL;
    {
        JSStringRef kPrep = JSStringCreateWithUTF8CString("__diriPrepareRepl");
        JSValueRef vPrep = JSObjectGetProperty(ctx, global, kPrep, NULL);
        JSStringRelease(kPrep);
        if (vPrep && JSValueIsObject(ctx, vPrep)) {
            JSObjectRef fn = JSValueToObject(ctx, vPrep, NULL);
            if (fn && JSObjectIsFunction(ctx, fn)) {
                JSStringRef jcode = JSStringCreateWithUTF8CString(code);
                JSValueRef arg = JSValueMakeString(ctx, jcode);
                JSStringRelease(jcode);
                JSValueRef exc = NULL;
                JSValueRef pout = JSObjectCallAsFunction(ctx, fn, global, 1, &arg, &exc);
                if (!exc && pout && JSValueIsString(ctx, pout)) {
                    prepared = js_value_to_cstr(ctx, pout);
                }
            }
        }
    }

    const char *eval_src = (prepared && prepared[0] != '\0') ? prepared : code;
    JSStringRef jsrc = JSStringCreateWithUTF8CString(eval_src);
    JSStringRef jurl = JSStringCreateWithUTF8CString("cua_repl.js");
    JSValueRef exc = NULL;
    JSValueRef val = JSEvaluateScript(ctx, jsrc, NULL, jurl, 1, &exc);
    JSStringRelease(jsrc);
    JSStringRelease(jurl);
    free(prepared);

    if (exc) {
        res.ok = false;
        res.logs = drain_repl_logs(ctx);
        res.error = js_format_exception(ctx, exc);
        t_active_js = prev;
        return res;
    }

    // If result is a Promise/thenable, settle it cleanly (microtasks + bounded CFRunLoop pump).
    bool is_thenable = false;
    if (val && JSValueIsObject(ctx, val)) {
        JSObjectRef vo = JSValueToObject(ctx, val, NULL);
        if (vo) {
            JSStringRef kThen = JSStringCreateWithUTF8CString("then");
            JSValueRef vThen = JSObjectGetProperty(ctx, vo, kThen, NULL);
            JSStringRelease(kThen);
            if (vThen && JSValueIsObject(ctx, vThen)) {
                JSObjectRef thenFn = JSValueToObject(ctx, vThen, NULL);
                if (thenFn && JSObjectIsFunction(ctx, thenFn)) {
                    is_thenable = true;
                }
            }
        }
    }

    if (is_thenable) {
        JSStringRef kSettle = JSStringCreateWithUTF8CString("__diriStartAwait");
        JSValueRef vSettle = JSObjectGetProperty(ctx, global, kSettle, NULL);
        JSStringRelease(kSettle);
        if (vSettle && JSValueIsObject(ctx, vSettle)) {
            JSObjectRef fn = JSValueToObject(ctx, vSettle, NULL);
            if (fn && JSObjectIsFunction(ctx, fn)) {
                JSValueRef a[1] = { val };
                JSObjectCallAsFunction(ctx, fn, global, 1, a, NULL);
            }
        }
        int32_t lim_ms = (timeout_ms > 0) ? timeout_ms : 30000;
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + ((double)lim_ms / 1000.0);
        JSStringRef kDone = JSStringCreateWithUTF8CString("__diriAwaitDone");
        bool done = false;
        while (true) {
            JSValueRef vd = JSObjectGetProperty(ctx, global, kDone, NULL);
            if (vd && JSValueToBoolean(ctx, vd)) {
                done = true;
                break;
            }
            if (CFAbsoluteTimeGetCurrent() >= deadline) break;
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, true);
        }
        JSStringRelease(kDone);
        if (!done) {
            res.ok = false;
            res.logs = drain_repl_logs(ctx);
            res.error = cua_js_strdup("REPL promise timed out", 22);
            t_active_js = prev;
            return res;
        }
        JSStringRef kOk = JSStringCreateWithUTF8CString("__diriAwaitOk");
        JSValueRef vOk = JSObjectGetProperty(ctx, global, kOk, NULL);
        JSStringRelease(kOk);
        bool ok = vOk && JSValueToBoolean(ctx, vOk);
        if (!ok) {
            JSStringRef kErr = JSStringCreateWithUTF8CString("__diriAwaitErr");
            JSValueRef vErr = JSObjectGetProperty(ctx, global, kErr, NULL);
            JSStringRelease(kErr);
            res.ok = false;
            res.logs = drain_repl_logs(ctx);
            res.error = js_format_exception(ctx, vErr);
            t_active_js = prev;
            return res;
        }
        JSStringRef kVal = JSStringCreateWithUTF8CString("__diriAwaitVal");
        val = JSObjectGetProperty(ctx, global, kVal, NULL);
        JSStringRelease(kVal);
    }

    res.ok = true;
    res.logs = drain_repl_logs(ctx);
    res.value_json = serialize_repl_value(ctx, val);
    t_active_js = prev;
    return res;
}

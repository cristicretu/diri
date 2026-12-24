// Dynamic SkyLight SPI, AX remote-token, off-Space window, HID quiet-gate,
// security-prompt guard, and event-driven focus-steal suppression for diri-cua.
//
// Every private symbol is loaded lazily via dlopen/dlsym so future macOS builds
// degrade cleanly to public APIs without crashing or failing to link.

#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <libproc.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <stdatomic.h>

#include "cua_shims.h"
#include <string.h>
#include <unistd.h>

// ── Private Symbol Function Pointer Table ────────────────────────────────────

typedef uint32_t CGSConnectionID;
typedef uint64_t CGSSpaceID;

typedef void (*fn_SLEventPostToPid)(pid_t pid, CGEventRef event);
typedef void (*fn_SLEventSetIntegerValueField)(CGEventRef event, uint32_t field, int64_t value);
typedef void (*fn_SLEventSetAuthenticationMessage)(CGEventRef event, id msg);
typedef void (*fn_CGEventSetWindowLocation)(CGEventRef event, double x, double y);
typedef CGSConnectionID (*fn_CGSMainConnectionID)(void);
typedef int32_t (*fn_SLSGetWindowOwner)(CGSConnectionID cid, uint32_t wid, CGSConnectionID *out_cid);
typedef int32_t (*fn_SLSGetConnectionPSN)(CGSConnectionID cid, ProcessSerialNumber *psn);
typedef int32_t (*fn_SLPSPostEventRecordTo)(const ProcessSerialNumber *psn, const uint8_t *bytes);
typedef int32_t (*fn_SLPSGetFrontProcess)(ProcessSerialNumber *psn);
typedef int32_t (*fn_SLPSStealKeyFocusReturningID)(CGSConnectionID cid, uint32_t flags, uint32_t *out_id);
typedef int32_t (*fn_SLPSReleaseKeyFocusWithID)(uint32_t token_id);
typedef CGSSpaceID (*fn_SLSGetActiveSpace)(CGSConnectionID cid);
typedef CFArrayRef (*fn_SLSCopyManagedDisplaySpaces)(CGSConnectionID cid);
typedef CFArrayRef (*fn_SLSCopySpacesForWindows)(CGSConnectionID cid, uint32_t mask, CFArrayRef wids);
typedef int32_t (*fn_SLSWindowIsOrderedIn)(CGSConnectionID cid, uint32_t wid, bool *out_ordered_in);
typedef int32_t (*fn_SLSOrderWindow)(CGSConnectionID cid, uint32_t wid, int32_t mode, uint32_t relative_to_wid);
typedef int32_t (*fn_SLSMoveWindow)(CGSConnectionID cid, uint32_t wid, const CGPoint *point);
typedef int32_t (*fn_SLSGetWindowBounds)(CGSConnectionID cid, uint32_t wid, CGRect *out_rect);
typedef CFTypeRef (*fn_SLSWindowQueryWindows)(CGSConnectionID cid, CFArrayRef wids, int32_t count);
typedef CFTypeRef (*fn_SLSWindowQueryResultCopyWindows)(CFTypeRef query);
typedef bool (*fn_SLSWindowIteratorAdvance)(CFTypeRef it);
typedef uint32_t (*fn_SLSWindowIteratorGetParentID)(CFTypeRef it);
typedef CFArrayRef (*fn_SLSHWCaptureWindowList)(CGSConnectionID cid, const uint32_t *wids, uint32_t count, uint32_t opts);

typedef AXError (*fn_AXUIElementGetWindow)(AXUIElementRef el, CGWindowID *out);
typedef CFDataRef (*fn_AXUIElementRemoteTokenCreate)(AXUIElementRef el);
typedef AXUIElementRef (*fn_AXUIElementCreateWithRemoteToken)(CFDataRef token);

typedef struct {
    fn_SLEventPostToPid                  post_to_pid;
    fn_SLEventSetIntegerValueField       set_int_field;
    fn_SLEventSetAuthenticationMessage   set_auth_msg;
    fn_CGEventSetWindowLocation          set_win_loc;
    fn_CGSMainConnectionID               main_cid;
    fn_SLSGetWindowOwner                 get_win_owner;
    fn_SLSGetConnectionPSN               get_conn_psn;
    fn_SLPSPostEventRecordTo             post_event_record;
    fn_SLPSGetFrontProcess               get_front_psn;
    fn_SLPSStealKeyFocusReturningID      steal_key_focus;
    fn_SLPSReleaseKeyFocusWithID         release_key_focus;
    fn_SLSGetActiveSpace                 get_active_space;
    fn_SLSCopyManagedDisplaySpaces       copy_managed_display_spaces;
    fn_SLSCopySpacesForWindows           copy_spaces_for_windows;
    fn_SLSWindowIsOrderedIn              window_is_ordered_in;
    fn_SLSOrderWindow                    order_window;
    fn_SLSMoveWindow                     move_window;
    fn_SLSGetWindowBounds                get_window_bounds;
    fn_SLSHWCaptureWindowList            hw_capture_window_list;
    fn_SLSWindowQueryWindows             query_windows;
    fn_SLSWindowQueryResultCopyWindows   query_copy_windows;
    fn_SLSWindowIteratorAdvance          iter_advance;
    fn_SLSWindowIteratorGetParentID      iter_parent_id;

    fn_AXUIElementGetWindow              ax_get_window;
    fn_AXUIElementRemoteTokenCreate      ax_remote_token_create;
    fn_AXUIElementCreateWithRemoteToken  ax_create_with_remote_token;

    Class                                auth_msg_class;
    SEL                                  auth_msg_sel;
    bool                                 auth_msg_supported;
    bool                                 loaded;
} CuaSkyLight;

static CuaSkyLight g_sl;
static dispatch_once_t g_sl_once;

static void cua_sl_init(void) {
    dispatch_once(&g_sl_once, ^{
        void *sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_GLOBAL);
        void *sym_src = sl ? sl : RTLD_DEFAULT;

        g_sl.post_to_pid            = (fn_SLEventPostToPid)dlsym(sym_src, "SLEventPostToPid");
        g_sl.set_int_field          = (fn_SLEventSetIntegerValueField)dlsym(sym_src, "SLEventSetIntegerValueField");
        g_sl.set_auth_msg           = (fn_SLEventSetAuthenticationMessage)dlsym(sym_src, "SLEventSetAuthenticationMessage");
        g_sl.set_win_loc            = (fn_CGEventSetWindowLocation)dlsym(sym_src, "CGEventSetWindowLocation");
        if (!g_sl.set_win_loc) {
            g_sl.set_win_loc        = (fn_CGEventSetWindowLocation)dlsym(RTLD_DEFAULT, "CGEventSetWindowLocation");
        }
        g_sl.main_cid               = (fn_CGSMainConnectionID)dlsym(sym_src, "CGSMainConnectionID");
        if (!g_sl.main_cid) {
            g_sl.main_cid           = (fn_CGSMainConnectionID)dlsym(sym_src, "SLSMainConnectionID");
        }
        g_sl.get_win_owner          = (fn_SLSGetWindowOwner)dlsym(sym_src, "SLSGetWindowOwner");
        g_sl.get_conn_psn           = (fn_SLSGetConnectionPSN)dlsym(sym_src, "SLSGetConnectionPSN");
        g_sl.post_event_record      = (fn_SLPSPostEventRecordTo)dlsym(sym_src, "SLPSPostEventRecordTo");
        g_sl.get_front_psn          = (fn_SLPSGetFrontProcess)dlsym(sym_src, "_SLPSGetFrontProcess");
        g_sl.steal_key_focus        = (fn_SLPSStealKeyFocusReturningID)dlsym(sym_src, "SLPSStealKeyFocusReturningID");
        g_sl.release_key_focus      = (fn_SLPSReleaseKeyFocusWithID)dlsym(sym_src, "SLPSReleaseKeyFocusWithID");
        g_sl.get_active_space            = (fn_SLSGetActiveSpace)dlsym(sym_src, "SLSGetActiveSpace");
        g_sl.copy_managed_display_spaces = (fn_SLSCopyManagedDisplaySpaces)dlsym(sym_src, "SLSCopyManagedDisplaySpaces");
        g_sl.copy_spaces_for_windows     = (fn_SLSCopySpacesForWindows)dlsym(sym_src, "SLSCopySpacesForWindows");
        g_sl.window_is_ordered_in        = (fn_SLSWindowIsOrderedIn)dlsym(sym_src, "SLSWindowIsOrderedIn");
        if (!g_sl.window_is_ordered_in) {
            g_sl.window_is_ordered_in    = (fn_SLSWindowIsOrderedIn)dlsym(sym_src, "CGSWindowIsOrderedIn");
        }
        g_sl.order_window                = (fn_SLSOrderWindow)dlsym(sym_src, "SLSOrderWindow");
        if (!g_sl.order_window) {
            g_sl.order_window            = (fn_SLSOrderWindow)dlsym(sym_src, "CGSOrderWindow");
        }
        g_sl.move_window                 = (fn_SLSMoveWindow)dlsym(sym_src, "SLSMoveWindow");
        if (!g_sl.move_window) {
            g_sl.move_window             = (fn_SLSMoveWindow)dlsym(sym_src, "CGSMoveWindow");
        }
        g_sl.get_window_bounds           = (fn_SLSGetWindowBounds)dlsym(sym_src, "SLSGetWindowBounds");
        if (!g_sl.get_window_bounds) {
            g_sl.get_window_bounds       = (fn_SLSGetWindowBounds)dlsym(sym_src, "CGSGetWindowBounds");
        }
        g_sl.hw_capture_window_list = (fn_SLSHWCaptureWindowList)dlsym(sym_src, "SLSHWCaptureWindowList");
        g_sl.query_windows          = (fn_SLSWindowQueryWindows)dlsym(sym_src, "SLSWindowQueryWindows");
        g_sl.query_copy_windows     = (fn_SLSWindowQueryResultCopyWindows)dlsym(sym_src, "SLSWindowQueryResultCopyWindows");
        g_sl.iter_advance           = (fn_SLSWindowIteratorAdvance)dlsym(sym_src, "SLSWindowIteratorAdvance");
        g_sl.iter_parent_id         = (fn_SLSWindowIteratorGetParentID)dlsym(sym_src, "SLSWindowIteratorGetParentID");

        g_sl.ax_get_window               = (fn_AXUIElementGetWindow)dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
        g_sl.ax_remote_token_create      = (fn_AXUIElementRemoteTokenCreate)dlsym(RTLD_DEFAULT, "_AXUIElementRemoteTokenCreate");
        g_sl.ax_create_with_remote_token = (fn_AXUIElementCreateWithRemoteToken)dlsym(RTLD_DEFAULT, "_AXUIElementCreateWithRemoteToken");

        // macOS 15+ Sequoia/Tahoe keyboard event authentication message.
        Class cls = NSClassFromString(@"SLSEventAuthenticationMessage");
        SEL sel = NSSelectorFromString(@"messageWithEventRecord:pid:version:");
        if (cls && g_sl.set_auth_msg && [cls respondsToSelector:sel]) {
            g_sl.auth_msg_class = cls;
            g_sl.auth_msg_sel = sel;
            g_sl.auth_msg_supported = true;
        }
        g_sl.loaded = (g_sl.post_to_pid != NULL);
    });
}

bool cua_hal_skylight_available(void) {
    cua_sl_init();
    return g_sl.loaded;
}

// ── Event Posting & Field Stamping ───────────────────────────────────────────

static void cua_sl_maybe_stamp_keyboard_auth(CGEventRef ev, pid_t pid) {
    if (!g_sl.auth_msg_supported || !ev || pid <= 0) return;
    // __CGEvent layout on arm64/x86_64: CFRuntimeBase (16 B) + u32 + pad + SLSEventRecord* (offset 24).
    const uint8_t *raw = (const uint8_t *)ev;
    static const size_t offsets[3] = {24, 32, 16};
    for (int i = 0; i < 3; i++) {
        void *rec = NULL;
        memcpy(&rec, raw + offsets[i], sizeof(void *));
        uintptr_t addr = (uintptr_t)rec;
        // Sanity-check heap pointer alignment & non-null range before passing to SkyLight.
        if (addr > 0x100000000ULL && (addr & 0x7ULL) == 0) {
            typedef id (*msg_fn)(id, SEL, void *, pid_t, uint32_t);
            id msg = ((msg_fn)objc_msgSend)((id)g_sl.auth_msg_class, g_sl.auth_msg_sel, rec, pid, 0);
            if (msg) {
                g_sl.set_auth_msg(ev, msg);
                return;
            }
        }
    }
}

void cua_sl_post_event_to_pid(int32_t pid, CGEventRef ev, bool keyboard_auth) {
    if (pid <= 0 || !ev) return;
    cua_sl_init();
    if (keyboard_auth) {
        cua_sl_maybe_stamp_keyboard_auth(ev, (pid_t)pid);
    }
    if (g_sl.post_to_pid) {
        g_sl.post_to_pid((pid_t)pid, ev);
    } else {
        CGEventPostToPid((pid_t)pid, ev);
    }
}

void cua_sl_set_int_field(CGEventRef ev, uint32_t field, int64_t val) {
    if (!ev) return;
    cua_sl_init();
    if (g_sl.set_int_field) {
        g_sl.set_int_field(ev, field, val);
    } else {
        CGEventSetIntegerValueField(ev, (CGEventField)field, val);
    }
}

void cua_sl_set_window_location(CGEventRef ev, double wx, double wy) {
    if (!ev) return;
    cua_sl_init();
    if (g_sl.set_win_loc) {
        g_sl.set_win_loc(ev, wx, wy);
    }
}

void cua_sl_stamp_mouse_fields(
    CGEventRef ev,
    int32_t pid,
    uint32_t wid,
    int64_t click_group,
    int64_t event_num,
    int64_t click_state,
    int64_t button_num,
    int64_t subtype,
    double wx,
    double wy
) {
    if (!ev) return;
    // Always overwrite flags so physically held Shift/Cmd/Ctrl never pollute agent clicks.
    CGEventSetFlags(ev, 0);
    cua_sl_set_int_field(ev, 0,  event_num);    // kCGMouseEventNumber
    cua_sl_set_int_field(ev, 1,  click_state);  // kCGMouseEventClickState
    cua_sl_set_int_field(ev, 3,  button_num);   // kCGMouseEventButtonNumber (0=L, 1=R, 2=M)
    cua_sl_set_int_field(ev, 7,  subtype);      // kCGMouseEventSubtype (3=touch/click, 0=drag)
    cua_sl_set_int_field(ev, 40, (int64_t)pid); // kCGEventTargetUnixProcessID
    if (wid != 0) {
        cua_sl_set_int_field(ev, 51, (int64_t)wid); // windowNumber
        cua_sl_set_int_field(ev, 91, (int64_t)wid); // kCGMouseEventWindowUnderMousePointer
        cua_sl_set_int_field(ev, 92, (int64_t)wid); // kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent
    }
    if (click_group != 0) {
        cua_sl_set_int_field(ev, 58, click_group);  // click group for Chromium/WS coalescing
    }
    cua_sl_set_window_location(ev, wx, wy);
}

// ── Background Window Key-Focus Priming (Without Raising or Stealing Focus) ──

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static bool cua_sl_resolve_psn(int32_t pid, uint32_t wid, ProcessSerialNumber *out_psn) {
    if (!out_psn || pid <= 0) return false;
    cua_sl_init();
    if (wid != 0 && g_sl.main_cid && g_sl.get_win_owner && g_sl.get_conn_psn) {
        CGSConnectionID cid = g_sl.main_cid();
        CGSConnectionID owner_cid = 0;
        if (cid != 0 && g_sl.get_win_owner(cid, wid, &owner_cid) == 0 && owner_cid != 0) {
            if (g_sl.get_conn_psn(owner_cid, out_psn) == 0) {
                return true;
            }
        }
    }
    return GetProcessForPID((pid_t)pid, out_psn) == noErr;
}
#pragma clang diagnostic pop

// Sends synthetic AppKit activation (0x0D / 0x8A=1) and optional make-key pair (0x01, 0x02)
// directly to `pid` for `wid`. Never defocuses the user's frontmost process and never raises `wid`.
bool cua_sl_prime_background_window(int32_t pid, uint32_t wid, bool make_key) {
    cua_sl_init();
    if (!g_sl.post_event_record || pid <= 0 || wid == 0) return false;
    ProcessSerialNumber psn;
    if (!cua_sl_resolve_psn(pid, wid, &psn)) return false;

    uint8_t act[248];
    memset(act, 0, sizeof(act));
    act[0x04] = 0xF8;
    act[0x08] = 0x0D; // NSEventTypeAppKitDefined
    memcpy(act + 0x3C, &wid, sizeof(wid));
    act[0x8A] = 0x01; // ApplicationActivated (targeted process only)
    int32_t r1 = g_sl.post_event_record(&psn, act);

    if (make_key && r1 == 0) {
        for (uint8_t kind = 1; kind <= 2; kind++) {
            uint8_t mk[248];
            memset(mk, 0, sizeof(mk));
            mk[0x04] = 0xF8;
            mk[0x08] = kind;
            memset(mk + 0x20, 0xFF, 16);
            mk[0x3A] = 0x10;
            memcpy(mk + 0x3C, &wid, sizeof(wid));
            (void)g_sl.post_event_record(&psn, mk);
        }
    }
    return r1 == 0;
}

// ── Space Queries & Off-Space Window Capture ─────────────────────────────────

bool cua_sl_is_window_off_space(uint32_t wid) {
    cua_sl_init();
    if (wid == 0 || !g_sl.main_cid || !g_sl.copy_spaces_for_windows) {
        return false;
    }
    CGSConnectionID cid = g_sl.main_cid();
    if (cid == 0) return false;

    @autoreleasepool {
        // Collect the active Space ID of EVERY connected display so multi-monitor setups
        // never misclassify a visible window on Monitor 2 as off-Space.
        uint64_t active_spaces[16];
        int active_n = 0;
        if (g_sl.copy_managed_display_spaces) {
            CFArrayRef displays = g_sl.copy_managed_display_spaces(cid);
            if (displays) {
                CFIndex dn = CFArrayGetCount(displays);
                for (CFIndex i = 0; i < dn && active_n < 16; i++) {
                    NSDictionary *disp = (__bridge NSDictionary *)CFArrayGetValueAtIndex(displays, i);
                    if (![disp isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *cur = disp[@"Current Space"];
                    if ([cur isKindOfClass:[NSDictionary class]]) {
                        uint64_t sid = [cur[@"ManagedSpaceID"] unsignedLongLongValue];
                        if (sid != 0) active_spaces[active_n++] = sid;
                    }
                }
                CFRelease(displays);
            }
        }
        if (active_n == 0 && g_sl.get_active_space) {
            CGSSpaceID a = g_sl.get_active_space(cid);
            if (a != 0) active_spaces[active_n++] = a;
        }
        if (active_n == 0) return false;

        NSArray *wids = @[@(wid)];
        CFArrayRef spaces = g_sl.copy_spaces_for_windows(cid, 0x7, (__bridge CFArrayRef)wids);
        if (!spaces) return false;
        CFIndex n = CFArrayGetCount(spaces);
        if (n == 0) {
            CFRelease(spaces);
            return false; // Hidden helper window (no Space), not an off-Space user window.
        }
        bool on_active = false;
        for (CFIndex i = 0; i < n && !on_active; i++) {
            uint64_t sid = [(__bridge NSNumber *)CFArrayGetValueAtIndex(spaces, i) unsignedLongLongValue];
            for (int k = 0; k < active_n; k++) {
                if (sid == active_spaces[k]) {
                    on_active = true;
                    break;
                }
            }
        }
        CFRelease(spaces);
        return !on_active;
    }
}

// Returns true when WindowServer reports `wid` as ordered-in (or when the SPI
// is unavailable so future macOS releases degrade safely without hiding windows).
bool cua_sl_window_is_ordered_in(uint32_t wid) {
    cua_sl_init();
    if (wid == 0 || !g_sl.main_cid || !g_sl.window_is_ordered_in) {
        return true;
    }
    CGSConnectionID cid = g_sl.main_cid();
    if (cid == 0) return true;
    bool ordered = true;
    if (g_sl.window_is_ordered_in(cid, wid, &ordered) != 0) {
        return true;
    }
    return ordered;
}

CGImageRef cua_sl_capture_window_hw(uint32_t wid) {
    cua_sl_init();
    if (wid == 0 || !g_sl.main_cid || !g_sl.hw_capture_window_list) return NULL;
    CGSConnectionID cid = g_sl.main_cid();
    if (cid == 0) return NULL;
    // (1 << 11) = IGNORE_GLOBAL_CLIP_SHAPE | (1 << 8) = BEST_RESOLUTION
    uint32_t opts = (1u << 11) | (1u << 8);
    CFArrayRef arr = g_sl.hw_capture_window_list(cid, &wid, 1, opts);
    if (!arr) return NULL;
    CGImageRef out = NULL;
    if (CFArrayGetCount(arr) > 0) {
        CGImageRef img = (CGImageRef)CFArrayGetValueAtIndex(arr, 0);
        if (img && CGImageGetWidth(img) > 0 && CGImageGetHeight(img) > 0) {
            out = CGImageRetain(img);
        }
    }
    CFRelease(arr);
    return out;
}

// The window `wid` is attached to (a sheet's or popover's document window), or 0.
uint32_t cua_sl_window_parent(uint32_t wid) {
    cua_sl_init();
    if (wid == 0 || !g_sl.main_cid || !g_sl.query_windows || !g_sl.query_copy_windows || !g_sl.iter_advance || !g_sl.iter_parent_id) return 0;
    uint32_t parent = 0;
    @autoreleasepool {
        CFTypeRef q = g_sl.query_windows(g_sl.main_cid(), (__bridge CFArrayRef)@[@(wid)], 1);
        CFTypeRef it = q ? g_sl.query_copy_windows(q) : NULL;
        if (it && g_sl.iter_advance(it)) parent = g_sl.iter_parent_id(it);
        if (it) CFRelease(it);
        if (q) CFRelease(q);
    }
    return parent;
}

// False once a window is closed, hidden or minimized; true on any Space. Unknown counts as shown.
bool cua_sl_window_shown(uint32_t wid) {
    cua_sl_init();
    if (!g_sl.main_cid || !g_sl.window_is_ordered_in) return true;
    bool in = false;
    return g_sl.window_is_ordered_in(g_sl.main_cid(), wid, &in) == 0 && in;
}

// Places `wid` directly above `relative_to_wid` (kCGSOrderAbove = 1) at the same WindowServer
// level without activating either process or promoting into the floating band.
bool cua_sl_order_window_above(uint32_t wid, uint32_t relative_to_wid) {
    cua_sl_init();
    if (wid == 0 || relative_to_wid == 0 || !g_sl.main_cid || !g_sl.order_window) return false;
    CGSConnectionID cid = g_sl.main_cid();
    if (cid == 0) return false;
    return g_sl.order_window(cid, wid, 1 /* kCGSOrderAbove */, relative_to_wid) == 0;
}

// Moves `wid` to `point` in CG global display coordinates without activating its app.
bool cua_sl_move_window(uint32_t wid, CGPoint point) {
    cua_sl_init();
    if (wid == 0 || !g_sl.main_cid || !g_sl.move_window) return false;
    CGSConnectionID cid = g_sl.main_cid();
    if (cid == 0) return false;
    return g_sl.move_window(cid, wid, &point) == 0;
}

// Fast (~2-5 us, zero-allocation) WindowServer bounds query in CG screen points (top-left origin).
// Returns false if the SPI is unavailable or `wid` no longer exists.
bool cua_sl_get_window_bounds(uint32_t wid, CGRect *out_rect) {
    cua_sl_init();
    if (wid == 0 || !out_rect || !g_sl.main_cid || !g_sl.get_window_bounds) return false;
    CGSConnectionID cid = g_sl.main_cid();
    if (cid == 0) return false;
    CGRect r = CGRectZero;
    if (g_sl.get_window_bounds(cid, wid, &r) != 0) return false;
    if (r.size.width < 8.0 || r.size.height < 8.0) return false;
    *out_rect = r;
    return true;
}

// ── AX Remote Token Helpers & Off-Space AX Window Recovery ───────────────────

bool cua_sl_ax_get_window(AXUIElementRef el, CGWindowID *out_wid) {
    cua_sl_init();
    if (!el || !out_wid || !g_sl.ax_get_window) return false;
    return g_sl.ax_get_window(el, out_wid) == kAXErrorSuccess;
}

CFDataRef cua_sl_ax_create_remote_token(AXUIElementRef el) {
    cua_sl_init();
    if (!el || !g_sl.ax_remote_token_create) return NULL;
    return g_sl.ax_remote_token_create(el);
}

AXUIElementRef cua_sl_ax_from_remote_token(CFDataRef token) {
    cua_sl_init();
    if (!token || !g_sl.ax_create_with_remote_token) return NULL;
    return g_sl.ax_create_with_remote_token(token);
}

// Tiny O(1) cache of discovered off-Space 'coco' AXWindow element IDs so repeated
// observes/actions on another macOS Desktop skip the 0..1023 scan completely.
typedef struct {
    int32_t  pid;
    uint32_t wid;
    uint64_t elem_id;
} CuaCocoCacheEntry;

static pthread_mutex_t   g_coco_mu = PTHREAD_MUTEX_INITIALIZER;
static CuaCocoCacheEntry g_coco_cache[64];
static uint32_t          g_coco_cursor = 0;

static AXUIElementRef coco_try_elem_id(int32_t pid, uint32_t target_wid, uint64_t elem_id) {
    uint8_t raw[20];
    int32_t zero = 0;
    int32_t coco = 0x636f636f; // 'coco'
    memcpy(raw + 0, &pid, 4);
    memcpy(raw + 4, &zero, 4);
    memcpy(raw + 8, &coco, 4);
    memcpy(raw + 12, &elem_id, 8);
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, raw, sizeof(raw));
    if (!data) return NULL;
    AXUIElementRef el = g_sl.ax_create_with_remote_token(data);
    CFRelease(data);
    if (!el) return NULL;

    AXUIElementSetMessagingTimeout(el, 0.04f);
    CGWindowID wid = 0;
    if (g_sl.ax_get_window(el, &wid) == kAXErrorSuccess && wid == target_wid) {
        CFTypeRef role = NULL;
        bool is_win = false;
        if (AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &role) == kAXErrorSuccess && role) {
            if (CFGetTypeID(role) == CFStringGetTypeID() && CFEqual(role, kAXWindowRole)) {
                is_win = true;
            }
            CFRelease(role);
        }
        if (is_win) {
            AXUIElementSetMessagingTimeout(el, 0.0f);
            return el; // +1 retained
        }
    }
    CFRelease(el);
    return NULL;
}

// Synthesizes 20-byte 'coco' AX remote tokens to recover an off-Space AXWindow
// without switching macOS Spaces (stolen from agent-desktop & cua-driver).
AXUIElementRef cua_sl_find_off_space_ax_window(int32_t pid, uint32_t target_wid) {
    cua_sl_init();
    if (pid <= 0 || target_wid == 0 || !g_sl.ax_create_with_remote_token || !g_sl.ax_get_window) {
        return NULL;
    }

    // Fast O(1) cache probe first.
    uint64_t cached_id = UINT64_MAX;
    pthread_mutex_lock(&g_coco_mu);
    for (int i = 0; i < 64; i++) {
        if (g_coco_cache[i].pid == pid && g_coco_cache[i].wid == target_wid) {
            cached_id = g_coco_cache[i].elem_id;
            break;
        }
    }
    pthread_mutex_unlock(&g_coco_mu);
    if (cached_id != UINT64_MAX) {
        AXUIElementRef hit = coco_try_elem_id(pid, target_wid, cached_id);
        if (hit) return hit;
    }

    double deadline = CACurrentMediaTime() + 0.25;
    for (uint64_t elem_id = 0; elem_id < 1024; elem_id++) {
        if ((elem_id & 31) == 0 && CACurrentMediaTime() > deadline) break;
        AXUIElementRef hit = coco_try_elem_id(pid, target_wid, elem_id);
        if (hit) {
            pthread_mutex_lock(&g_coco_mu);
            uint32_t slot = g_coco_cursor++ % 64;
            g_coco_cache[slot] = (CuaCocoCacheEntry){ pid, target_wid, elem_id };
            pthread_mutex_unlock(&g_coco_mu);
            return hit;
        }
    }
    return NULL;
}

// ── Process Fingerprinting, Toolkit Detection & 64-Entry PID Metadata Cache ─

uint64_t cua_sl_proc_start_token(int32_t pid) {
    if (pid <= 0) return 0;
    struct proc_bsdinfo info;
    int n = proc_pidinfo((int)pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info));
    if (n != (int)sizeof(info)) return 0;
    return ((uint64_t)info.pbi_start_tvsec << 20) ^ (uint64_t)info.pbi_start_tvusec;
}

static bool bid_is_chromium_family(const char *bid) {
    if (!bid || !bid[0]) return false;
    return strcasestr(bid, "chrom") || strcasestr(bid, "electron") ||
           strcasestr(bid, "brave") || strcasestr(bid, "helium") ||
           strcasestr(bid, "vivaldi") || strcasestr(bid, "edgemac") ||
           strcasestr(bid, "opera") ||
           strcasestr(bid, "arc") || strcasestr(bid, "dia") ||
           strcasestr(bid, "vscode") || strcasestr(bid, "cursor") ||
           strcasestr(bid, "slack") || strcasestr(bid, "discord") ||
           strcasestr(bid, "notion") || strcasestr(bid, "figma") ||
           strcasestr(bid, "linear") || strcasestr(bid, "obsidian") ||
           strcasestr(bid, "spotify") || strcasestr(bid, "anki");
}

static bool bid_needs_key_prime(const char *bid) {
    if (!bid || !bid[0]) return false;
    return strcasestr(bid, "com.apple.Safari") != NULL ||
           strcasestr(bid, "org.mozilla.") != NULL ||
           strcasestr(bid, "app.zen-browser.") != NULL ||
           strcasestr(bid, "org.waterfox.") != NULL ||
           strcasestr(bid, "org.zotero.") != NULL ||
           strcasestr(bid, "com.apple.iWork.") != NULL ||
           strcasestr(bid, "dev.zed.") != NULL ||
           strcasestr(bid, "com.mitchellh.ghostty") != NULL ||
           strcasestr(bid, "org.alacritty") != NULL ||
           strcasestr(bid, "net.kovidgoyal.kitty") != NULL ||
           strcasestr(bid, "com.github.wez.wezterm") != NULL ||
           strcasestr(bid, "com.apple.ScreenContinuity") != NULL;
}

static bool bid_needs_physical_keys(const char *bid) {
    if (!bid || !bid[0]) return false;
    return strcasestr(bid, "com.apple.calculator") != NULL ||
           strcasestr(bid, "dev.zed.") != NULL ||
           strcasestr(bid, "com.mitchellh.ghostty") != NULL ||
           strcasestr(bid, "org.alacritty") != NULL ||
           strcasestr(bid, "net.kovidgoyal.kitty") != NULL ||
           strcasestr(bid, "com.github.wez.wezterm") != NULL;
}

static bool cua_is_security_prompt_identity(const char *bid, const char *pname, bool include_notifications) {
    if (bid && bid[0]) {
        if (strcasecmp(bid, "com.apple.SecurityAgent") == 0 ||
            strcasecmp(bid, "com.apple.tcc.authorizationpromptservice") == 0 ||
            strcasecmp(bid, "com.apple.coreservices.uiagent") == 0 ||
            strcasecmp(bid, "com.apple.LocalAuthentication.UIAgent") == 0 ||
            strcasecmp(bid, "com.apple.CoreAuthUI") == 0 ||
            strcasecmp(bid, "com.apple.accessibility.universalaccessauthwarn") == 0 ||
            strcasecmp(bid, "com.apple.loginwindow") == 0 ||
            (include_notifications && strcasecmp(bid, "com.apple.UserNotificationCenter") == 0)) {
            return true;
        }
    }
    if (pname && pname[0]) {
        if (strcasecmp(pname, "securityagent") == 0 ||
            strcasecmp(pname, "authorizationpromptservice") == 0 ||
            strcasecmp(pname, "coreservicesuiagent") == 0 ||
            strcasecmp(pname, "coreautha") == 0 ||
            strcasecmp(pname, "coreauthui") == 0 ||
            strcasecmp(pname, "universalaccessauthwarn") == 0 ||
            strcasecmp(pname, "loginwindow") == 0 ||
            (include_notifications && strcasecmp(pname, "usernotificationcenter") == 0)) {
            return true;
        }
    }
    return false;
}

static bool bid_is_gecko(const char *bid) {
    if (!bid || !bid[0]) return false;
    return strncasecmp(bid, "org.mozilla.", 12) == 0 ||
           strncasecmp(bid, "app.zen-browser.", 16) == 0 ||
           strncasecmp(bid, "org.waterfox.", 13) == 0 ||
           strncasecmp(bid, "org.zotero.", 11) == 0;
}

static bool bid_is_iwork_or_excel(const char *bid) {
    if (!bid || !bid[0]) return false;
    return strncasecmp(bid, "com.apple.iWork.", 16) == 0 ||
           strcasecmp(bid, "com.microsoft.Excel") == 0;
}

static bool bid_is_web_host(const char *bid, bool is_chromium, bool is_gecko) {
    if (is_chromium || is_gecko) return true;
    if (!bid || !bid[0]) return false;
    return strcasestr(bid, "com.apple.Safari") != NULL ||
           strcasestr(bid, "com.apple.WebKit") != NULL ||
           strcasestr(bid, "com.apple.mail") != NULL ||
           strcasestr(bid, "com.apple.Notes") != NULL ||
           strcasestr(bid, "com.apple.helpviewer") != NULL ||
           strcasestr(bid, "com.apple.news") != NULL ||
           strcasestr(bid, "com.apple.iBooksX") != NULL ||
           strcasestr(bid, "com.apple.AppStore") != NULL ||
           strcasestr(bid, "com.apple.Music") != NULL ||
           strcasestr(bid, "com.apple.podcasts") != NULL ||
           strcasestr(bid, "com.apple.TV") != NULL ||
           strcasestr(bid, "com.microsoft.Outlook") != NULL ||
           strcasestr(bid, "com.kagi.kagimacOS") != NULL ||
           strcasestr(bid, "webview") != NULL ||
           strcasestr(bid, "browser") != NULL;
}

static bool pid_bundle_has_embedded_chromium(int32_t pid) {
    if (pid <= 0) return false;
    char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath((int)pid, pathbuf, sizeof(pathbuf)) <= 0) return false;
    char *contents = strstr(pathbuf, "/Contents/MacOS/");
    if (!contents) return false;
    size_t prefix_len = (size_t)(contents - pathbuf);
    if (prefix_len + 96 >= sizeof(pathbuf)) return false;

    char probe[PROC_PIDPATHINFO_MAXSIZE + 128];
    snprintf(probe, sizeof(probe), "%.*s/Contents/Frameworks/Electron Framework.framework", (int)prefix_len, pathbuf);
    if (access(probe, F_OK) == 0) return true;
    snprintf(probe, sizeof(probe), "%.*s/Contents/Frameworks/Chromium Embedded Framework.framework", (int)prefix_len, pathbuf);
    if (access(probe, F_OK) == 0) return true;
    snprintf(probe, sizeof(probe), "%.*s/Contents/Frameworks/QtWebEngineCore.framework", (int)prefix_len, pathbuf);
    if (access(probe, F_OK) == 0) return true;
    return false;
}

#define CUA_PID_META_CAP 64

typedef struct {
    int32_t  pid;
    uint64_t proc_start;
    bool     is_chromium;
    bool     needs_key_prime;
    bool     needs_physical_keys;
    bool     is_security_prompt;
    bool     is_iphone_mirror;
    bool     is_web_host;
    bool     is_iwork_or_excel;
    bool     is_gecko;
    bool     is_finder;
    char     bundle_id[128];
} CuaPidMetaEntry;

static pthread_mutex_t g_pid_meta_mu = PTHREAD_MUTEX_INITIALIZER;
static CuaPidMetaEntry g_pid_meta[CUA_PID_META_CAP];
static uint32_t        g_pid_meta_cursor = 0;

static bool cua_sl_pid_meta_get(int32_t pid, uint64_t known_start, const char *hint_bundle_id, CuaPidMetaEntry *out) {
    if (!out || pid <= 0) return false;
    uint64_t pstart = (known_start != 0) ? known_start : cua_sl_proc_start_token(pid);

    pthread_mutex_lock(&g_pid_meta_mu);
    for (uint32_t i = 0; i < CUA_PID_META_CAP; i++) {
        if (g_pid_meta[i].pid == pid && g_pid_meta[i].proc_start == pstart && pstart != 0) {
            *out = g_pid_meta[i];
            pthread_mutex_unlock(&g_pid_meta_mu);
            return true;
        }
    }
    pthread_mutex_unlock(&g_pid_meta_mu);

    CuaPidMetaEntry e;
    memset(&e, 0, sizeof(e));
    e.pid = pid;
    e.proc_start = pstart;

    char owner_buf[128] = {0};
    if (hint_bundle_id && hint_bundle_id[0]) {
        strlcpy(e.bundle_id, hint_bundle_id, sizeof(e.bundle_id));
    } else {
        @autoreleasepool {
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            if (app) {
                NSString *bid = app.bundleIdentifier;
                if (bid && bid.length > 0) {
                    strlcpy(e.bundle_id, bid.UTF8String, sizeof(e.bundle_id));
                }
                NSString *nm = app.localizedName;
                if (nm && nm.length > 0) {
                    strlcpy(owner_buf, nm.UTF8String, sizeof(owner_buf));
                }
            }
        }
    }

    // Prompts running as root / _securityagent have no NSRunningApplication bundleId;
    // always check proc_name(pid) as a backstop.
    char pbuf[128] = {0};
    proc_name((int)pid, pbuf, (uint32_t)sizeof(pbuf));

    e.is_chromium         = bid_is_chromium_family(e.bundle_id) || pid_bundle_has_embedded_chromium(pid);
    e.is_gecko            = bid_is_gecko(e.bundle_id);
    e.is_iwork_or_excel   = bid_is_iwork_or_excel(e.bundle_id);
    e.is_web_host         = bid_is_web_host(e.bundle_id, e.is_chromium, e.is_gecko);
    e.needs_key_prime     = bid_needs_key_prime(e.bundle_id);
    e.needs_physical_keys = bid_needs_physical_keys(e.bundle_id);
    e.is_security_prompt  = cua_is_security_prompt_identity(e.bundle_id, pbuf, true);
    e.is_iphone_mirror    = (strcmp(e.bundle_id, "com.apple.ScreenContinuity") == 0) ||
                            (strcmp(e.bundle_id, "com.apple.dt.Devices") == 0) ||
                            (strcmp(owner_buf, "iPhone Mirroring") == 0) ||
                            (strcmp(owner_buf, "Device Hub") == 0);
    e.is_finder           = (strcasecmp(e.bundle_id, "com.apple.finder") == 0);

    if (pstart != 0) {
        pthread_mutex_lock(&g_pid_meta_mu);
        uint32_t slot = g_pid_meta_cursor++ % CUA_PID_META_CAP;
        g_pid_meta[slot] = e;
        pthread_mutex_unlock(&g_pid_meta_mu);
    }
    *out = e;
    return true;
}

bool cua_sl_get_pid_meta(
    int32_t pid,
    uint64_t proc_start,
    const char *hint_bundle_id,
    char *bundle_out,
    size_t bundle_cap,
    bool *out_chromium,
    bool *out_web_host,
    bool *out_iwork_or_excel,
    bool *out_gecko,
    bool *out_iphone_mirror,
    bool *out_finder
) {
    if (bundle_out && bundle_cap > 0) bundle_out[0] = '\0';
    CuaPidMetaEntry e;
    if (!cua_sl_pid_meta_get(pid, proc_start, hint_bundle_id, &e)) return false;
    if (bundle_out && bundle_cap > 0) strlcpy(bundle_out, e.bundle_id, bundle_cap);
    if (out_chromium)       *out_chromium       = e.is_chromium;
    if (out_web_host)       *out_web_host       = e.is_web_host;
    if (out_iwork_or_excel) *out_iwork_or_excel = e.is_iwork_or_excel;
    if (out_gecko)          *out_gecko          = e.is_gecko;
    if (out_iphone_mirror)  *out_iphone_mirror  = e.is_iphone_mirror;
    if (out_finder)         *out_finder         = e.is_finder;
    return true;
}

bool cua_sl_pid_is_chromium_family(int32_t pid, const char *bundle_id) {
    if (pid > 0) {
        CuaPidMetaEntry e;
        if (cua_sl_pid_meta_get(pid, 0, bundle_id, &e)) return e.is_chromium;
    }
    return bid_is_chromium_family(bundle_id);
}

// Apps with custom WebKit/Gecko/Metal/GPUI/iWork input loops that ignore PID-posted
// background mouse/keyboard events unless their NSWindow receives synthetic background
// ApplicationActivated + make-key records (never steals frontmost focus).
bool cua_sl_pid_needs_key_prime(int32_t pid, const char *bundle_id) {
    if (pid > 0) {
        CuaPidMetaEntry e;
        if (cua_sl_pid_meta_get(pid, 0, bundle_id, &e)) return e.needs_key_prime;
    }
    return bid_needs_key_prime(bundle_id);
}

// Apps whose keyDown/Metal input handlers inspect virtual keycodes (or read only
// event.characters[0]) and drop batched keycode=0 Unicode CGEvent chunks.
bool cua_sl_pid_needs_physical_keys(int32_t pid, const char *bundle_id) {
    if (pid > 0) {
        CuaPidMetaEntry e;
        if (cua_sl_pid_meta_get(pid, 0, bundle_id, &e)) return e.needs_physical_keys;
    }
    return bid_needs_physical_keys(bundle_id);
}

bool cua_sl_pid_is_iphone_mirror(int32_t pid) {
    if (pid <= 0) return false;
    CuaPidMetaEntry e;
    return cua_sl_pid_meta_get(pid, 0, NULL, &e) && e.is_iphone_mirror;
}

bool cua_sl_pid_is_finder(int32_t pid) {
    if (pid <= 0) return false;
    CuaPidMetaEntry e;
    return cua_sl_pid_meta_get(pid, 0, NULL, &e) && e.is_finder;
}

void cua_sl_pid_copy_bundle_id(int32_t pid, char *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = '\0';
    if (pid <= 0) return;
    CuaPidMetaEntry e;
    if (cua_sl_pid_meta_get(pid, 0, NULL, &e)) {
        strlcpy(out, e.bundle_id, cap);
    }
}

bool cua_hal_is_security_prompt_pid(int32_t pid) {
    if (pid <= 0) return false;
    CuaPidMetaEntry e;
    return cua_sl_pid_meta_get(pid, 0, NULL, &e) && e.is_security_prompt;
}

bool cua_hal_pid_protects_typing(int32_t pid) {
    if (pid <= 0) return false;
    if (!IsSecureEventInputEnabled()) return false;
    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    if (!session) return false;
    bool protected_for_pid = false;
    CFTypeRef owner_ref = CFDictionaryGetValue(session, CFSTR("kCGSSessionSecureInputPID"));
    if (owner_ref && CFGetTypeID(owner_ref) == CFNumberGetTypeID()) {
        int32_t owner_pid = 0;
        if (CFNumberGetValue((CFNumberRef)owner_ref, kCFNumberSInt32Type, &owner_pid)) {
            protected_for_pid = (owner_pid == pid);
        }
    }
    CFRelease(session);
    return protected_for_pid;
}

bool cua_hal_security_prompt_showing(void) {
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
        if (!list) return false;
        bool showing = false;
        CFIndex n = CFArrayGetCount(list);
        for (CFIndex i = 0; i < n; i++) {
            NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
            CGRect bounds = CGRectZero;
            NSDictionary *bdict = info[(id)kCGWindowBounds];
            if (!bdict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bdict, &bounds)) continue;
            double alpha = info[(id)kCGWindowAlpha] ? [info[(id)kCGWindowAlpha] doubleValue] : 1.0;
            if (bounds.size.width < 100.0 || bounds.size.height < 60.0 || alpha <= 0.0) continue;

            int32_t pid = [info[(id)kCGWindowOwnerPID] intValue];
            NSRunningApplication *app = pid > 0 ? [NSRunningApplication runningApplicationWithProcessIdentifier:pid] : nil;
            const char *bid = app.bundleIdentifier ? app.bundleIdentifier.UTF8String : NULL;
            NSString *owner = info[(id)kCGWindowOwnerName];
            const char *oname = owner ? owner.UTF8String : NULL;
            // Exclude UserNotificationCenter banners here so normal notifications never false-positive.
            if (cua_is_security_prompt_identity(bid, oname, false)) {
                showing = true;
                break;
            }
        }
        CFRelease(list);
        return showing;
    }
}

// ── Screen-Lock Session Detection & On-Screen Same-PID Sibling Inspection ───

bool cua_hal_is_screen_locked(void) {
    @autoreleasepool {
        CFDictionaryRef dict = CGSessionCopyCurrentDictionary();
        if (!dict) return false;
        bool locked = false;
        NSDictionary *ns = (__bridge NSDictionary *)dict;
        id val = ns[@"CGSSessionScreenIsLocked"];
        if (val && [val respondsToSelector:@selector(boolValue)]) {
            locked = [val boolValue];
        }
        CFRelease(dict);
        return locked;
    }
}

// Inspects WindowServer's on-screen window list across EVERY layer and size for `pid`
// (excluding only desktop wallpaper/icon elements) so floating palettes, sheets, Find
// bars, popovers, and tiny panels owned by the same PID are never missed while locked.
// Sets `*out_target_onscreen` true iff `target_window_id` is present for `pid`, and
// returns the count of OTHER on-screen windows for `pid` (or -1 if the query fails).
int32_t cua_hal_locked_on_screen_siblings(int32_t pid, uint32_t target_window_id, bool *out_target_onscreen) {
    if (out_target_onscreen) *out_target_onscreen = false;
    if (pid <= 0 || target_window_id == 0) return -1;
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (!list) return -1;
        bool target_seen = false;
        int32_t siblings = 0;
        CFIndex n = CFArrayGetCount(list);
        for (CFIndex i = 0; i < n; i++) {
            NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
            int32_t owner_pid = [info[(id)kCGWindowOwnerPID] intValue];
            if (owner_pid != pid) continue;
            uint32_t wid = [info[(id)kCGWindowNumber] unsignedIntValue];
            if (wid == 0) continue;
            if (wid == target_window_id) {
                target_seen = true;
            } else {
                siblings++;
            }
        }
        CFRelease(list);
        if (out_target_onscreen) *out_target_onscreen = target_seen;
        return siblings;
    }
}

// ── HID Typing-Quiet Gate (Zero Permissions Needed; Ignores PID-Posted Input) ─

double cua_hal_hid_typing_idle_sec(void) {
    CFTimeInterval k = CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGEventKeyDown);
    CFTimeInterval f = CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGEventFlagsChanged);
    double idle = (k < f) ? (double)k : (double)f;
    return idle < 0.0 ? 999.0 : idle;
}

bool cua_hal_wait_hid_typing_quiet(int32_t quiet_ms, int32_t max_wait_ms) {
    if (quiet_ms <= 0) return true;
    if (getenv("DIRI_CUA_NO_HID_QUIET")) return true;
    double need = (double)quiet_ms / 1000.0;
    double cap = (double)(max_wait_ms > 0 ? max_wait_ms : 4000) / 1000.0;
    double t0 = CACurrentMediaTime();
    while (true) {
        double idle = cua_hal_hid_typing_idle_sec();
        if (idle >= need) return true;
        double elapsed = CACurrentMediaTime() - t0;
        if (elapsed >= cap) return false;
        double rem = fmin(need - idle, cap - elapsed);
        useconds_t sleep_us = (useconds_t)fmax(10000.0, fmin(rem * 1000000.0, 50000.0));
        usleep(sleep_us);
    }
}

// ── Event-Driven Reactive Focus-Steal Guard (Background NSOperationQueue) ───

#define CUA_FOCUS_WATCH_SLOTS 16

typedef struct {
    uint64_t id;
    int32_t  prior_pid;
    int32_t  target_pid;
    double   deadline;
    double   begun;
    bool     active;
    bool     person; // the person went to the target themselves: leave it in front
    bool     taken;
    bool     restored;
} CuaFocusWatch;

static pthread_mutex_t   g_fw_mu = PTHREAD_MUTEX_INITIALIZER;
static CuaFocusWatch     g_fw_slots[CUA_FOCUS_WATCH_SLOTS];
static uint64_t          g_fw_next_id = 1;
static dispatch_once_t   g_fw_obs_once;
static NSOperationQueue *g_fw_queue = nil;
static id                g_fw_observer = nil;

// Whether the person brought the target to the front themselves. Typing alone is not a switch: an
// app that takes the front while someone types is the case the guard exists for.
bool cua_focus_switch_is_person(double since_begin, double mouse_idle, int32_t click_pid, int32_t prior_pid,
                                double modifier_idle, bool launch_key_down) {
    // A click in the app they were already in does not switch apps, nor does one from before the action.
    if (mouse_idle < 0.35 && mouse_idle < since_begin + 0.12 && click_pid != prior_pid) return true;
    if (modifier_idle < 0.35) return true; // letting go of Cmd-Tab
    return launch_key_down;                // Return in Spotlight or another launcher
}

// Owner of the topmost ordinary window under the pointer, 0 when there is none.
static int32_t cua_fw_pid_under_pointer(void) {
    CGEventRef ev = CGEventCreate(NULL);
    if (!ev) return 0;
    CGPoint at = CGEventGetLocation(ev);
    CFRelease(ev);
    NSArray *wins = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    int32_t me = (int32_t)getpid();
    for (NSDictionary *w in wins) {
        int32_t pid = [w[(id)kCGWindowOwnerPID] intValue];
        CGRect r = CGRectZero;
        NSDictionary *b = w[(id)kCGWindowBounds];
        if (pid == me || [w[(id)kCGWindowAlpha] doubleValue] <= 0.01 || !b) continue;
        if (CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)b, &r) && CGRectContainsPoint(r, at)) return pid;
    }
    return 0;
}

static bool cua_fw_person_switched(double begun, int32_t prior_pid) {
    CGEventSourceStateID hid = kCGEventSourceStateHIDSystemState;
    double l = CGEventSourceSecondsSinceLastEventType(hid, kCGEventLeftMouseDown);
    double r = CGEventSourceSecondsSinceLastEventType(hid, kCGEventRightMouseDown);
    double mouse = l < r ? l : r;
    double mods = CGEventSourceSecondsSinceLastEventType(hid, kCGEventFlagsChanged);
    bool launch = CGEventSourceKeyState(hid, 0x24) || CGEventSourceKeyState(hid, 0x4C); // Return, keypad Enter
    int32_t under = mouse < 0.35 ? cua_fw_pid_under_pointer() : 0;
    return cua_focus_switch_is_person(CACurrentMediaTime() - begun, mouse, under, prior_pid, mods, launch);
}

// Puts the person's app back for every live watch whose target is `front_pid`.
static void cua_fw_restore(int32_t front_pid) {
    if (front_pid <= 0) return;
    int32_t prior = 0;
    double begun = 0, now = CACurrentMediaTime();
    pthread_mutex_lock(&g_fw_mu);
    for (int i = 0; i < CUA_FOCUS_WATCH_SLOTS; i++) {
        CuaFocusWatch *w = &g_fw_slots[i];
        if (!w->active) continue;
        if (now > w->deadline) {
            w->active = false;
            continue;
        }
        if (w->person || w->target_pid != front_pid || w->prior_pid == front_pid) continue;
        prior = w->prior_pid;
        begun = w->begun;
    }
    pthread_mutex_unlock(&g_fw_mu);
    if (prior <= 0) return;

    bool person = cua_fw_person_switched(begun, prior);
    bool ok = !person && cua_hal_activate_pid(prior);
    pthread_mutex_lock(&g_fw_mu);
    for (int i = 0; i < CUA_FOCUS_WATCH_SLOTS; i++) {
        CuaFocusWatch *w = &g_fw_slots[i];
        if (!w->active || w->target_pid != front_pid) continue;
        if (person) {
            w->person = true;
        } else if (w->prior_pid == prior) {
            w->taken = true;
            w->restored = ok;
        }
    }
    pthread_mutex_unlock(&g_fw_mu);
}

static void cua_fw_ensure_observer(void) {
    dispatch_once(&g_fw_obs_once, ^{
        g_fw_queue = [[NSOperationQueue alloc] init];
        g_fw_queue.maxConcurrentOperationCount = 1;
        g_fw_queue.name = @"dev.diri.cua.focus_guard";

        NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
        g_fw_observer = [nc addObserverForName:NSWorkspaceDidActivateApplicationNotification
                                        object:nil
                                         queue:g_fw_queue
                                    usingBlock:^(NSNotification *note) {
            NSRunningApplication *activated = note.userInfo[NSWorkspaceApplicationKey];
            if (!activated) return;
            cua_fw_restore((int32_t)activated.processIdentifier);
        }];
    });
}

uint64_t cua_hal_focus_watch_begin(int32_t prior_pid, int32_t target_pid) {
    // target_pid 0: an app still to be launched, named later by cua_hal_focus_watch_target.
    if (prior_pid <= 0 || target_pid < 0 || prior_pid == target_pid) return 0;
    cua_fw_ensure_observer();
    pthread_mutex_lock(&g_fw_mu);
    uint64_t wid = 0;
    double now = CACurrentMediaTime();
    for (int i = 0; i < CUA_FOCUS_WATCH_SLOTS; i++) {
        if (!g_fw_slots[i].active || now > g_fw_slots[i].deadline) {
            wid = g_fw_next_id++;
            g_fw_slots[i] = (CuaFocusWatch){
                .id         = wid,
                .prior_pid  = prior_pid,
                .target_pid = target_pid,
                .deadline   = now + (target_pid == 0 ? 12.0 : 3.0), // a launch may take 10 s
                .begun      = now,
                .active     = true,
                .taken      = false,
                .restored   = false,
            };
            break;
        }
    }
    pthread_mutex_unlock(&g_fw_mu);
    return wid;
}

void cua_hal_focus_watch_target(uint64_t watch_id, int32_t target_pid, int32_t keep_ms) {
    if (watch_id == 0 || target_pid <= 0) return;
    pthread_mutex_lock(&g_fw_mu);
    for (int i = 0; i < CUA_FOCUS_WATCH_SLOTS; i++) {
        if (g_fw_slots[i].id != watch_id) continue;
        g_fw_slots[i].target_pid = target_pid;
        g_fw_slots[i].deadline = CACurrentMediaTime() + (double)keep_ms / 1000.0;
        break;
    }
    pthread_mutex_unlock(&g_fw_mu);
    cua_fw_restore(cua_hal_frontmost_pid()); // it may have come up while it was launching
}

void cua_hal_focus_watch_end(uint64_t watch_id, int32_t tail_ms, bool *out_taken, bool *out_restored) {
    if (out_taken) *out_taken = false;
    if (out_restored) *out_restored = false;
    if (watch_id == 0) return;

    cua_fw_restore(cua_hal_frontmost_pid()); // without a main run loop no notification arrives

    pthread_mutex_lock(&g_fw_mu);
    for (int i = 0; i < CUA_FOCUS_WATCH_SLOTS; i++) {
        CuaFocusWatch *w = &g_fw_slots[i];
        if (w->id != watch_id) continue;
        if (out_taken) *out_taken = w->taken;
        if (out_restored) *out_restored = w->restored;
        // Stay armed a little longer: some apps (Mail's New Message, a cold launch) come up late.
        w->deadline = CACurrentMediaTime() + (double)tail_ms / 1000.0;
        break;
    }
    pthread_mutex_unlock(&g_fw_mu);

    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    int64_t delays_ms[2] = { 120, 320 };
    for (int k = 0; k < 2; k++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delays_ms[k] * NSEC_PER_MSEC), q, ^{
            cua_fw_restore(cua_hal_frontmost_pid());
        });
    }
}

void cua_hal_focus_watch_settle(int32_t max_ms) {
    double until = CACurrentMediaTime() + (double)max_ms / 1000.0;
    while (true) {
        bool live = false;
        double now = CACurrentMediaTime();
        if (now >= until) return;
        pthread_mutex_lock(&g_fw_mu);
        for (int i = 0; i < CUA_FOCUS_WATCH_SLOTS; i++) {
            CuaFocusWatch *w = &g_fw_slots[i];
            if (w->active && !w->person && w->target_pid > 0 && w->target_pid != w->prior_pid && now <= w->deadline) live = true;
        }
        pthread_mutex_unlock(&g_fw_mu);
        if (!live) return;
        cua_fw_restore(cua_hal_frontmost_pid());
        usleep(30 * 1000);
    }
}

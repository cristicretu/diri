// Native macOS Accessibility, ScreenCaptureKit, Apple Vision ANE OCR,
// Set-of-Marks JPEG capture, and SkyLight-backed background input HAL for diri-cua.

#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Vision/Vision.h>
#import <libproc.h>
#import <mach/mach.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <stdatomic.h>

#include "cua_shims.h"
#include <ctype.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

// ── Declarations from macos_cua_skylight.m ───────────────────────────────────

extern void           cua_sl_post_event_to_pid(int32_t pid, CGEventRef ev, bool keyboard_auth);
extern void           cua_sl_set_int_field(CGEventRef ev, uint32_t field, int64_t val);
extern void           cua_sl_set_window_location(CGEventRef ev, double wx, double wy);
extern void           cua_sl_stamp_mouse_fields(CGEventRef ev, int32_t pid, uint32_t wid, int64_t click_group, int64_t event_num, int64_t click_state, int64_t button_num, int64_t subtype, double wx, double wy);
extern bool           cua_sl_prime_background_window(int32_t pid, uint32_t wid, bool make_key);
extern bool           cua_sl_is_window_off_space(uint32_t wid);
extern bool           cua_sl_window_is_ordered_in(uint32_t wid);
extern bool           cua_sl_move_window(uint32_t wid, CGPoint point);
extern bool           cua_sl_get_window_bounds(uint32_t wid, CGRect *out_rect);
extern CGImageRef     cua_sl_capture_window_hw(uint32_t wid);
extern bool           cua_sl_ax_get_window(AXUIElementRef el, CGWindowID *out_wid);
extern CFDataRef      cua_sl_ax_create_remote_token(AXUIElementRef el);
extern AXUIElementRef cua_sl_ax_from_remote_token(CFDataRef token);
extern AXUIElementRef cua_sl_find_off_space_ax_window(int32_t pid, uint32_t target_wid);
extern uint64_t       cua_sl_proc_start_token(int32_t pid);
extern bool           cua_sl_get_pid_meta(int32_t pid, uint64_t proc_start, const char *hint_bundle_id, char *bundle_out, size_t bundle_cap, bool *out_chromium, bool *out_web_host, bool *out_iwork_or_excel, bool *out_gecko, bool *out_iphone_mirror, bool *out_finder);
extern bool           cua_sl_pid_is_chromium_family(int32_t pid, const char *bundle_id);
extern bool           cua_sl_pid_needs_key_prime(int32_t pid, const char *bundle_id);
extern bool           cua_sl_pid_needs_physical_keys(int32_t pid, const char *bundle_id);
extern bool           cua_sl_pid_is_iphone_mirror(int32_t pid);
extern bool           cua_sl_pid_is_finder(int32_t pid);
extern void           cua_sl_pid_copy_bundle_id(int32_t pid, char *out, size_t cap);

static void init_batch_attr_arrays(void);

// ── String & Window Geometry Helpers ─────────────────────────────────────────

static void utf8_trim_trailing_partial(char *dst, size_t len) {
    if (!dst || len == 0) return;
    size_t i = len;
    while (i > 0 && ((unsigned char)dst[i - 1] & 0xC0) == 0x80) i--;
    if (i == 0) {
        dst[0] = '\0';
        return;
    }
    unsigned char lead = (unsigned char)dst[i - 1];
    size_t expected = 1;
    if ((lead & 0x80) == 0x00) expected = 1;
    else if ((lead & 0xE0) == 0xC0) expected = 2;
    else if ((lead & 0xF0) == 0xE0) expected = 3;
    else if ((lead & 0xF8) == 0xF0) expected = 4;
    else {
        dst[i - 1] = '\0';
        return;
    }
    if (len - (i - 1) < expected) {
        dst[i - 1] = '\0';
    }
}

static void copy_cstr(char *dst, size_t cap, NSString *src) {
    if (!dst || cap == 0) return;
    dst[0] = '\0';
    if (!src) return;
    const char *utf8 = [src UTF8String];
    if (!utf8) return;
    size_t n = strlcpy(dst, utf8, cap);
    if (n >= cap) {
        utf8_trim_trailing_partial(dst, cap - 1);
    }
}

static void copy_lit(char *dst, int32_t cap, const char *lit) {
    if (!dst || cap <= 0) return;
    strlcpy(dst, lit ? lit : "", (size_t)cap);
}

static NSDictionary *cua_copy_window_dict(uint32_t window_id) {
    if (window_id == 0) return nil;
    // Fast O(1) path for onscreen windows on the active Space.
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionIncludingWindow,
        (CGWindowID)window_id
    );
    if (list) {
        NSDictionary *hit = nil;
        if (CFArrayGetCount(list) > 0) {
            hit = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, 0);
        }
        CFRelease(list);
        if (hit) return hit;
    }
    // Fallback for off-Space / non-onscreen windows (kCGWindowListOptionIncludingWindow
    // returns an empty array for windows on other Spaces or occluded/minimized windows).
    CFArrayRef all = CGWindowListCopyWindowInfo(
        kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (!all) return nil;
    NSDictionary *found = nil;
    CFIndex n = CFArrayGetCount(all);
    for (CFIndex i = 0; i < n; i++) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(all, i);
        if ([info[(id)kCGWindowNumber] unsignedIntValue] == window_id) {
            found = info;
            break;
        }
    }
    CFRelease(all);
    return found;
}

bool cua_window_bounds(uint32_t window_id, CGRect *out_rect) {
    if (!out_rect || window_id == 0) return false;
    // Fast SkyLight WindowServer bounds lookup (~0.03 ms vs ~2.7 ms for CGWindowListCopyWindowInfo).
    if (cua_sl_get_window_bounds(window_id, out_rect)) return true;
    @autoreleasepool {
        NSDictionary *info = cua_copy_window_dict(window_id);
        if (!info) return false;
        NSDictionary *b = info[(id)kCGWindowBounds];
        return (b && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)b, out_rect));
    }
}

// ── Permissions & Process Memory ─────────────────────────────────────────────

CuaPermissions cua_hal_check_permissions(void) {
    CuaPermissions p;
    p.accessibility = AXIsProcessTrusted();
    p.screen_recording = CGPreflightScreenCaptureAccess();
    p.skylight = cua_hal_skylight_available();
    return p;
}

uint64_t cua_hal_process_rss_bytes(void) {
    task_vm_info_data_t vm;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) == KERN_SUCCESS) {
        return (uint64_t)vm.phys_footprint;
    }
    struct mach_task_basic_info basic;
    mach_msg_type_number_t bcount = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&basic, &bcount) == KERN_SUCCESS) {
        return (uint64_t)basic.resident_size;
    }
    return 0;
}

// ── Window Discovery (macOS Apps, Sheets/Popovers, Off-Space, iPhone Mirroring)

static bool cua_pid_is_iphone_mirror(int32_t pid) {
    return cua_sl_pid_is_iphone_mirror(pid);
}

static bool is_system_excluded_bundle(const char *bid) {
    if (!bid || !bid[0]) return false;
    return strcmp(bid, "com.apple.ThemeWidgetControlViewService") == 0 ||
           strcmp(bid, "com.apple.loginwindow") == 0 ||
           strcmp(bid, "com.apple.universalAccessAuthWarn") == 0 ||
           strcmp(bid, "com.apple.systemuiserver") == 0 ||
           strcmp(bid, "com.apple.SecurityAgent") == 0 ||
           strcmp(bid, "com.apple.LocalAuthentication.UIAgent") == 0 ||
           strcmp(bid, "com.apple.CoreAuthUI") == 0 ||
           strcmp(bid, "com.apple.ScreenSaver.Engine") == 0;
}

int32_t cua_hal_list_windows(CuaWindowInfo *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    pid_t self_pid = getpid();
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (!list) return 0;

        int32_t count = 0;
        CFIndex n = CFArrayGetCount(list);
        for (CFIndex i = 0; i < n && count < cap; i++) {
            NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
            int32_t pid = [info[(id)kCGWindowOwnerPID] intValue];
            if (pid == self_pid || cua_hal_is_security_prompt_pid(pid)) continue; // Never list our own cursor overlay panels or security prompts

            int layer = [info[(id)kCGWindowLayer] intValue];
            // Include normal windows (0), floating/palettes (3), modal panels/sheets/open panels (8..10).
            if (layer != 0 && layer != 3 && !(layer >= 8 && layer <= 10)) continue;

            CGRect bounds = CGRectZero;
            NSDictionary *bdict = info[(id)kCGWindowBounds];
            if (!bdict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bdict, &bounds)) {
                continue;
            }
            if (bounds.size.width < 80 || bounds.size.height < 60) continue;

            NSString *owner = info[(id)kCGWindowOwnerName] ?: @"";
            NSString *title = info[(id)kCGWindowName] ?: @"";
            // Skip macOS system overlays, lock/auth prompts, and WindowServer/Dock backdrops.
            if ([owner isEqualToString:@"Window Server"] || [owner isEqualToString:@"Dock"] ||
                [owner isEqualToString:@"Control Center"] || [owner isEqualToString:@"Notification Center"] ||
                [owner isEqualToString:@"SystemUIServer"] || [owner isEqualToString:@"WindowManager"] ||
                [owner isEqualToString:@"loginwindow"] || [owner isEqualToString:@"universalAccessAuthWarn"] ||
                [owner isEqualToString:@"ScreenSaverEngine"] || [owner isEqualToString:@"SecurityAgent"]) {
                continue;
            }

            uint32_t wid = [info[(id)kCGWindowNumber] unsignedIntValue];
            bool onscreen = [info[(id)kCGWindowIsOnscreen] boolValue];

            char bundle_buf[128] = {0};
            bool is_chromium = false;
            bool is_mirror_meta = false;
            (void)cua_sl_get_pid_meta(pid, 0, NULL, bundle_buf, sizeof(bundle_buf), &is_chromium, NULL, NULL, NULL, &is_mirror_meta, NULL);
            if (is_system_excluded_bundle(bundle_buf)) {
                continue;
            }

            bool is_mirror = is_mirror_meta || [owner isEqualToString:@"iPhone Mirroring"] || [owner isEqualToString:@"Device Hub"];
            if (is_mirror) cua_hal_warm_ocr_async();
            bool off_space = (!onscreen) ? cua_sl_is_window_off_space(wid) : false;

            // Reject ordered-out / closed ghost WindowServer tombstones on the active Space
            // (e.g., dead Electron BrowserWindows after renderer reload or closed About panels).
            // Real windows on other macOS Desktops have off_space=true; visible ones have onscreen=true.
            // Keep large ordered-in untitled modal panels (e.g. iWork NSOpenPanel / template chooser).
            if (!is_mirror && !onscreen && !off_space) {
                if (!cua_sl_window_is_ordered_in(wid)) continue;
                if (title.length == 0 && (bounds.size.width < 300 || bounds.size.height < 200)) continue;
            }
            if (layer != 0 && !onscreen) {
                bool live_modal = (layer >= 8 && bounds.size.width >= 300 && bounds.size.height >= 200 && cua_sl_window_is_ordered_in(wid));
                if (!live_modal) continue; // Only surface live sheets/dialogs/open panels
            }

            CuaWindowInfo *w = &out[count++];
            memset(w, 0, sizeof(*w));
            w->window_id = wid;
            w->pid = pid;
            w->x = (float)bounds.origin.x;
            w->y = (float)bounds.origin.y;
            w->w = (float)bounds.size.width;
            w->h = (float)bounds.size.height;
            w->layer = layer;
            w->is_onscreen = onscreen;
            w->is_iphone_mirror = is_mirror;
            w->is_off_space = off_space;
            w->is_chromium = is_chromium;
            copy_cstr(w->app_name, sizeof(w->app_name), owner);
            copy_cstr(w->title, sizeof(w->title), title.length > 0 ? title : owner);
            strlcpy(w->bundle_id, bundle_buf, sizeof(w->bundle_id));
        }
        CFRelease(list);
        return count;
    }
}

// O(1) single-window lookup for onscreen windows, with OptionAll fallback for off-Space windows.
bool cua_hal_get_window_info(uint32_t window_id, CuaWindowInfo *out) {
    if (!out || window_id == 0) return false;
    // Overlap one-time AX TCC/attribute warmup with first-time WindowServer CGSConnection init
    // so cold desktop observe[0] saves ~15 ms without adding any cost to MCP startup.
    static dispatch_once_t g_ax_prewarm_once;
    dispatch_once(&g_ax_prewarm_once, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            (void)AXIsProcessTrusted();
            init_batch_attr_arrays();
            AXUIElementRef sys = AXUIElementCreateSystemWide();
            if (sys) {
                CFTypeRef tmp = NULL;
                AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute, &tmp);
                if (tmp) CFRelease(tmp);
                CFRelease(sys);
            }
        });
    });
    @autoreleasepool {
        NSDictionary *info = cua_copy_window_dict(window_id);
        if (!info) return false;
        CGRect bounds = CGRectZero;
        NSDictionary *bdict = info[(id)kCGWindowBounds];
        if (!bdict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bdict, &bounds)) {
            return false;
        }
        int32_t pid = [info[(id)kCGWindowOwnerPID] intValue];
        NSString *owner = info[(id)kCGWindowOwnerName] ?: @"";
        NSString *title = info[(id)kCGWindowName] ?: @"";
        bool onscreen = [info[(id)kCGWindowIsOnscreen] boolValue];

        char bundle_buf[128] = {0};
        bool is_chromium = false;
        bool is_mirror_meta = false;
        (void)cua_sl_get_pid_meta(pid, 0, NULL, bundle_buf, sizeof(bundle_buf), &is_chromium, NULL, NULL, NULL, &is_mirror_meta, NULL);
        bool is_mirror = is_mirror_meta || [owner isEqualToString:@"iPhone Mirroring"] || [owner isEqualToString:@"Device Hub"];
        if (is_mirror) cua_hal_warm_ocr_async();

        memset(out, 0, sizeof(*out));
        out->window_id = window_id;
        out->pid = pid;
        out->x = (float)bounds.origin.x;
        out->y = (float)bounds.origin.y;
        out->w = (float)bounds.size.width;
        out->h = (float)bounds.size.height;
        out->layer = [info[(id)kCGWindowLayer] intValue];
        out->is_onscreen = onscreen;
        out->is_iphone_mirror = is_mirror;
        out->is_off_space = (!onscreen) ? cua_sl_is_window_off_space(window_id) : false;
        out->is_chromium = is_mirror ? false : is_chromium;
        copy_cstr(out->app_name, sizeof(out->app_name), owner);
        copy_cstr(out->title, sizeof(out->title), title.length > 0 ? title : owner);
        strlcpy(out->bundle_id, bundle_buf, sizeof(out->bundle_id));
        return true;
    }
}

// ── Thread-Safe 4096-Slot AX Remote Token Cache + ObservedIdentity ───────────
// Uses _AXUIElementRemoteTokenCreate for ~0.028 ms ref reconstruction without
// holding stale AXUIElementRefs indefinitely, plus verifies pid/proc_start/role
// on every action so recycled elements return CUA_ACT_STALE_REF cleanly.

#define CUA_AX_CACHE_CAP 4096
#define CUA_AX_EPHEMERAL_BIT (1ULL << 61)

typedef struct {
    uint64_t       token;
    int32_t        pid;
    uint64_t       proc_start;
    uint32_t       window_id;
    uint16_t       flags;
    uint8_t        role;
    bool           is_web_area;
    bool           is_text_area;
    CFDataRef      remote_token; // Primary fast-path (axtok2)
    AXUIElementRef fallback_el;  // Used only if remote token unavailable
} CuaAxCacheEntry;

static pthread_mutex_t g_ax_cache_mu = PTHREAD_MUTEX_INITIALIZER;
static CuaAxCacheEntry g_ax_cache[CUA_AX_CACHE_CAP];
static uint32_t        g_ax_cache_cursor = 0;
static uint64_t        g_ax_next_token = 1;

static uint64_t ax_cache_store(
    int32_t pid,
    uint64_t proc_start,
    uint32_t window_id,
    uint8_t role,
    uint16_t flags,
    bool is_web_area,
    bool is_text_area,
    AXUIElementRef elem
) {
    CFDataRef rtok = cua_sl_ax_create_remote_token(elem);
    AXUIElementRef fb = NULL;
    if (!rtok) {
        fb = (AXUIElementRef)CFRetain(elem);
    }

    pthread_mutex_lock(&g_ax_cache_mu);
    uint32_t idx = g_ax_cache_cursor++ % CUA_AX_CACHE_CAP;
    if (g_ax_cache[idx].remote_token) {
        CFRelease(g_ax_cache[idx].remote_token);
        g_ax_cache[idx].remote_token = NULL;
    }
    if (g_ax_cache[idx].fallback_el) {
        CFRelease(g_ax_cache[idx].fallback_el);
        g_ax_cache[idx].fallback_el = NULL;
    }
    uint64_t tok = (g_ax_next_token++) | CUA_AX_EPHEMERAL_BIT;
    g_ax_cache[idx].token = tok;
    g_ax_cache[idx].pid = pid;
    g_ax_cache[idx].proc_start = proc_start;
    g_ax_cache[idx].window_id = window_id;
    g_ax_cache[idx].flags = flags;
    g_ax_cache[idx].role = role;
    g_ax_cache[idx].is_web_area = is_web_area;
    g_ax_cache[idx].is_text_area = is_text_area;
    g_ax_cache[idx].remote_token = rtok;
    g_ax_cache[idx].fallback_el = fb;
    pthread_mutex_unlock(&g_ax_cache_mu);
    return tok;
}

static uint8_t map_ax_role(NSString *role, NSString *subrole);

// Raw O(1) cache lookup + remote-token reconstruction without premature role rejection.
// Used by cua_hal_ax_verify_target so role drift is reported as CUA_GUARD_ROLE_CHANGED.
static AXUIElementRef ax_cache_resolve_raw(
    int32_t pid,
    uint64_t token,
    uint8_t *out_expected_role,
    uint16_t *out_flags,
    bool *out_is_web_area,
    bool *out_is_text_area,
    uint32_t *out_cached_wid,
    bool *out_stale
) {
    if (out_stale) *out_stale = false;
    if (out_expected_role) *out_expected_role = CUA_ROLE_GENERIC;
    if (out_flags) *out_flags = 0;
    if (out_is_web_area) *out_is_web_area = false;
    if (out_is_text_area) *out_is_text_area = false;
    if (out_cached_wid) *out_cached_wid = 0;
    if (token == 0 || pid <= 0) return NULL;

    CFDataRef rtok = NULL;
    AXUIElementRef fb = NULL;
    uint64_t expected_start = 0;
    uint8_t expected_role = CUA_ROLE_GENERIC;
    uint16_t expected_flags = 0;
    bool expected_web_area = false;
    bool expected_text_area = false;
    uint32_t cached_wid = 0;

    pthread_mutex_lock(&g_ax_cache_mu);
    uint32_t hint = (uint32_t)((token & ~CUA_AX_EPHEMERAL_BIT) - 1) % CUA_AX_CACHE_CAP;
    int found_idx = -1;
    if (g_ax_cache[hint].token == token && g_ax_cache[hint].pid == pid) {
        found_idx = (int)hint;
    } else {
        for (uint32_t i = 0; i < CUA_AX_CACHE_CAP; i++) {
            if (g_ax_cache[i].token == token && g_ax_cache[i].pid == pid) {
                found_idx = (int)i;
                break;
            }
        }
    }
    if (found_idx >= 0) {
        expected_start     = g_ax_cache[found_idx].proc_start;
        expected_role      = g_ax_cache[found_idx].role;
        expected_flags     = g_ax_cache[found_idx].flags;
        expected_web_area  = g_ax_cache[found_idx].is_web_area;
        expected_text_area = g_ax_cache[found_idx].is_text_area;
        cached_wid         = g_ax_cache[found_idx].window_id;
        if (g_ax_cache[found_idx].remote_token) rtok = (CFDataRef)CFRetain(g_ax_cache[found_idx].remote_token);
        if (g_ax_cache[found_idx].fallback_el)  fb   = (AXUIElementRef)CFRetain(g_ax_cache[found_idx].fallback_el);
    }
    pthread_mutex_unlock(&g_ax_cache_mu);

    if (found_idx < 0) {
        if (out_stale) *out_stale = true;
        return NULL;
    }
    if (expected_start != 0 && cua_sl_proc_start_token(pid) != expected_start) {
        if (rtok) CFRelease(rtok);
        if (fb) CFRelease(fb);
        if (out_stale) *out_stale = true;
        return NULL;
    }

    AXUIElementRef el = NULL;
    if (rtok) {
        el = cua_sl_ax_from_remote_token(rtok);
        CFRelease(rtok);
    }
    if (!el && fb) {
        el = fb;
        fb = NULL;
    }
    if (fb) CFRelease(fb);
    if (!el) {
        if (out_stale) *out_stale = true;
        return NULL;
    }
    if (out_expected_role) *out_expected_role = expected_role;
    if (out_flags) *out_flags = expected_flags;
    if (out_is_web_area) *out_is_web_area = expected_web_area;
    if (out_is_text_area) *out_is_text_area = expected_text_area;
    if (out_cached_wid) *out_cached_wid = cached_wid;
    return el; // +1 retained
}

// Returns +1 retained AXUIElementRef if valid & matches ObservedIdentity; sets *out_stale if dead/mismatched.
static AXUIElementRef ax_cache_resolve_ex(
    int32_t pid,
    uint64_t token,
    uint8_t *out_role,
    uint16_t *out_flags,
    bool *out_is_web_area,
    bool *out_is_text_area,
    bool *out_stale
) {
    if (out_stale) *out_stale = false;
    if (out_role) *out_role = CUA_ROLE_GENERIC;
    if (out_flags) *out_flags = 0;
    if (out_is_web_area) *out_is_web_area = false;
    if (out_is_text_area) *out_is_text_area = false;
    uint8_t expected_role = CUA_ROLE_GENERIC;
    uint16_t expected_flags = 0;
    bool expected_web_area = false;
    bool expected_text_area = false;
    AXUIElementRef el = ax_cache_resolve_raw(
        pid, token, &expected_role, &expected_flags, &expected_web_area, &expected_text_area, NULL, out_stale
    );
    if (!el) return NULL;

    // Verify element is still live and its role hasn't mutated into an unrelated widget.
    AXUIElementSetMessagingTimeout(el, 0.25f);
    CFTypeRef role_ref = NULL;
    AXError rerr = AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &role_ref);
    if (rerr == kAXErrorInvalidUIElement || rerr == kAXErrorCannotComplete) {
        if (role_ref) CFRelease(role_ref);
        CFRelease(el);
        if (out_stale) *out_stale = true;
        return NULL;
    }
    bool live_web_area = expected_web_area;
    bool live_text_area = expected_text_area;
    if (rerr == kAXErrorSuccess && role_ref) {
        if (CFGetTypeID(role_ref) == CFStringGetTypeID()) {
            NSString *rns = (__bridge NSString *)role_ref;
            live_web_area = [rns isEqualToString:@"AXWebArea"];
            live_text_area = [rns isEqualToString:@"AXTextArea"];
            uint8_t live_role = map_ax_role(rns, nil);
            if (expected_role != CUA_ROLE_GENERIC && live_role != CUA_ROLE_GENERIC && live_role != expected_role) {
                // Allow text/button/disclosure minor shifts; reject major role inversion (e.g. button -> textfield).
                bool compat = (expected_role == CUA_ROLE_BUTTON && (live_role == CUA_ROLE_DISCLOSURE || live_role == CUA_ROLE_CHECKBOX || live_role == CUA_ROLE_SWITCH)) ||
                              (expected_role == CUA_ROLE_ROW && live_role == CUA_ROLE_CELL);
                if (!compat) {
                    CFRelease(role_ref);
                    CFRelease(el);
                    if (out_stale) *out_stale = true;
                    return NULL;
                }
            }
        }
        CFRelease(role_ref);
    }
    if (out_role) *out_role = expected_role;
    if (out_flags) *out_flags = expected_flags;
    if (out_is_web_area) *out_is_web_area = live_web_area;
    if (out_is_text_area) *out_is_text_area = live_text_area;
    return el; // +1 retained
}

static AXUIElementRef ax_cache_resolve(int32_t pid, uint64_t token, uint8_t *out_role, bool *out_stale) {
    return ax_cache_resolve_ex(pid, token, out_role, NULL, NULL, NULL, out_stale);
}

// ── Batched Multi-Attribute AX Helpers + Secure-Field Guard ──────────────────

static NSString *cf_to_nsstring_strict(CFTypeRef val) {
    if (!val || val == kCFNull) return nil;
    if (CFGetTypeID(val) == CFStringGetTypeID()) return [(__bridge NSString *)val copy];
    return nil;
}

static NSString *cf_to_url_string(CFTypeRef val) {
    if (!val || val == kCFNull) return nil;
    CFTypeID tid = CFGetTypeID(val);
    if (tid == CFURLGetTypeID()) {
        NSURL *u = (__bridge NSURL *)val;
        return u.absoluteString ? [u.absoluteString copy] : nil;
    }
    if (tid == CFStringGetTypeID()) return [(__bridge NSString *)val copy];
    return nil;
}

static NSString *cf_to_nsstring(CFTypeRef val) {
    if (!val || val == kCFNull) return nil;
    CFTypeID tid = CFGetTypeID(val);
    if (tid == AXValueGetTypeID()) return nil; // AXError sentinel inside batch array
    if (tid == CFStringGetTypeID()) return [(__bridge NSString *)val copy];
    if (tid == CFNumberGetTypeID()) return [(__bridge NSNumber *)val stringValue];
    return nil;
}

static bool cf_to_bool(CFTypeRef val, bool def_val) {
    if (!val || val == kCFNull) return def_val;
    if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
        return CFBooleanGetValue((CFBooleanRef)val);
    }
    if (CFGetTypeID(val) == CFNumberGetTypeID()) {
        return [(__bridge NSNumber *)val boolValue];
    }
    return def_val;
}

static bool cf_pos_size_to_rect(CFTypeRef pos_ref, CFTypeRef size_ref, CGRect *out_rect) {
    if (!pos_ref || !size_ref || pos_ref == kCFNull || size_ref == kCFNull) return false;
    if (CFGetTypeID(pos_ref) != AXValueGetTypeID() || CFGetTypeID(size_ref) != AXValueGetTypeID()) return false;
    CGPoint pt = CGPointZero;
    CGSize sz = CGSizeZero;
    if (AXValueGetValue((AXValueRef)pos_ref, kAXValueTypeCGPoint, &pt) &&
        AXValueGetValue((AXValueRef)size_ref, kAXValueTypeCGSize, &sz)) {
        *out_rect = CGRectMake(pt.x, pt.y, sz.width, sz.height);
        return true;
    }
    return false;
}

static NSString *ax_copy_string_single(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return nil;
    NSString *out = cf_to_nsstring(val);
    CFRelease(val);
    return out;
}

static bool ax_advertises_action(AXUIElementRef el, CFStringRef action) {
    CFArrayRef names = NULL;
    if (AXUIElementCopyActionNames(el, &names) != kAXErrorSuccess || !names) return false;
    bool found = false;
    CFIndex n = CFArrayGetCount(names);
    for (CFIndex i = 0; i < n; i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(names, i);
        if (item && CFEqual(item, action)) {
            found = true;
            break;
        }
    }
    CFRelease(names);
    return found;
}

static uint8_t map_ax_role(NSString *role, NSString *subrole) {
    if (!role) return CUA_ROLE_GENERIC;
    if (subrole && [subrole isEqualToString:@"AXSwitch"]) return CUA_ROLE_SWITCH;
    if ([role isEqualToString:@"AXButton"]) return CUA_ROLE_BUTTON;
    if ([role isEqualToString:@"AXLink"]) return CUA_ROLE_LINK;
    if ([role isEqualToString:@"AXTextField"] || [role isEqualToString:@"AXTextArea"] || [role isEqualToString:@"AXSearchField"]) return CUA_ROLE_TEXT_FIELD;
    if ([role isEqualToString:@"AXCheckBox"] || [role isEqualToString:@"AXRadioButton"]) return CUA_ROLE_CHECKBOX;
    if ([role isEqualToString:@"AXPopUpButton"] || [role isEqualToString:@"AXComboBox"] || [role isEqualToString:@"AXMenuButton"]) return CUA_ROLE_SELECT;
    if ([role isEqualToString:@"AXTab"] || [role isEqualToString:@"AXTabButton"]) return CUA_ROLE_TAB;
    if ([role isEqualToString:@"AXMenuItem"] || [role isEqualToString:@"AXMenuBarItem"]) return CUA_ROLE_MENU_ITEM;
    if ([role isEqualToString:@"AXMenu"] || [role isEqualToString:@"AXMenuBar"]) return CUA_ROLE_MENU;
    if ([role isEqualToString:@"AXImage"]) return CUA_ROLE_IMAGE;
    if ([role isEqualToString:@"AXStaticText"] || [role isEqualToString:@"AXHeading"]) return CUA_ROLE_STATIC_TEXT;
    if ([role isEqualToString:@"AXScrollArea"]) return CUA_ROLE_SCROLL_AREA;
    if ([role isEqualToString:@"AXSlider"] || [role isEqualToString:@"AXIncrementor"]) return CUA_ROLE_SLIDER;
    if ([role isEqualToString:@"AXTable"] || [role isEqualToString:@"AXOutline"]) return CUA_ROLE_TABLE;
    if ([role isEqualToString:@"AXRow"]) return CUA_ROLE_ROW;
    if ([role isEqualToString:@"AXCell"]) return CUA_ROLE_CELL;
    if ([role isEqualToString:@"AXDisclosureTriangle"]) return CUA_ROLE_DISCLOSURE;
    if ([role isEqualToString:@"AXSheet"] || [role isEqualToString:@"AXPopover"] || [role isEqualToString:@"AXDialog"]) return CUA_ROLE_DIALOG;
    return CUA_ROLE_GENERIC;
}

static NSString *synthetic_chrome_label(NSString *subrole, bool *is_chrome) {
    if (is_chrome) *is_chrome = false;
    if (!subrole) return nil;
    if ([subrole isEqualToString:@"AXCloseButton"])      { if (is_chrome) *is_chrome = true; return @"Close"; }
    if ([subrole isEqualToString:@"AXMinimizeButton"])   { if (is_chrome) *is_chrome = true; return @"Minimize"; }
    if ([subrole isEqualToString:@"AXZoomButton"])       { if (is_chrome) *is_chrome = true; return @"Zoom"; }
    if ([subrole isEqualToString:@"AXFullScreenButton"]) { if (is_chrome) *is_chrome = true; return @"Full Screen"; }
    return nil;
}

// Phase-1 safe attribute batch (NEVER includes AXValue so passwords on AXSecureTextField
// are never even copied across Mach IPC — stolen from vercel-labs/agent-desktop).
enum {
    BAT_ROLE = 0,
    BAT_SUBROLE,
    BAT_TITLE,
    BAT_DESC,
    BAT_PLACEHOLDER,
    BAT_HELP,
    BAT_LABEL_VAL,
    BAT_TITLE_UI,
    BAT_ENABLED,
    BAT_FOCUSED,
    BAT_SELECTED,
    BAT_EXPANDED,
    BAT_DISCLOSING,
    BAT_POS,
    BAT_SIZE,
    BAT_IDENTIFIER,
    BAT_URL,
    BAT_CHILDREN, // Only in non-menu batch (closed NSMenu deadlock guard!)
    BAT_COUNT_FULL,
    BAT_COUNT_NO_CHILDREN = BAT_CHILDREN,
};

static CFArrayRef g_batch_attrs_full = NULL;
static CFArrayRef g_batch_attrs_menu = NULL;
static CFArrayRef g_batch_attrs_hoist = NULL; // role, description, title, value
static CFArrayRef g_batch_attrs_menu_cmd = NULL;
static dispatch_once_t g_batch_attrs_once;

enum {
    MC_ROLE = 0,
    MC_TITLE,
    MC_ENABLED,
    MC_CHILDREN,
    MC_CMD_CHAR,
    MC_CMD_MODS,
    MC_COUNT,
};

static void init_batch_attr_arrays(void) {
    dispatch_once(&g_batch_attrs_once, ^{
        // Lower global AX messaging timeout from 6.0s to 2.0s once per process.
        AXUIElementRef sys = AXUIElementCreateSystemWide();
        if (sys) {
            AXUIElementSetMessagingTimeout(sys, 2.0f);
            CFRelease(sys);
        }
        CFStringRef keys[BAT_COUNT_FULL] = {
            kAXRoleAttribute,
            kAXSubroleAttribute,
            kAXTitleAttribute,
            kAXDescriptionAttribute,
            CFSTR("AXPlaceholderValue"),
            kAXHelpAttribute,
            CFSTR("AXLabelValue"),
            kAXTitleUIElementAttribute,
            kAXEnabledAttribute,
            kAXFocusedAttribute,
            kAXSelectedAttribute,
            kAXExpandedAttribute,
            CFSTR("AXDisclosing"),
            kAXPositionAttribute,
            kAXSizeAttribute,
            kAXIdentifierAttribute,
            kAXURLAttribute,
            kAXChildrenAttribute,
        };
        g_batch_attrs_full = CFArrayCreate(kCFAllocatorDefault, (const void **)keys, BAT_COUNT_FULL, &kCFTypeArrayCallBacks);
        g_batch_attrs_menu = CFArrayCreate(kCFAllocatorDefault, (const void **)keys, BAT_COUNT_NO_CHILDREN, &kCFTypeArrayCallBacks);
        CFStringRef hoist[4] = { kAXRoleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute };
        g_batch_attrs_hoist = CFArrayCreate(kCFAllocatorDefault, (const void **)hoist, 4, &kCFTypeArrayCallBacks);
        CFStringRef mkeys[MC_COUNT] = {
            kAXRoleAttribute,
            kAXTitleAttribute,
            kAXEnabledAttribute,
            kAXChildrenAttribute,
            CFSTR("AXMenuItemCmdChar"),
            CFSTR("AXMenuItemCmdModifiers"),
        };
        g_batch_attrs_menu_cmd = CFArrayCreate(kCFAllocatorDefault, (const void **)mkeys, MC_COUNT, &kCFTypeArrayCallBacks);
    });
}

// The four strings an unlabelled row, cell or button borrows from a child, in one round trip to
// the app instead of up to four. An attribute the child lacks comes back as an AXError value,
// which cf_to_nsstring reads as nil, like a failed single read.
static void ax_copy_hoist_strings(AXUIElementRef child, NSString **role, NSString **desc, NSString **title, NSString **value) {
    *role = *desc = *title = *value = nil;
    CFArrayRef vals = NULL;
    if (AXUIElementCopyMultipleAttributeValues(child, g_batch_attrs_hoist, 0, &vals) == kAXErrorSuccess && vals &&
        CFArrayGetCount(vals) == 4) {
        *role  = cf_to_nsstring(CFArrayGetValueAtIndex(vals, 0));
        *desc  = cf_to_nsstring(CFArrayGetValueAtIndex(vals, 1));
        *title = cf_to_nsstring(CFArrayGetValueAtIndex(vals, 2));
        *value = cf_to_nsstring(CFArrayGetValueAtIndex(vals, 3));
    }
    if (vals) CFRelease(vals);
}

#define CUA_AX_MAX_QUERY_TERMS 16
#define CUA_AX_QUERY_TERM_CAP  96

static bool cua_ascii_icontains(const char *hay, const char *needle_lower) {
    if (!hay || !needle_lower || !needle_lower[0]) return false;
    size_t nl = strlen(needle_lower);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        while (i < nl && p[i] && (char)tolower((unsigned char)p[i]) == needle_lower[i]) i++;
        if (i == nl) return true;
    }
    return false;
}

static int32_t cua_ax_parse_query(
    const char *query,
    char terms[CUA_AX_MAX_QUERY_TERMS][CUA_AX_QUERY_TERM_CAP],
    bool non_ascii[CUA_AX_MAX_QUERY_TERMS]
) {
    if (!query || !query[0]) return 0;
    int32_t cnt = 0;
    const char *p = query;
    while (*p && cnt < CUA_AX_MAX_QUERY_TERMS) {
        const char *bar = strchr(p, '|');
        const char *seg_end = bar ? bar : (p + strlen(p));
        const char *s = p;
        const char *e = seg_end;
        while (s < e && isspace((unsigned char)*s)) s++;
        while (e > s && isspace((unsigned char)*(e - 1))) e--;
        if (e > s) {
            size_t len = (size_t)(e - s);
            if (len >= CUA_AX_QUERY_TERM_CAP) len = CUA_AX_QUERY_TERM_CAP - 1;
            bool has_hi = false;
            for (size_t i = 0; i < len; i++) {
                unsigned char c = (unsigned char)s[i];
                if (c >= 0x80) {
                    has_hi = true;
                    terms[cnt][i] = (char)c;
                } else {
                    terms[cnt][i] = (char)tolower(c);
                }
            }
            terms[cnt][len] = '\0';
            non_ascii[cnt] = has_hi;
            cnt++;
        }
        if (!bar) break;
        p = bar + 1;
    }
    return cnt;
}

static const char *cua_role_search_keywords(uint8_t role) {
    switch (role) {
    case CUA_ROLE_BUTTON:      return "btn button";
    case CUA_ROLE_LINK:        return "link a";
    case CUA_ROLE_TEXT_FIELD:  return "input textfield textbox searchbox textarea";
    case CUA_ROLE_CHECKBOX:    return "check checkbox radio radiobutton";
    case CUA_ROLE_SELECT:      return "select combobox dropdown popup";
    case CUA_ROLE_TAB:         return "tab";
    case CUA_ROLE_MENU_ITEM:   return "menu menuitem";
    case CUA_ROLE_IMAGE:       return "img image";
    case CUA_ROLE_STATIC_TEXT: return "text statictext";
    case CUA_ROLE_SCROLL_AREA: return "scroll scrollarea";
    case CUA_ROLE_SLIDER:      return "slider spinbutton";
    case CUA_ROLE_SWITCH:      return "switch";
    case CUA_ROLE_TABLE:       return "table outline list";
    case CUA_ROLE_ROW:         return "row";
    case CUA_ROLE_CELL:        return "cell gridcell";
    case CUA_ROLE_MENU:        return "menugrp menu menubar";
    case CUA_ROLE_DISCLOSURE:  return "toggle disclosure";
    case CUA_ROLE_DIALOG:      return "dialog sheet popover";
    default:                   return "el generic";
    }
}

typedef struct {
    int32_t        pid;
    uint64_t       proc_start;
    uint32_t       window_id;
    AXUIElementRef skip;  // subtree already walked (the web area)
    AXUIElementRef skip2; // second subtree already walked (e.g. window toolbar)
    AXUIElementRef skip3; // third subtree already walked (e.g. attached AXSheet)
    CGRect         win_rect;
    CuaRawNode    *out;
    int32_t        cap;
    int32_t        count;
    int32_t        max_depth;
    double         deadline_sec;
    int32_t        query_term_count;
    char           query_terms[CUA_AX_MAX_QUERY_TERMS][CUA_AX_QUERY_TERM_CAP];
    bool           query_non_ascii[CUA_AX_MAX_QUERY_TERMS];
    int32_t        nodes_visited;
    int32_t        max_visited;
} AxWalkCtx;

static bool cua_nsstring_matches_term(NSString *s, const char *term_lower, bool non_ascii) {
    if (!s || s.length == 0 || !term_lower || !term_lower[0]) return false;
    if (!non_ascii) {
        const char *utf8 = [s UTF8String];
        return utf8 && cua_ascii_icontains(utf8, term_lower);
    }
    NSString *ns_term = [NSString stringWithUTF8String:term_lower];
    if (!ns_term || ns_term.length == 0) return false;
    return [s rangeOfString:ns_term options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static bool ax_node_matches_query(
    const AxWalkCtx *ctx,
    uint8_t role,
    NSString *role_s,
    NSString *label,
    NSString *val,
    NSString *auto_id
) {
    if (ctx->query_term_count <= 0) return true;
    const char *role_kw = cua_role_search_keywords(role);
    for (int32_t i = 0; i < ctx->query_term_count; i++) {
        const char *term = ctx->query_terms[i];
        bool non_ascii = ctx->query_non_ascii[i];
        if (cua_nsstring_matches_term(label, term, non_ascii)) return true;
        if (cua_nsstring_matches_term(val, term, non_ascii)) return true;
        if (cua_nsstring_matches_term(auto_id, term, non_ascii)) return true;
        if (!non_ascii && cua_ascii_icontains(role_kw, term)) return true;
        if (cua_nsstring_matches_term(role_s, term, non_ascii)) return true;
    }
    return false;
}

static void ax_walk_node(
    AxWalkCtx *ctx,
    AXUIElementRef el,
    int32_t logical_depth,
    int32_t raw_depth,
    uint16_t parent_idx,
    bool in_native_menu,
    bool parent_menu_open,
    bool in_web_area,
    bool maybe_list, // a direct child of a native scroll area: often a table or outline
    int32_t node_limit
) {
    if (!el || ctx->count >= node_limit || ctx->count >= ctx->cap) return;
    if (logical_depth > ctx->max_depth || raw_depth > 80) return;
    if (ctx->nodes_visited >= ctx->max_visited) return;
    if (CACurrentMediaTime() > ctx->deadline_sec) return;
    if (ctx->skip && CFEqual(el, ctx->skip)) return;
    if (ctx->skip2 && CFEqual(el, ctx->skip2)) return;
    if (ctx->skip3 && CFEqual(el, ctx->skip3)) return;
    ctx->nodes_visited++;

    // Per-node short IPC slice so a hung element cannot burn the entire walk deadline.
    double rem = ctx->deadline_sec - CACurrentMediaTime();
    if (rem <= 0.002) return;
    AXUIElementSetMessagingTimeout(el, (float)fmin(rem, 0.25));

    // A list is read by its visible rows, so asking a likely list for all its children too makes
    // the app build an array of every row (5 ms for 5,000 messages) that is then thrown away.
    // Leave them out there, and fetch them below when they turn out to be needed.
    bool has_query = (ctx->query_term_count > 0);
    bool children_later = maybe_list && !has_query && !in_native_menu;
    CFArrayRef batch_req = ((in_native_menu && !in_web_area) || children_later) ? g_batch_attrs_menu : g_batch_attrs_full;
    CFArrayRef vals = NULL;
    AXError berr = AXUIElementCopyMultipleAttributeValues(el, batch_req, 0, &vals);
    if (berr != kAXErrorSuccess || !vals) {
        if (vals) CFRelease(vals);
        return;
    }
    CFIndex vn = CFArrayGetCount(vals);
    if (vn < BAT_COUNT_NO_CHILDREN) {
        CFRelease(vals);
        return;
    }

    NSString *role_s    = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_ROLE));
    NSString *subrole_s = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_SUBROLE));
    NSString *title     = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_TITLE));
    NSString *desc      = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_DESC));
    NSString *ph        = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_PLACEHOLDER));
    NSString *help      = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_HELP));
    NSString *lbl_val   = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_LABEL_VAL));
    CFTypeRef title_ui  = CFArrayGetValueAtIndex(vals, BAT_TITLE_UI);
    bool enabled        = cf_to_bool(CFArrayGetValueAtIndex(vals, BAT_ENABLED), true);
    bool focused        = cf_to_bool(CFArrayGetValueAtIndex(vals, BAT_FOCUSED), false);
    bool selected       = cf_to_bool(CFArrayGetValueAtIndex(vals, BAT_SELECTED), false);
    bool expanded       = cf_to_bool(CFArrayGetValueAtIndex(vals, BAT_EXPANDED), false) ||
                          cf_to_bool(CFArrayGetValueAtIndex(vals, BAT_DISCLOSING), false);
    NSString *auto_id   = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_IDENTIFIER));
    CFTypeRef url_ref   = CFArrayGetValueAtIndex(vals, BAT_URL);
    CGRect r = CGRectZero;
    bool has_rect = cf_pos_size_to_rect(CFArrayGetValueAtIndex(vals, BAT_POS), CFArrayGetValueAtIndex(vals, BAT_SIZE), &r);

    bool is_web_area_el = (role_s && [role_s isEqualToString:@"AXWebArea"]);
    bool is_text_area_el = (role_s && [role_s isEqualToString:@"AXTextArea"]);
    bool next_web = in_web_area || is_web_area_el;
    bool is_menu_bar = (!next_web && role_s && [role_s isEqualToString:@"AXMenuBar"]);
    bool is_menu_bar_item = (!next_web && role_s && [role_s isEqualToString:@"AXMenuBarItem"]);
    bool is_menu = (!next_web && role_s && [role_s isEqualToString:@"AXMenu"]);
    bool is_menu_item = (!next_web && role_s && [role_s isEqualToString:@"AXMenuItem"]);
    bool is_popup_btn = (!next_web && role_s &&
                         ([role_s isEqualToString:@"AXPopUpButton"] || [role_s isEqualToString:@"AXMenuButton"]));
    bool next_menu = in_native_menu || is_menu_bar || is_menu_bar_item || is_menu || is_menu_item;

    bool is_secure = (subrole_s && [subrole_s isEqualToString:@"AXSecureTextField"]);
    uint8_t role = map_ax_role(role_s, subrole_s);
    // Editable AXWebArea (e.g. Apple Mail Compose/Reply "message body") should surface as an input field
    // so agents can directly see, focus, fill, and paste images into it!
    if (role == CUA_ROLE_GENERIC && role_s && [role_s isEqualToString:@"AXWebArea"]) {
        Boolean val_settable = false;
        AXUIElementIsAttributeSettable(el, kAXValueAttribute, &val_settable);
        if (val_settable || (desc && [desc.lowercaseString containsString:@"message body"])) {
            role = CUA_ROLE_TEXT_FIELD;
        }
    }
    bool is_chrome = false;
    NSString *chrome_lbl = synthetic_chrome_label(subrole_s, &is_chrome);

    // Unified Accessible Name precedence (agent-desktop accname order):
    // 1. AXLabelValue / chrome subrole  2. AXTitleUIElement  3. AXTitle  4. AXDescription  5. AXPlaceholderValue  6. AXHelp
    NSString *label = nil;
    if (lbl_val.length > 0) label = lbl_val;
    else if (chrome_lbl.length > 0) label = chrome_lbl;
    else if (title.length > 0) label = title;
    else if (title_ui && title_ui != kCFNull && CFGetTypeID(title_ui) == AXUIElementGetTypeID()) {
        AXUIElementRef tui = (AXUIElementRef)title_ui;
        NSString *t2 = ax_copy_string_single(tui, kAXTitleAttribute);
        if (t2.length == 0) t2 = ax_copy_string_single(tui, kAXValueAttribute);
        if (t2.length == 0) t2 = ax_copy_string_single(tui, kAXDescriptionAttribute);
        if (t2.length > 0) label = t2;
    }
    if (label.length == 0 && desc.length > 0) label = desc;
    if (label.length == 0 && ph.length > 0) label = ph;
    if (label.length == 0 && help.length > 0) label = help;
    if (!label) label = @"";

    // Phase-2 AXValue fetch ONLY for non-secure value-bearing roles!
    // Also fetch AXValue on Mac Catalyst AXGenericElement rows that carry a label/description
    // (e.g. Stocks "Today's Open" val="10,95", "Market Cap" val="16,07 billion", news cards).
    NSString *val = @"";
    bool is_generic_kv = (role == CUA_ROLE_GENERIC) && (label.length > 0) &&
                         role_s && [role_s isEqualToString:@"AXGenericElement"];
    if (!is_secure && (is_generic_kv ||
                       role == CUA_ROLE_TEXT_FIELD || role == CUA_ROLE_STATIC_TEXT ||
                       role == CUA_ROLE_CHECKBOX || role == CUA_ROLE_SWITCH ||
                       role == CUA_ROLE_SLIDER || role == CUA_ROLE_SELECT ||
                       role == CUA_ROLE_CELL || role == CUA_ROLE_TAB)) {
        NSString *v2 = ax_copy_string_single(el, kAXValueAttribute);
        if (v2) val = v2;
    }

    // Extract children before emitting so unlabeled Mac Catalyst / SwiftUI buttons
    // (e.g. Stocks search rows where AXButton wraps an AXGenericElement carrying desc+val)
    // can hoist their child text directly onto the button label and avoid empty `@31 btn` nodes!
    CFArrayRef children_arr = NULL;
    bool release_children = false;
    bool menu_collapsed = false;
    bool child_menu_open = false;
    bool is_list_container = (!next_web && role_s &&
                              ([role_s isEqualToString:@"AXTable"] || [role_s isEqualToString:@"AXOutline"]));
    if (is_list_container && !has_query) {
        CFTypeRef vrows = NULL;
        if (AXUIElementCopyAttributeValue(el, kAXVisibleRowsAttribute, &vrows) == kAXErrorSuccess && vrows) {
            if (CFGetTypeID(vrows) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)vrows) > 0) {
                children_arr = (CFArrayRef)vrows;
                release_children = true;
            } else {
                CFRelease(vrows);
            }
        }
    }
    CFTypeRef late_children = NULL;
    if (!children_arr && children_later && !next_menu) {
        if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &late_children) != kAXErrorSuccess) late_children = NULL;
    }
    if (!children_arr && is_menu_bar) {
        // Always descend 1 level into AXMenuBar to emit top-level menu bar titles only.
        if (vn >= BAT_COUNT_FULL) {
            CFTypeRef ch = CFArrayGetValueAtIndex(vals, BAT_CHILDREN);
            if (ch && ch != kCFNull && CFGetTypeID(ch) == CFArrayGetTypeID()) {
                children_arr = (CFArrayRef)ch;
            }
        }
        if (!children_arr) {
            CFTypeRef ch = NULL;
            if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &ch) == kAXErrorSuccess && ch) {
                if (CFGetTypeID(ch) == CFArrayGetTypeID()) {
                    children_arr = (CFArrayRef)ch;
                    release_children = true;
                } else {
                    CFRelease(ch);
                }
            }
        }
    } else if (!children_arr && next_menu && !next_web) {
        // Collapse closed menus on default unfiltered reads (trycua/cua #4892):
        // never expand closed AXMenuBarItem / AXMenu / AXMenuItem submenus unless
        // AXSelected / AXExpanded / visible-open, or a search query is active.
        bool menu_open = false;
        if (is_menu_bar_item) {
            menu_open = selected || expanded;
        } else if (is_menu) {
            menu_open = parent_menu_open || selected || expanded ||
                        (has_rect && r.size.width > 1.0 && r.size.height > 1.0);
        } else {
            menu_open = selected || expanded;
        }
        if (menu_open || has_query) {
            child_menu_open = is_menu_bar_item ? menu_open : false;
            CFTypeRef ch = NULL;
            if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &ch) == kAXErrorSuccess && ch) {
                if (CFGetTypeID(ch) == CFArrayGetTypeID()) {
                    children_arr = (CFArrayRef)ch;
                    release_children = true;
                } else {
                    CFRelease(ch);
                }
            }
        } else if (is_menu_bar_item || is_menu) {
            menu_collapsed = true;
        }
    } else if (!children_arr && (late_children || vn >= BAT_COUNT_FULL)) {
        CFTypeRef ch = late_children ? late_children : CFArrayGetValueAtIndex(vals, BAT_CHILDREN);
        if (ch && ch != kCFNull && CFGetTypeID(ch) == CFArrayGetTypeID()) {
            // Closed AXPopUpButton / AXMenuButton: never expand hidden AXMenu children
            // on default unfiltered reads unless expanded/selected or query is active.
            if (is_popup_btn && !has_query && !expanded && !selected) {
                CFArrayRef raw_ch = (CFArrayRef)ch;
                if (CFArrayGetCount(raw_ch) > 0) {
                    menu_collapsed = true;
                }
            } else {
                children_arr = (CFArrayRef)ch;
            }
        }
    }

    bool skip_hoisted_children = false;
    bool is_interactive_role = (role == CUA_ROLE_BUTTON || role == CUA_ROLE_LINK ||
                                role == CUA_ROLE_ROW || role == CUA_ROLE_CELL ||
                                role == CUA_ROLE_TAB || role == CUA_ROLE_MENU_ITEM);
    if (is_interactive_role && label.length == 0 && children_arr) {
        CFIndex cn = CFArrayGetCount(children_arr);
        if (cn > 0 && cn <= 6) {
            NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:4];
            bool all_leaf_text = true;
            for (CFIndex i = 0; i < cn && i < 4; i++) {
                AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(children_arr, i);
                NSString *cr = nil, *cd = nil, *ct = nil, *cv = nil;
                ax_copy_hoist_strings(child, &cr, &cd, &ct, &cv);
                if (cr && !([cr isEqualToString:@"AXGenericElement"] || [cr isEqualToString:@"AXStaticText"] ||
                            [cr isEqualToString:@"AXHeading"] || [cr isEqualToString:@"AXImage"])) {
                    all_leaf_text = false;
                }
                if (cd.length == 0) cd = ct;
                if (cd.length > 0 && cv.length > 0 && ![cd isEqualToString:cv]) {
                    [parts addObject:[NSString stringWithFormat:@"%@ — %@", cd, cv]];
                } else if (cd.length > 0) {
                    [parts addObject:cd];
                } else if (cv.length > 0) {
                    [parts addObject:cv];
                }
            }
            if (parts.count > 0) {
                label = [parts componentsJoinedByString:@" · "];
                if (all_leaf_text) skip_hoisted_children = true;
            }
        }
    }

    // Anonymous web/group wrapper check: skip logical depth so deep Electron/Chromium
    // and Mac Catalyst (iOSContentGroup) trees don't exhaust max_depth before real controls.
    // Also treat unlabeled AXMenuBar as a transparent container so only top-level titles emit.
    bool is_wrapper = (is_menu_bar && label.length == 0) ||
                      ((role == CUA_ROLE_GENERIC) && (label.length == 0) && (val.length == 0) &&
                       (!role_s || [role_s isEqualToString:@"AXGroup"] || [role_s isEqualToString:@"AXGenericElement"] ||
                        [role_s isEqualToString:@"AXSplitGroup"] || [role_s isEqualToString:@"AXLayoutArea"]));

    bool interesting = (!is_wrapper) && ((role != CUA_ROLE_GENERIC) || (label.length > 0) || (val.length > 0));
    bool matches_query = interesting && ax_node_matches_query(ctx, role, role_s, label, val, auto_id);
    uint16_t my_idx = parent_idx;
    if (matches_query && ctx->count < node_limit && ctx->count < ctx->cap) {
        float vw = (ctx->win_rect.size.width > 1.0f) ? (float)ctx->win_rect.size.width : 1280.0f;
        float vh = (ctx->win_rect.size.height > 1.0f) ? (float)ctx->win_rect.size.height : 800.0f;

        CuaRawNode *node = &ctx->out[ctx->count];
        memset(node, 0, sizeof(*node));
        node->parent_idx = parent_idx;
        node->role = role;
        uint16_t flags = 0;
        if (enabled) flags |= CUA_FLAG_ENABLED;
        if (focused) flags |= CUA_FLAG_FOCUSED;
        if (selected) flags |= CUA_FLAG_SELECTED;
        if (expanded) flags |= CUA_FLAG_EXPANDED;
        if (is_secure) flags |= CUA_FLAG_SECURE;
        if (is_chrome) flags |= CUA_FLAG_WINDOW_CHROME;
        if (menu_collapsed) flags |= CUA_FLAG_MENU_COLLAPSED;
        if ((role == CUA_ROLE_CHECKBOX || role == CUA_ROLE_SWITCH) && ([val isEqualToString:@"1"] || [val isEqualToString:@"true"])) {
            flags |= CUA_FLAG_CHECKED;
        }
        if (role == CUA_ROLE_TEXT_FIELD) flags |= (CUA_FLAG_EDITABLE | CUA_FLAG_FOCUSABLE);
        if (role == CUA_ROLE_SCROLL_AREA) flags |= CUA_FLAG_SCROLLABLE;
        if (role == CUA_ROLE_BUTTON || role == CUA_ROLE_LINK || role == CUA_ROLE_CHECKBOX ||
            role == CUA_ROLE_SWITCH || role == CUA_ROLE_SELECT || role == CUA_ROLE_TAB ||
            role == CUA_ROLE_SLIDER || role == CUA_ROLE_DISCLOSURE) {
            flags |= CUA_FLAG_FOCUSABLE;
        }
        node->flags = flags;
        node->native_id = ax_cache_store(ctx->pid, ctx->proc_start, ctx->window_id, role, flags, is_web_area_el, is_text_area_el, el);
        if (has_rect) {
            node->x = fmaxf(0.0f, fminf(1.0f, (float)(r.origin.x - ctx->win_rect.origin.x) / vw));
            node->y = fmaxf(0.0f, fminf(1.0f, (float)(r.origin.y - ctx->win_rect.origin.y) / vh));
            node->w = fmaxf(0.0f, fminf(1.0f, (float)r.size.width / vw));
            node->h = fmaxf(0.0f, fminf(1.0f, (float)r.size.height / vh));
        }
        copy_cstr(node->label, sizeof(node->label), label);
        copy_cstr(node->value, sizeof(node->value), is_secure ? @"••••" : val);
        if (auto_id.length > 0) {
            copy_cstr(node->automation_id, sizeof(node->automation_id), auto_id);
        }
        if (role == CUA_ROLE_LINK) {
            NSString *ax_url = cf_to_url_string(url_ref);
            if (ax_url.length > 0) {
                copy_cstr(node->url, sizeof(node->url), ax_url);
            }
        }
        my_idx = (uint16_t)(ctx->count + 1);
        ctx->count++;
    }

    if (children_arr && !skip_hoisted_children) {
        CFIndex cn = CFArrayGetCount(children_arr);
        if (is_list_container && !has_query && cn > 24) cn = 24;
        int32_t next_logical = logical_depth + (is_wrapper ? 0 : 1);
        // SiblingShares: for unfiltered non-web containers with <=16 children, reserve up to 4 nodes per
        // remaining sibling so deep early lists never starve trailing Save/Cancel buttons.
        // Disabled during queried walks because non-matching nodes cost zero budget.
        bool use_shares = (!has_query && !next_web && cn > 1 && cn <= 16 && (node_limit - ctx->count) > (int32_t)cn);
        // An NSScrollView has its document and up to two scroll bars. A scroll area with many
        // children holds plain content, where a second trip per child would cost more than it saves.
        bool child_maybe_list = role == CUA_ROLE_SCROLL_AREA && !next_web && cn <= 4;
        for (CFIndex i = 0; i < cn && ctx->count < node_limit && ctx->count < ctx->cap; i++) {
            if (ctx->nodes_visited >= ctx->max_visited) break;
            if (CACurrentMediaTime() > ctx->deadline_sec) break;
            int32_t child_limit = node_limit;
            if (use_shares) {
                int32_t rem_sibs = (int32_t)(cn - 1 - i);
                int32_t reserve = rem_sibs * 4;
                if (reserve < (node_limit - ctx->count)) {
                    child_limit = node_limit - reserve;
                    if (child_limit <= ctx->count) child_limit = ctx->count + 1;
                }
            }
            AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(children_arr, i);
            ax_walk_node(ctx, child, next_logical, raw_depth + 1, my_idx, next_menu, child_menu_open, next_web, child_maybe_list, child_limit);
        }
    }
    if (release_children && children_arr) CFRelease(children_arr);
    if (late_children) CFRelease(late_children);

    CFRelease(vals);
}

static AXUIElementRef ax_find_web_area(AXUIElementRef el, int depth, double deadline);

// 64-entry O(1) AXWindow remote-token ring cache keyed by (pid, proc_start, window_id).
// Also remembers whether the window has an AXToolbar (-1=unknown, 0=none, 1=present) so
// repeated observes on non-toolbar windows skip the AXChildren + N*AXRole pre-scan.
#define CUA_AX_WIN_CACHE_CAP 64

typedef struct {
    int32_t        pid;
    uint64_t       proc_start;
    uint32_t       window_id;
    int8_t         toolbar_state;
    CFDataRef      remote_token;
    AXUIElementRef fallback_el;
} CuaAxWinCacheEntry;

static pthread_mutex_t    g_ax_win_mu = PTHREAD_MUTEX_INITIALIZER;
static CuaAxWinCacheEntry g_ax_win_cache[CUA_AX_WIN_CACHE_CAP];
static uint32_t           g_ax_win_cursor = 0;

static void ax_win_cache_store(int32_t pid, uint64_t proc_start, uint32_t window_id, AXUIElementRef win) {
    if (!win || pid <= 0 || window_id == 0 || proc_start == 0) return;
    CFDataRef rtok = cua_sl_ax_create_remote_token(win);
    AXUIElementRef fb = rtok ? NULL : (AXUIElementRef)CFRetain(win);

    pthread_mutex_lock(&g_ax_win_mu);
    int slot = -1;
    for (int i = 0; i < CUA_AX_WIN_CACHE_CAP; i++) {
        if (g_ax_win_cache[i].pid == pid && g_ax_win_cache[i].proc_start == proc_start && g_ax_win_cache[i].window_id == window_id) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        slot = (int)(g_ax_win_cursor++ % CUA_AX_WIN_CACHE_CAP);
    }
    if (g_ax_win_cache[slot].remote_token) CFRelease(g_ax_win_cache[slot].remote_token);
    if (g_ax_win_cache[slot].fallback_el)  CFRelease(g_ax_win_cache[slot].fallback_el);
    g_ax_win_cache[slot].pid = pid;
    g_ax_win_cache[slot].proc_start = proc_start;
    g_ax_win_cache[slot].window_id = window_id;
    g_ax_win_cache[slot].toolbar_state = -1;
    g_ax_win_cache[slot].remote_token = rtok;
    g_ax_win_cache[slot].fallback_el = fb;
    pthread_mutex_unlock(&g_ax_win_mu);
}

static void ax_win_cache_set_toolbar_state(int32_t pid, uint64_t proc_start, uint32_t window_id, int8_t state) {
    if (pid <= 0 || window_id == 0 || proc_start == 0) return;
    pthread_mutex_lock(&g_ax_win_mu);
    for (int i = 0; i < CUA_AX_WIN_CACHE_CAP; i++) {
        if (g_ax_win_cache[i].pid == pid && g_ax_win_cache[i].proc_start == proc_start && g_ax_win_cache[i].window_id == window_id) {
            g_ax_win_cache[i].toolbar_state = state;
            break;
        }
    }
    pthread_mutex_unlock(&g_ax_win_mu);
}

static AXUIElementRef ax_win_cache_lookup(int32_t pid, uint64_t proc_start, uint32_t window_id, int8_t *out_toolbar_state) {
    if (out_toolbar_state) *out_toolbar_state = -1;
    if (pid <= 0 || window_id == 0 || proc_start == 0) return NULL;
    CFDataRef rtok = NULL;
    AXUIElementRef fb = NULL;
    int8_t tb_state = -1;
    int hit_idx = -1;

    pthread_mutex_lock(&g_ax_win_mu);
    for (int i = 0; i < CUA_AX_WIN_CACHE_CAP; i++) {
        if (g_ax_win_cache[i].pid == pid && g_ax_win_cache[i].proc_start == proc_start && g_ax_win_cache[i].window_id == window_id) {
            hit_idx = i;
            tb_state = g_ax_win_cache[i].toolbar_state;
            if (g_ax_win_cache[i].remote_token) rtok = (CFDataRef)CFRetain(g_ax_win_cache[i].remote_token);
            if (g_ax_win_cache[i].fallback_el)  fb   = (AXUIElementRef)CFRetain(g_ax_win_cache[i].fallback_el);
            break;
        }
    }
    pthread_mutex_unlock(&g_ax_win_mu);

    if (hit_idx < 0) return NULL;

    AXUIElementRef w = NULL;
    if (rtok) {
        w = cua_sl_ax_from_remote_token(rtok);
        CFRelease(rtok);
    }
    if (!w && fb) {
        w = fb;
        fb = NULL;
    }
    if (fb) CFRelease(fb);
    if (w) {
        AXUIElementSetMessagingTimeout(w, 0.10f);
        CGWindowID wid = 0;
        if (cua_sl_ax_get_window(w, &wid) && wid == window_id) {
            AXUIElementSetMessagingTimeout(w, 0.0f);
            if (out_toolbar_state) *out_toolbar_state = tb_state;
            return w; // +1 retained
        }
        CFRelease(w);
    }

    // Stale entry: evict cleanly.
    pthread_mutex_lock(&g_ax_win_mu);
    if (g_ax_win_cache[hit_idx].pid == pid && g_ax_win_cache[hit_idx].proc_start == proc_start && g_ax_win_cache[hit_idx].window_id == window_id) {
        if (g_ax_win_cache[hit_idx].remote_token) { CFRelease(g_ax_win_cache[hit_idx].remote_token); g_ax_win_cache[hit_idx].remote_token = NULL; }
        if (g_ax_win_cache[hit_idx].fallback_el)  { CFRelease(g_ax_win_cache[hit_idx].fallback_el);  g_ax_win_cache[hit_idx].fallback_el = NULL; }
        g_ax_win_cache[hit_idx].pid = 0;
        g_ax_win_cache[hit_idx].window_id = 0;
    }
    pthread_mutex_unlock(&g_ax_win_mu);
    return NULL;
}

// Per-(pid, proc_start) Chromium/Electron AX enablement cache (avoids PID reuse & avoids
// the old 250ms unconditional stall on native AppKit/SwiftUI apps), plus a restoration list
// so flags we flipped on (AXEnhancedUserInterface / AXManualAccessibility) are turned back
// off on exit without disturbing flags already enabled by VoiceOver or assistive tools.
#define CUA_AX_ENABLED_CAP 64
typedef struct { int32_t pid; uint64_t start; } CuaAxEnabledEntry;
typedef struct { int32_t pid; uint64_t start; char flag[32]; } CuaAxWokenEntry;
static pthread_mutex_t   g_ax_en_mu = PTHREAD_MUTEX_INITIALIZER;
static CuaAxEnabledEntry g_ax_enabled[CUA_AX_ENABLED_CAP];
static uint32_t          g_ax_en_next = 0;
static CuaAxWokenEntry   g_ax_woken[CUA_AX_ENABLED_CAP];
static uint32_t          g_ax_woken_n = 0;
static bool              g_ax_atexit_registered = false;

static bool ax_bool_attr_is_true(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return false;
    bool on = (CFGetTypeID(val) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)val));
    CFRelease(val);
    return on;
}

void cua_hal_restore_web_ax(void) {
    CuaAxWokenEntry local[CUA_AX_ENABLED_CAP];
    uint32_t n = 0;
    pthread_mutex_lock(&g_ax_en_mu);
    n = g_ax_woken_n;
    if (n > 0) {
        memcpy(local, g_ax_woken, n * sizeof(CuaAxWokenEntry));
        g_ax_woken_n = 0;
    }
    pthread_mutex_unlock(&g_ax_en_mu);
    if (n == 0) return;

    @autoreleasepool {
        for (uint32_t i = 0; i < n; i++) {
            if (local[i].pid <= 0 || !local[i].flag[0]) continue;
            // Verify the PID was not recycled for a different process.
            if (local[i].start != 0 && cua_sl_proc_start_token(local[i].pid) != local[i].start) continue;
            AXUIElementRef app = AXUIElementCreateApplication(local[i].pid);
            if (!app) continue;
            AXUIElementSetMessagingTimeout(app, 0.15f);
            CFStringRef attr = CFStringCreateWithCString(kCFAllocatorDefault, local[i].flag, kCFStringEncodingUTF8);
            if (attr) {
                (void)AXUIElementSetAttributeValue(app, attr, kCFBooleanFalse);
                CFRelease(attr);
            }
            CFRelease(app);
        }
    }
}

static void cua_ax_record_woken(int32_t pid, uint64_t proc_start, const char *flag_name) {
    if (pid <= 0 || !flag_name || !flag_name[0]) return;
    bool need_atexit = false;
    pthread_mutex_lock(&g_ax_en_mu);
    for (uint32_t i = 0; i < g_ax_woken_n; i++) {
        if (g_ax_woken[i].pid == pid && g_ax_woken[i].start == proc_start && strcmp(g_ax_woken[i].flag, flag_name) == 0) {
            pthread_mutex_unlock(&g_ax_en_mu);
            return;
        }
    }
    if (g_ax_woken_n < CUA_AX_ENABLED_CAP) {
        CuaAxWokenEntry *e = &g_ax_woken[g_ax_woken_n++];
        e->pid = pid;
        e->start = proc_start;
        strlcpy(e->flag, flag_name, sizeof(e->flag));
    }
    if (!g_ax_atexit_registered) {
        g_ax_atexit_registered = true;
        need_atexit = true;
    }
    pthread_mutex_unlock(&g_ax_en_mu);
    if (need_atexit) atexit(cua_hal_restore_web_ax);
}

static AXUIElementRef ax_find_web_area(AXUIElementRef el, int depth, double deadline);

static void cua_ax_poll_web_area(AXUIElementRef app) {
    // Bounded AXWebArea poll in 5ms slices (up to 40ms) instead of blind 40ms sleep.
    double poll_end = CACurrentMediaTime() + 0.040;
    while (CACurrentMediaTime() < poll_end) {
        CFTypeRef fw = NULL;
        AXUIElementRef probe_root = app;
        if (AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &fw) == kAXErrorSuccess && fw) {
            probe_root = (AXUIElementRef)fw;
        } else if (AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute, &fw) == kAXErrorSuccess && fw) {
            probe_root = (AXUIElementRef)fw;
        }
        AXUIElementRef web = ax_find_web_area(probe_root, 0, CACurrentMediaTime() + 0.008);
        if (fw) CFRelease(fw);
        if (web) {
            CFRelease(web);
            break;
        }
        usleep(5 * 1000);
    }
}

static void cua_ax_enable_web_tree_if_needed(
    AXUIElementRef app,
    int32_t pid,
    uint64_t proc_start,
    bool is_chromium,
    bool is_iwork_or_excel,
    bool is_gecko
) {
    pthread_mutex_lock(&g_ax_en_mu);
    for (uint32_t i = 0; i < CUA_AX_ENABLED_CAP; i++) {
        if (g_ax_enabled[i].pid == pid && g_ax_enabled[i].start == proc_start) {
            pthread_mutex_unlock(&g_ax_en_mu);
            return;
        }
    }
    g_ax_enabled[g_ax_en_next++ % CUA_AX_ENABLED_CAP] = (CuaAxEnabledEntry){ pid, proc_start };
    pthread_mutex_unlock(&g_ax_en_mu);

    if (!is_chromium && !is_iwork_or_excel && !is_gecko) {
        return; // Native AppKit/SwiftUI apps need zero web-AX activation and zero stall!
    }

    AXUIElementSetMessagingTimeout(app, 0.25f);
    if (is_iwork_or_excel || is_gecko) {
        // Apple iWork, Excel, and Mozilla Gecko (Firefox/Zen/Zotero) lazily expose
        // their full AX tree only after AXEnhancedUserInterface is enabled.
        // Never record/restore if already on (e.g. VoiceOver).
        if (ax_bool_attr_is_true(app, CFSTR("AXEnhancedUserInterface"))) return;
        AXError err = AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
        if (err == kAXErrorSuccess || ax_bool_attr_is_true(app, CFSTR("AXEnhancedUserInterface"))) {
            cua_ax_record_woken(pid, proc_start, "AXEnhancedUserInterface");
            usleep(is_gecko ? (80 * 1000) : (50 * 1000));
        }
        return;
    }
    if (ax_bool_attr_is_true(app, CFSTR("AXManualAccessibility")) ||
        ax_bool_attr_is_true(app, CFSTR("AXEnhancedUserInterface"))) {
        return; // Already enabled externally (e.g. VoiceOver): leave untouched.
    }
    AXError err = AXUIElementSetAttributeValue(app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
    if (err == kAXErrorSuccess) {
        cua_ax_record_woken(pid, proc_start, "AXManualAccessibility");
        cua_ax_poll_web_area(app);
        return;
    }
    err = AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
    // Chrome can return an error even while turning AXEnhancedUserInterface on.
    if (err == kAXErrorSuccess || ax_bool_attr_is_true(app, CFSTR("AXEnhancedUserInterface"))) {
        cua_ax_record_woken(pid, proc_start, "AXEnhancedUserInterface");
        cua_ax_poll_web_area(app);
    }
}

static AXUIElementRef ax_find_web_area(AXUIElementRef el, int depth, double deadline) {
    if (!el || depth > 16 || CACurrentMediaTime() > deadline) return NULL;
    AXUIElementSetMessagingTimeout(el, 0.08f);
    CFTypeRef role = NULL;
    bool can_descend = false;
    if (AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &role) == kAXErrorSuccess && role) {
        if (CFGetTypeID(role) == CFStringGetTypeID()) {
            if (CFEqual(role, CFSTR("AXWebArea"))) {
                CFRelease(role);
                CFRetain(el);
                return el;
            }
            // Only descend into structural containers where an AXWebArea can actually live;
            // never walk AXTable / AXOutline / AXList / AXToolbar / AXMenuBar (e.g. Mail's 10k-row message list!).
            can_descend = CFEqual(role, CFSTR("AXWindow")) || CFEqual(role, CFSTR("AXSheet")) ||
                          CFEqual(role, CFSTR("AXDrawer")) || CFEqual(role, CFSTR("AXSplitGroup")) ||
                          CFEqual(role, CFSTR("AXGroup")) || CFEqual(role, CFSTR("AXScrollArea")) ||
                          CFEqual(role, CFSTR("AXTabGroup")) || CFEqual(role, CFSTR("AXLayoutArea")) ||
                          CFEqual(role, CFSTR("AXApplication"));
        }
        CFRelease(role);
    }
    if (!can_descend) return NULL;
    CFTypeRef children = NULL;
    AXUIElementRef found = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &children) == kAXErrorSuccess && children) {
        if (CFGetTypeID(children) == CFArrayGetTypeID()) {
            CFArrayRef arr = (CFArrayRef)children;
            CFIndex n = CFArrayGetCount(arr);
            if (n > 24) n = 24;
            for (CFIndex i = 0; i < n && !found; i++) {
                found = ax_find_web_area((AXUIElementRef)CFArrayGetValueAtIndex(arr, i), depth + 1, deadline);
            }
        }
        CFRelease(children);
    }
    return found;
}

// Finds the AXWindow matching `window_id` via O(1) remote-token cache first, then
// scanning all AXWindows IDs before AXSheets, AXChildren, and off-Space 'coco' recovery.
static AXUIElementRef ax_window_for_id_ex(AXUIElementRef app, int32_t pid, uint64_t proc_start, uint32_t window_id, int8_t *out_toolbar_state) {
    if (out_toolbar_state) *out_toolbar_state = -1;
    if (!app || window_id == 0) return NULL;

    uint64_t pstart = (proc_start != 0) ? proc_start : cua_sl_proc_start_token(pid);
    AXUIElementRef cached = ax_win_cache_lookup(pid, pstart, window_id, out_toolbar_state);
    if (cached) return cached;

    AXUIElementSetMessagingTimeout(app, 0.4f);
    CFStringRef lists[2] = { kAXWindowsAttribute, kAXChildrenAttribute };
    for (int li = 0; li < 2; li++) {
        CFTypeRef wins = NULL;
        if (AXUIElementCopyAttributeValue(app, lists[li], &wins) != kAXErrorSuccess || !wins) continue;
        AXUIElementRef found = NULL;
        if (CFGetTypeID(wins) == CFArrayGetTypeID()) {
            CFArrayRef arr = (CFArrayRef)wins;
            CFIndex n = CFArrayGetCount(arr);
            // Pass 1: check ALL top-level window IDs first (avoids AXSheets IPCs for regular windows!).
            for (CFIndex i = 0; i < n; i++) {
                AXUIElementRef w = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
                CGWindowID wid = 0;
                if (cua_sl_ax_get_window(w, &wid) && wid == window_id) {
                    found = (AXUIElementRef)CFRetain(w);
                    break;
                }
            }
            // Pass 2: only fetch AXSheets if no top-level window matched.
            if (!found) {
                for (CFIndex i = 0; i < n && !found; i++) {
                    AXUIElementRef w = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
                    CFTypeRef sheets = NULL;
                    if (AXUIElementCopyAttributeValue(w, CFSTR("AXSheets"), &sheets) == kAXErrorSuccess && sheets) {
                        if (CFGetTypeID(sheets) == CFArrayGetTypeID()) {
                            CFArrayRef sarr = (CFArrayRef)sheets;
                            for (CFIndex j = 0; j < CFArrayGetCount(sarr); j++) {
                                AXUIElementRef sh = (AXUIElementRef)CFArrayGetValueAtIndex(sarr, j);
                                CGWindowID swid = 0;
                                if (cua_sl_ax_get_window(sh, &swid) && swid == window_id) {
                                    found = (AXUIElementRef)CFRetain(sh);
                                    break;
                                }
                            }
                        }
                        CFRelease(sheets);
                    }
                }
            }
        }
        CFRelease(wins);
        if (found) {
            ax_win_cache_store(pid, pstart, window_id, found);
            return found;
        }
    }
    // Check single-window attributes (AXMainWindow / AXFocusedWindow), which macOS may still
    // expose even when AXWindows omits windows on another Space.
    CFStringRef singles[2] = { kAXMainWindowAttribute, kAXFocusedWindowAttribute };
    for (int si = 0; si < 2; si++) {
        CFTypeRef sw = NULL;
        if (AXUIElementCopyAttributeValue(app, singles[si], &sw) == kAXErrorSuccess && sw) {
            CGWindowID wid = 0;
            if (cua_sl_ax_get_window((AXUIElementRef)sw, &wid) && wid == window_id) {
                ax_win_cache_store(pid, pstart, window_id, (AXUIElementRef)sw);
                return (AXUIElementRef)sw; // already +1 retained
            }
            CFRelease(sw);
        }
    }
    // Off-Space fallback: recover AXWindow via 20-byte 'coco' remote token without switching Spaces!
    if (cua_sl_is_window_off_space(window_id)) {
        AXUIElementRef off = cua_sl_find_off_space_ax_window(pid, window_id);
        if (off) ax_win_cache_store(pid, pstart, window_id, off);
        return off;
    }
    return NULL;
}

static AXUIElementRef ax_window_for_id(AXUIElementRef app, int32_t pid, uint32_t window_id) {
    return ax_window_for_id_ex(app, pid, 0, window_id, NULL);
}

int32_t cua_hal_read_ax_tree_ex(
    int32_t pid,
    uint32_t window_id,
    CuaRawNode *out,
    int32_t cap,
    int32_t max_depth,
    int32_t timeout_ms,
    const char *query
) {
    if (!out || cap <= 0 || pid <= 0 || !AXIsProcessTrusted()) return 0;
    init_batch_attr_arrays();
    @autoreleasepool {
        AXUIElementRef app = AXUIElementCreateApplication(pid);
        if (!app) return 0;
        uint64_t proc_start = cua_sl_proc_start_token(pid);
        bool is_chromium = false, is_web_host = false, is_iwork_or_excel = false, is_gecko = false;
        (void)cua_sl_get_pid_meta(pid, proc_start, NULL, NULL, 0, &is_chromium, &is_web_host, &is_iwork_or_excel, &is_gecko, NULL, NULL);
        cua_ax_enable_web_tree_if_needed(app, pid, proc_start, is_chromium, is_iwork_or_excel, is_gecko);

        CGRect win_rect = CGRectMake(0, 0, 1280, 800);
        cua_window_bounds(window_id, &win_rect);

        AXUIElementRef root = app;
        CFTypeRef win_ref = NULL;
        int8_t cached_toolbar_state = -1;
        AXUIElementRef exact = ax_window_for_id_ex(app, pid, proc_start, window_id, &cached_toolbar_state);
        if (exact) {
            win_ref = exact;
            root = exact;
        } else if (window_id != 0 && AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &win_ref) == kAXErrorSuccess && win_ref) {
            root = (AXUIElementRef)win_ref;
        } else if (window_id != 0 && AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute, &win_ref) == kAXErrorSuccess && win_ref) {
            root = (AXUIElementRef)win_ref;
        }

        // Only run the separate AXWebArea pre-walk on known web/webview hosts (Chromium,
        // Electron, WebKit, Safari, Gecko, Mail, Notes, HelpViewer, etc.). Native AppKit
        // apps skip it completely (ax_walk_node still handles any inline AXWebArea!).
        AXUIElementRef web = NULL;
        if (is_web_host) {
            double web_dl = CACurrentMediaTime() + 0.05;
            web = ax_find_web_area(root, 0, web_dl);
        }

        AxWalkCtx ctx;
        memset(&ctx, 0, sizeof(ctx));
        ctx.pid = pid;
        ctx.proc_start = proc_start;
        ctx.window_id = window_id;
        ctx.skip = NULL;
        ctx.skip2 = NULL;
        ctx.skip3 = NULL;
        ctx.win_rect = win_rect;
        ctx.out = out;
        ctx.cap = cap;
        ctx.count = 0;
        ctx.max_depth = (max_depth > 0) ? max_depth : 18;
        ctx.deadline_sec = CACurrentMediaTime() + ((timeout_ms > 0 ? timeout_ms : 350) / 1000.0);
        ctx.query_term_count = cua_ax_parse_query(query, ctx.query_terms, ctx.query_non_ascii);
        bool has_query = (ctx.query_term_count > 0);
        ctx.nodes_visited = 0;
        ctx.max_visited = has_query ? 8192 : 2048;

        // Walk attached modal AXSheet (e.g. Save / Print / Alert sheet) FIRST so its buttons
        // ("Delete", "Don't Save", "Cancel", "Save") are never starved by large document trees.
        AXUIElementRef sheet = NULL;
        if (root) {
            CFTypeRef sheets = NULL;
            if (AXUIElementCopyAttributeValue(root, CFSTR("AXSheets"), &sheets) == kAXErrorSuccess && sheets) {
                if (CFGetTypeID(sheets) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)sheets) > 0) {
                    sheet = (AXUIElementRef)CFRetain(CFArrayGetValueAtIndex((CFArrayRef)sheets, 0));
                }
                CFRelease(sheets);
            }
        }
        if (sheet) {
            int32_t sh_limit = has_query ? cap : ((cap > 64) ? 48 : (cap / 2));
            ax_walk_node(&ctx, sheet, 0, 0, 0, false, false, false, false, sh_limit);
            ctx.skip3 = sheet;
        }

        // Native AppKit windows (Mail, Notes, Finder): walk direct AXToolbar FIRST (<= 28 nodes)
        // so primary actions (New Message, Reply, Send, Attach, Search) are never starved by long lists!
        // Skip the toolbar pre-scan completely when the AXWindow cache already knows this window has no toolbar.
        AXUIElementRef toolbar = NULL;
        if (!is_chromium && root && cached_toolbar_state != 0) {
            CFTypeRef rch = NULL;
            if (AXUIElementCopyAttributeValue(root, kAXChildrenAttribute, &rch) == kAXErrorSuccess && rch) {
                if (CFGetTypeID(rch) == CFArrayGetTypeID()) {
                    CFArrayRef arr = (CFArrayRef)rch;
                    for (CFIndex i = 0; i < CFArrayGetCount(arr) && i < 24; i++) {
                        AXUIElementRef c = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
                        NSString *cr = ax_copy_string_single(c, kAXRoleAttribute);
                        if (cr && [cr isEqualToString:@"AXToolbar"]) {
                            toolbar = (AXUIElementRef)CFRetain(c);
                            break;
                        }
                    }
                }
                CFRelease(rch);
            }
            if (exact && cached_toolbar_state == -1) {
                ax_win_cache_set_toolbar_state(pid, proc_start, window_id, toolbar ? 1 : 0);
            }
        }
        if (toolbar) {
            int32_t tb_limit = has_query ? cap : ((cap > 36) ? 28 : (cap / 2));
            ax_walk_node(&ctx, toolbar, 0, 0, 0, false, false, false, false, tb_limit);
            ctx.skip2 = toolbar;
        }

        // Walk AXWebArea next, reserving room for native headers/sidebar/message list.
        if (web) {
            if (is_chromium) {
                AXUIElementRef hit = NULL;
                float cx = (float)(win_rect.origin.x + win_rect.size.width * 0.5);
                float cy = (float)(win_rect.origin.y + win_rect.size.height * 0.5);
                if (AXUIElementCopyElementAtPosition(app, cx, cy, &hit) == kAXErrorSuccess && hit) {
                    CFRelease(hit);
                }
            }
            int32_t web_limit = has_query ? cap : (is_chromium ? (cap > 24 ? cap - 16 : cap) : (cap > 80 ? (ctx.count + (cap - ctx.count) / 2) : cap));
            ax_walk_node(&ctx, web, 0, 0, 0, false, false, true, false, web_limit);
            ctx.skip = web;
        }
        ax_walk_node(&ctx, root, 0, 0, 0, false, false, false, false, cap);
        // If a Chromium/CEF/Electron/Gecko app only exposed window chrome (<= 4 nodes)
        // on an unfiltered read, its WebView was likely still mounting during cold launch;
        // evict it from g_ax_enabled so the next observe re-triggers AXManualAccessibility.
        if (!has_query && ctx.count <= 4) {
            pthread_mutex_lock(&g_ax_en_mu);
            for (uint32_t i = 0; i < CUA_AX_ENABLED_CAP; i++) {
                if (g_ax_enabled[i].pid == pid && g_ax_enabled[i].start == proc_start) {
                    g_ax_enabled[i].pid = 0;
                    g_ax_enabled[i].start = 0;
                }
            }
            pthread_mutex_unlock(&g_ax_en_mu);
        }
        if (web) CFRelease(web);
        if (toolbar) CFRelease(toolbar);
        if (sheet) CFRelease(sheet);

        if (win_ref) CFRelease(win_ref);
        CFRelease(app);
        return ctx.count;
    }
}

int32_t cua_hal_read_ax_tree(
    int32_t pid,
    uint32_t window_id,
    CuaRawNode *out,
    int32_t cap,
    int32_t max_depth,
    int32_t timeout_ms
) {
    return cua_hal_read_ax_tree_ex(pid, window_id, out, cap, max_depth, timeout_ms, NULL);
}

// ── Legacy AX Wrappers + New Verified AX Action Ladders ──────────────────────

bool cua_hal_ax_press(int32_t pid, uint64_t native_id) {
    bool stale = false;
    AXUIElementRef el = ax_cache_resolve(pid, native_id, NULL, &stale);
    if (!el) return false;
    AXUIElementSetMessagingTimeout(el, 0.5f);
    bool ok = AXUIElementPerformAction(el, kAXPressAction) == kAXErrorSuccess;
    CFRelease(el);
    return ok;
}

bool cua_hal_ax_set_value(int32_t pid, uint64_t native_id, const char *value) {
    if (!value) return false;
    bool stale = false;
    AXUIElementRef el = ax_cache_resolve(pid, native_id, NULL, &stale);
    if (!el) return false;
    @autoreleasepool {
        NSString *ns = [NSString stringWithUTF8String:value];
        if (!ns) { CFRelease(el); return false; }
        AXUIElementSetMessagingTimeout(el, 0.5f);
        AXError err = AXUIElementSetAttributeValue(el, kAXValueAttribute, (__bridge CFTypeRef)ns);
        CFRelease(el);
        return err == kAXErrorSuccess;
    }
}

// Lightweight pre/post EffectWitness for AX mutations.
typedef struct {
    NSString *val;
    bool      selected;
    bool      expanded;
    bool      focused;
} CuaAxWitness;

static CuaAxWitness ax_capture_witness(AXUIElementRef el) {
    CuaAxWitness w;
    w.val = ax_copy_string_single(el, kAXValueAttribute) ?: @"";
    CFTypeRef ref = NULL;
    w.selected = (AXUIElementCopyAttributeValue(el, kAXSelectedAttribute, &ref) == kAXErrorSuccess && ref) ? (cf_to_bool(ref, false)) : false;
    if (ref) { CFRelease(ref); ref = NULL; }
    w.expanded = (AXUIElementCopyAttributeValue(el, kAXExpandedAttribute, &ref) == kAXErrorSuccess && ref) ? (cf_to_bool(ref, false)) : false;
    if (ref) { CFRelease(ref); ref = NULL; }
    w.focused  = (AXUIElementCopyAttributeValue(el, kAXFocusedAttribute, &ref) == kAXErrorSuccess && ref) ? (cf_to_bool(ref, false)) : false;
    if (ref) { CFRelease(ref); ref = NULL; }
    return w;
}

static bool ax_witness_changed(CuaAxWitness a, CuaAxWitness b) {
    return a.selected != b.selected || a.expanded != b.expanded || a.focused != b.focused || ![a.val isEqualToString:b.val];
}

int32_t cua_hal_ax_click(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    bool is_right,
    bool is_double,
    char *method_out,
    int32_t method_cap
) {
    (void)window_id;
    copy_lit(method_out, method_cap, "");
    if (cua_hal_is_security_prompt_pid(pid)) {
        copy_lit(method_out, method_cap, "security_prompt_refused");
        return CUA_ACT_POLICY_REFUSED;
    }
    bool stale = false;
    uint8_t role = CUA_ROLE_GENERIC;
    AXUIElementRef el = ax_cache_resolve(pid, native_id, &role, &stale);
    if (!el) return stale ? CUA_ACT_STALE_REF : CUA_ACT_FAILED;

    @autoreleasepool {
        AXUIElementSetMessagingTimeout(el, 0.5f);

        if (is_right) {
            if (ax_advertises_action(el, kAXShowMenuAction) &&
                AXUIElementPerformAction(el, kAXShowMenuAction) == kAXErrorSuccess) {
                copy_lit(method_out, method_cap, "ax_show_menu");
                CFRelease(el);
                return CUA_ACT_OK_UNVERIFIED;
            }
            CFRelease(el);
            return CUA_ACT_FAILED;
        }

        // Double click on selectable rows/cells: prefer AXOpen if advertised!
        if (is_double) {
            if (ax_advertises_action(el, CFSTR("AXOpen")) &&
                AXUIElementPerformAction(el, CFSTR("AXOpen")) == kAXErrorSuccess) {
                copy_lit(method_out, method_cap, "ax_open");
                CFRelease(el);
                return CUA_ACT_OK_UNVERIFIED;
            }
            CFRelease(el);
            return CUA_ACT_FAILED;
        }

        // Rung 1: AXPress. For standard pressable roles (button/link/menu item/tab), invoke
        // AXPress directly without an extra AXUIElementCopyActionNames IPC; for disclosure/toggle
        // roles where -25205 happens, check advertised + capture EffectWitness cleanly.
        bool direct_press = (role == CUA_ROLE_BUTTON || role == CUA_ROLE_LINK ||
                             role == CUA_ROLE_MENU_ITEM || role == CUA_ROLE_TAB);
        bool can_press = direct_press || ax_advertises_action(el, kAXPressAction);
        if (can_press) {
            // Only capture pre-witness cheaply for disclosure/toggle roles where -25205 happens.
            bool may_ambig = (role == CUA_ROLE_DISCLOSURE || role == CUA_ROLE_CHECKBOX || role == CUA_ROLE_SWITCH);
            CuaAxWitness pre = may_ambig ? ax_capture_witness(el) : (CuaAxWitness){ @"", false, false, false };
            AXError perr = AXUIElementPerformAction(el, kAXPressAction);
            if (perr == kAXErrorSuccess) {
                copy_lit(method_out, method_cap, "ax_press");
                CFRelease(el);
                return CUA_ACT_OK_VERIFIED;
            }
            if (perr == kAXErrorCannotComplete) {
                // Press was delivered to a live element (action list succeeded above), but the
                // app blocked its run loop (typically opening a modal dialog/sheet). Falling
                // back to a background mouse click would activate the button twice.
                copy_lit(method_out, method_cap, "ax_press_modal");
                CFRelease(el);
                return CUA_ACT_OK_UNVERIFIED;
            }
            if (may_ambig && (perr == kAXErrorAttributeUnsupported || perr == kAXErrorNoValue)) {
                usleep(20 * 1000);
                CuaAxWitness post = ax_capture_witness(el);
                if (ax_witness_changed(pre, post)) {
                    copy_lit(method_out, method_cap, "ax_press_witnessed");
                    CFRelease(el);
                    return CUA_ACT_OK_VERIFIED;
                }
            }
        }

        // Rung 2: Selectable row/cell -> AXSelected = true (don't call AXOpen on single click!).
        if (role == CUA_ROLE_ROW || role == CUA_ROLE_CELL) {
            if (AXUIElementSetAttributeValue(el, kAXSelectedAttribute, kCFBooleanTrue) == kAXErrorSuccess) {
                copy_lit(method_out, method_cap, "ax_select_row");
                CFRelease(el);
                return CUA_ACT_OK_VERIFIED;
            }
            // Activate descendant (Finder sidebar AXOutlineRow -> child AXCell/AXButton).
            CFTypeRef ch = NULL;
            if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &ch) == kAXErrorSuccess && ch) {
                if (CFGetTypeID(ch) == CFArrayGetTypeID()) {
                    CFArrayRef arr = (CFArrayRef)ch;
                    CFIndex cn = CFArrayGetCount(arr);
                    for (CFIndex i = 0; i < cn && i < 4; i++) {
                        AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
                        if (ax_advertises_action(child, kAXPressAction) &&
                            AXUIElementPerformAction(child, kAXPressAction) == kAXErrorSuccess) {
                            copy_lit(method_out, method_cap, "ax_descendant_press");
                            CFRelease(ch);
                            CFRelease(el);
                            return CUA_ACT_OK_UNVERIFIED;
                        }
                    }
                }
                CFRelease(ch);
            }
        }

        // Rung 3: AXConfirm (for non-text controls).
        if (role != CUA_ROLE_TEXT_FIELD && ax_advertises_action(el, kAXConfirmAction) &&
            AXUIElementPerformAction(el, kAXConfirmAction) == kAXErrorSuccess) {
            copy_lit(method_out, method_cap, "ax_confirm");
            CFRelease(el);
            return CUA_ACT_OK_UNVERIFIED;
        }

        CFRelease(el);
        return CUA_ACT_FAILED;
    }
}

int32_t cua_hal_ax_set_value_verified(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *value,
    bool clear_only,
    char *method_out,
    int32_t method_cap
) {
    (void)window_id;
    copy_lit(method_out, method_cap, "");
    if (cua_hal_is_security_prompt_pid(pid)) {
        copy_lit(method_out, method_cap, "security_prompt_refused");
        return CUA_ACT_POLICY_REFUSED;
    }
    if (cua_hal_pid_protects_typing(pid)) {
        copy_lit(method_out, method_cap, "secure_input_refused");
        return CUA_ACT_POLICY_REFUSED;
    }
    bool stale = false;
    uint8_t role = CUA_ROLE_GENERIC;
    uint16_t flags = 0;
    bool is_web_area = false;
    bool is_text_area = false;
    AXUIElementRef el = ax_cache_resolve_ex(pid, native_id, &role, &flags, &is_web_area, &is_text_area, &stale);
    if (!el) return stale ? CUA_ACT_STALE_REF : CUA_ACT_FAILED;

    @autoreleasepool {
        // Guard 1: Refuse Finder AXFilename fields (mutates UI display without renaming on disk).
        // Skip the extra AXFilename IPC for non-Finder processes.
        if (cua_sl_pid_is_finder(pid)) {
            CFTypeRef fname = NULL;
            if (AXUIElementCopyAttributeValue(el, CFSTR("AXFilename"), &fname) == kAXErrorSuccess && fname) {
                CFRelease(fname);
                CFRelease(el);
                copy_lit(method_out, method_cap, "ax_filename_refused");
                return CUA_ACT_POLICY_REFUSED;
            }
        }
        // Guard 2: Never write AXValue on AXTabButton (crashes Chromium).
        if (role == CUA_ROLE_TAB) {
            CFRelease(el);
            return CUA_ACT_FAILED;
        }

        NSString *want = (!clear_only && value) ? [NSString stringWithUTF8String:value] : @"";
        if (!want) { CFRelease(el); return CUA_ACT_FAILED; }

        AXUIElementSetMessagingTimeout(el, 0.5f);

        // Numeric slider/stepper support: AXSlider expects CFNumberRef, not NSString.
        if (role == CUA_ROLE_SLIDER && !clear_only && value && value[0]) {
            char *endp = NULL;
            double dval = strtod(value, &endp);
            if (endp && endp != value) {
                NSNumber *num = @(dval);
                AXError err = AXUIElementSetAttributeValue(el, kAXValueAttribute, (__bridge CFTypeRef)num);
                if (err == kAXErrorSuccess) {
                    static const useconds_t kBackoffUs[4] = { 0, 3000, 6000, 10000 };
                    for (int tries = 0; tries < 4; tries++) {
                        if (kBackoffUs[tries] > 0) usleep(kBackoffUs[tries]);
                        CFTypeRef rval = NULL;
                        AXError rerr = AXUIElementCopyAttributeValue(el, kAXValueAttribute, &rval);
                        if (rerr == kAXErrorAttributeUnsupported || rerr == kAXErrorCannotComplete) {
                            if (rval) CFRelease(rval);
                            break;
                        }
                        NSString *live = (rerr == kAXErrorSuccess && rval) ? (cf_to_nsstring(rval) ?: @"") : @"";
                        if (rval) CFRelease(rval);
                        if (fabs(live.doubleValue - dval) <= 0.05) {
                            copy_lit(method_out, method_cap, "ax_set_slider");
                            CFRelease(el);
                            return CUA_ACT_OK_VERIFIED;
                        }
                    }
                    copy_lit(method_out, method_cap, "ax_set_slider");
                    CFRelease(el);
                    return CUA_ACT_OK_UNVERIFIED;
                }
            }
        }

        // Checkbox / Switch desired-state setting ("true"/"1"/"on" vs "false"/"0"/"off").
        if ((role == CUA_ROLE_CHECKBOX || role == CUA_ROLE_SWITCH) && !clear_only && value && value[0]) {
            NSString *lw = want.lowercaseString;
            int want_b = -1;
            if ([lw isEqualToString:@"1"] || [lw isEqualToString:@"true"] || [lw isEqualToString:@"on"] || [lw isEqualToString:@"yes"]) want_b = 1;
            else if ([lw isEqualToString:@"0"] || [lw isEqualToString:@"false"] || [lw isEqualToString:@"off"] || [lw isEqualToString:@"no"]) want_b = 0;
            if (want_b >= 0) {
                NSString *cur = ax_copy_string_single(el, kAXValueAttribute) ?: @"0";
                int cur_b = (cur.intValue != 0 || [cur.lowercaseString isEqualToString:@"true"]) ? 1 : 0;
                if (cur_b == want_b) {
                    copy_lit(method_out, method_cap, "ax_toggle_noop");
                    CFRelease(el);
                    return CUA_ACT_OK_VERIFIED;
                }
                if (AXUIElementPerformAction(el, kAXPressAction) == kAXErrorSuccess ||
                    AXUIElementSetAttributeValue(el, kAXValueAttribute, (__bridge CFTypeRef)@(want_b)) == kAXErrorSuccess) {
                    usleep(12 * 1000);
                    NSString *after = ax_copy_string_single(el, kAXValueAttribute) ?: @"0";
                    int after_b = (after.intValue != 0 || [after.lowercaseString isEqualToString:@"true"]) ? 1 : 0;
                    if (after_b != want_b) {
                        (void)AXUIElementSetAttributeValue(el, kAXValueAttribute, (__bridge CFTypeRef)@(want_b));
                        usleep(12 * 1000);
                        after = ax_copy_string_single(el, kAXValueAttribute) ?: @"0";
                        after_b = (after.intValue != 0 || [after.lowercaseString isEqualToString:@"true"]) ? 1 : 0;
                    }
                    copy_lit(method_out, method_cap, "ax_toggle");
                    CFRelease(el);
                    return (after_b == want_b) ? CUA_ACT_OK_VERIFIED : CUA_ACT_OK_UNVERIFIED;
                }
            }
        }

        // Guard 3: Never blindly overwrite AXValue on an AXWebArea (e.g. Apple Mail Compose/Reply
        // "message body"): setting AXValue wipes rich-text signatures, inline images, and quoted replies!
        if (is_web_area && !clear_only) {
            (void)AXUIElementSetAttributeValue(el, kAXFocusedAttribute, kCFBooleanTrue);
            copy_lit(method_out, method_cap, "ax_web_preserve");
            CFRelease(el);
            return CUA_ACT_WEB_EDITOR_PRESERVE;
        }

        Boolean settable = false;
        AXUIElementIsAttributeSettable(el, kAXValueAttribute, &settable);
        if (settable) {
            AXError err = AXUIElementSetAttributeValue(el, kAXValueAttribute, (__bridge CFTypeRef)want);
            if (err == kAXErrorAttributeUnsupported || err == kAXErrorCannotComplete || err == kAXErrorInvalidUIElement) {
                (void)AXUIElementSetAttributeValue(el, kAXFocusedAttribute, kCFBooleanTrue);
                CFRelease(el);
                return (err == kAXErrorInvalidUIElement) ? CUA_ACT_STALE_REF : CUA_ACT_FAILED;
            }
            if (err == kAXErrorSuccess) {
                // Verify readback (Electron/Catalyst often return Success while ignoring AXValue!).
                bool is_secure = (flags & CUA_FLAG_SECURE) != 0;
                if (is_secure) {
                    copy_lit(method_out, method_cap, "ax_set_value");
                    CFRelease(el);
                    return CUA_ACT_OK_UNVERIFIED;
                }
                NSString *want_trim = is_text_area ? [want stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]] : nil;
                // Immediate readback first, then fast exponential backoff 3ms -> 6ms -> 10ms (~19ms max).
                static const useconds_t kBackoffUs[4] = { 0, 3000, 6000, 10000 };
                for (int tries = 0; tries < 4; tries++) {
                    if (kBackoffUs[tries] > 0) usleep(kBackoffUs[tries]);
                    CFTypeRef rval = NULL;
                    AXError rerr = AXUIElementCopyAttributeValue(el, kAXValueAttribute, &rval);
                    if (rerr == kAXErrorAttributeUnsupported || rerr == kAXErrorCannotComplete) {
                        if (rval) CFRelease(rval);
                        break;
                    }
                    NSString *live = (rerr == kAXErrorSuccess && rval) ? (cf_to_nsstring(rval) ?: @"") : @"";
                    if (rval) CFRelease(rval);
                    if ([live isEqualToString:want] ||
                        (is_text_area && want_trim.length > 0 && [[live stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]] isEqualToString:want_trim])) {
                        copy_lit(method_out, method_cap, "ax_set_value");
                        CFRelease(el);
                        return CUA_ACT_OK_VERIFIED;
                    }
                }
            }
        }

        // Intra-app focus without activating, ready for background keyboard fallback!
        (void)AXUIElementSetAttributeValue(el, kAXFocusedAttribute, kCFBooleanTrue);
        CFRelease(el);
        return CUA_ACT_FAILED;
    }
}

int32_t cua_hal_ax_select(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *option,
    char *method_out,
    int32_t method_cap
) {
    (void)window_id;
    copy_lit(method_out, method_cap, "");
    if (cua_hal_is_security_prompt_pid(pid)) {
        copy_lit(method_out, method_cap, "security_prompt_refused");
        return CUA_ACT_POLICY_REFUSED;
    }
    if (!option || !option[0]) return CUA_ACT_FAILED;
    bool stale = false;
    uint8_t role = CUA_ROLE_GENERIC;
    AXUIElementRef el = ax_cache_resolve(pid, native_id, &role, &stale);
    if (!el) return stale ? CUA_ACT_STALE_REF : CUA_ACT_FAILED;

    @autoreleasepool {
        NSString *want = [NSString stringWithUTF8String:option];
        if (!want) { CFRelease(el); return CUA_ACT_FAILED; }
        NSString *want_l = want.lowercaseString;
        AXUIElementSetMessagingTimeout(el, 0.5f);

        // Fast no-op check if option is already selected.
        NSString *cur = ax_copy_string_single(el, kAXValueAttribute) ?: @"";
        if ([cur caseInsensitiveCompare:want] == NSOrderedSame) {
            copy_lit(method_out, method_cap, "ax_select_noop");
            CFRelease(el);
            return CUA_ACT_OK_VERIFIED;
        }

        NSString *ax_role = ax_copy_string_single(el, kAXRoleAttribute) ?: @"";
        bool is_popup = [ax_role isEqualToString:@"AXPopUpButton"] || [ax_role isEqualToString:@"AXMenuButton"];

        // Path 1: AXComboBox or directly-settable select control.
        if (!is_popup) {
            Boolean settable = false;
            AXUIElementIsAttributeSettable(el, kAXValueAttribute, &settable);
            if (settable) {
                if (AXUIElementSetAttributeValue(el, kAXValueAttribute, (__bridge CFTypeRef)want) == kAXErrorSuccess) {
                    static const useconds_t kBackoffUs[4] = { 0, 3000, 6000, 10000 };
                    for (int tries = 0; tries < 4; tries++) {
                        if (kBackoffUs[tries] > 0) usleep(kBackoffUs[tries]);
                        NSString *live = ax_copy_string_single(el, kAXValueAttribute) ?: @"";
                        if ([live caseInsensitiveCompare:want] == NSOrderedSame) {
                            copy_lit(method_out, method_cap, "ax_combo_select");
                            CFRelease(el);
                            return CUA_ACT_OK_VERIFIED;
                        }
                    }
                    copy_lit(method_out, method_cap, "ax_combo_select");
                    CFRelease(el);
                    return CUA_ACT_OK_UNVERIFIED;
                }
            }
        }

        // Path 2: AXPopUpButton / AXMenuButton -> AXShowMenu (fallback AXPress) -> pick matching AXMenuItem (0 focus steal!).
        AXError open_err = ax_advertises_action(el, kAXShowMenuAction)
            ? AXUIElementPerformAction(el, kAXShowMenuAction)
            : AXUIElementPerformAction(el, kAXPressAction);
        if (open_err != kAXErrorSuccess && ax_advertises_action(el, kAXPressAction)) {
            open_err = AXUIElementPerformAction(el, kAXPressAction);
        }
        if (open_err != kAXErrorSuccess) {
            CFRelease(el);
            return CUA_ACT_FAILED;
        }

        AXUIElementRef menu = NULL;
        for (int tries = 0; tries < 20 && !menu; tries++) {
            CFTypeRef ch = NULL;
            if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &ch) == kAXErrorSuccess && ch) {
                if (CFGetTypeID(ch) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)ch) > 0) {
                    for (CFIndex i = 0; i < CFArrayGetCount((CFArrayRef)ch); i++) {
                        AXUIElementRef c = (AXUIElementRef)CFArrayGetValueAtIndex((CFArrayRef)ch, i);
                        NSString *cr = ax_copy_string_single(c, kAXRoleAttribute);
                        if (!cr || [cr isEqualToString:@"AXMenu"]) {
                            menu = (AXUIElementRef)CFRetain(c);
                            break;
                        }
                    }
                }
                CFRelease(ch);
            }
            if (!menu) usleep(15 * 1000);
        }
        if (!menu) {
            CFRelease(el);
            return CUA_ACT_FAILED;
        }

        AXUIElementRef best_item = NULL;
        int best_rank = 0; // 3 = exact, 2 = prefix, 1 = contains
        CFTypeRef items = NULL;
        if (AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute, &items) == kAXErrorSuccess && items && CFGetTypeID(items) == CFArrayGetTypeID()) {
            CFArrayRef arr = (CFArrayRef)items;
            for (CFIndex i = 0; i < CFArrayGetCount(arr); i++) {
                AXUIElementRef it = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
                NSString *t = ax_copy_string_single(it, kAXTitleAttribute) ?: @"";
                if (t.length == 0) t = ax_copy_string_single(it, kAXValueAttribute) ?: @"";
                NSString *tl = t.lowercaseString;
                int rank = 0;
                if ([tl isEqualToString:want_l]) rank = 3;
                else if ([tl hasPrefix:want_l]) rank = 2;
                else if ([tl containsString:want_l]) rank = 1;
                if (rank > best_rank) {
                    if (best_item) CFRelease(best_item);
                    best_item = (AXUIElementRef)CFRetain(it);
                    best_rank = rank;
                    if (rank == 3) break;
                }
            }
            CFRelease(items);
        }

        if (!best_item) {
            (void)AXUIElementPerformAction(menu, kAXCancelAction);
            CFRelease(menu);
            CFRelease(el);
            return CUA_ACT_FAILED;
        }

        AXError pick_err = AXUIElementPerformAction(best_item, kAXPressAction);
        CFRelease(best_item);
        CFRelease(menu);
        if (pick_err != kAXErrorSuccess) {
            CFRelease(el);
            return CUA_ACT_FAILED;
        }

        // Wait for AppKit menu dismiss to commit the selected AXValue (~180-240 ms).
        for (int w = 0; w < 24; w++) {
            NSString *live = ax_copy_string_single(el, kAXValueAttribute) ?: @"";
            NSString *ll = live.lowercaseString;
            if ([ll isEqualToString:want_l] || [ll hasPrefix:want_l] || [ll containsString:want_l]) {
                copy_lit(method_out, method_cap, "ax_popup_select");
                CFRelease(el);
                return CUA_ACT_OK_VERIFIED;
            }
            usleep(15 * 1000);
        }

        copy_lit(method_out, method_cap, "ax_popup_select");
        CFRelease(el);
        return CUA_ACT_OK_UNVERIFIED;
    }
}

static bool ax_element_in_web_area(AXUIElementRef el) {
    if (!el) return false;
    AXUIElementRef cur = (AXUIElementRef)CFRetain(el);
    bool in_web = false;
    for (int hop = 0; hop < 16 && cur; hop++) {
        CFTypeRef parent = NULL;
        if (AXUIElementCopyAttributeValue(cur, kAXParentAttribute, &parent) != kAXErrorSuccess || !parent) {
            CFRelease(cur);
            break;
        }
        CFRelease(cur);
        cur = (AXUIElementRef)parent;
        NSString *r = ax_copy_string_single(cur, kAXRoleAttribute);
        if (r && [r isEqualToString:@"AXWebArea"]) {
            in_web = true;
            CFRelease(cur);
            break;
        }
        if (r && ([r isEqualToString:@"AXWindow"] || [r isEqualToString:@"AXApplication"])) {
            CFRelease(cur);
            break;
        }
    }
    return in_web;
}

static long long ax_copy_char_count(AXUIElementRef el) {
    CFTypeRef numRef = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXNumberOfCharactersAttribute, &numRef) != kAXErrorSuccess || !numRef) return -1;
    long long n = -1;
    if (CFGetTypeID(numRef) == CFNumberGetTypeID()) {
        CFNumberGetValue((CFNumberRef)numRef, kCFNumberLongLongType, &n);
    }
    CFRelease(numRef);
    return n;
}

int32_t cua_hal_ax_insert_text(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *text,
    int32_t mode,
    char *method_out,
    int32_t method_cap
) {
    (void)window_id;
    copy_lit(method_out, method_cap, "");
    if (cua_hal_is_security_prompt_pid(pid)) {
        copy_lit(method_out, method_cap, "security_prompt_refused");
        return CUA_ACT_POLICY_REFUSED;
    }
    if (cua_hal_pid_protects_typing(pid)) {
        copy_lit(method_out, method_cap, "secure_input_refused");
        return CUA_ACT_POLICY_REFUSED;
    }
    bool stale = false;
    uint8_t role = CUA_ROLE_GENERIC;
    AXUIElementRef el = ax_cache_resolve(pid, native_id, &role, &stale);
    if (!el) return stale ? CUA_ACT_STALE_REF : CUA_ACT_FAILED;

    @autoreleasepool {
        if (cua_sl_pid_is_finder(pid)) {
            CFTypeRef fname = NULL;
            if (AXUIElementCopyAttributeValue(el, CFSTR("AXFilename"), &fname) == kAXErrorSuccess && fname) {
                CFRelease(fname);
                CFRelease(el);
                copy_lit(method_out, method_cap, "ax_filename_refused");
                return CUA_ACT_POLICY_REFUSED;
            }
        }
        if (role == CUA_ROLE_TAB) {
            CFRelease(el);
            return CUA_ACT_FAILED;
        }
        NSString *ins = text ? [NSString stringWithUTF8String:text] : @"";
        if (!ins) { CFRelease(el); return CUA_ACT_FAILED; }

        AXUIElementSetMessagingTimeout(el, 0.5f);

        // Two-phase secure-field check: never read AXValue/AXSelectedText on password fields.
        NSString *ax_role = ax_copy_string_single(el, kAXRoleAttribute) ?: @"";
        NSString *ax_subrole = ax_copy_string_single(el, kAXSubroleAttribute) ?: @"";
        bool is_secure = [ax_subrole isEqualToString:@"AXSecureTextField"] || [ax_role isEqualToString:@"AXSecureTextField"];
        bool was_focused = ax_bool_attr_is_true(el, kAXFocusedAttribute);

        // Position caret for mode 2 (start) or 3 (end) via AXSelectedTextRange without clicking.
        if (mode == 2 || mode == 3) {
            Boolean rangeSettable = false;
            AXUIElementIsAttributeSettable(el, kAXSelectedTextRangeAttribute, &rangeSettable);
            if (rangeSettable) {
                CFIndex loc = 0;
                if (mode == 3) {
                    long long n = ax_copy_char_count(el);
                    if (n >= 0) {
                        loc = (CFIndex)n;
                    } else if (!is_secure) {
                        NSString *cur = ax_copy_string_single(el, kAXValueAttribute);
                        if (cur) loc = (CFIndex)cur.length;
                    }
                }
                CFRange r = CFRangeMake(loc, 0);
                AXValueRef rv = AXValueCreate(kAXValueTypeCFRange, &r);
                if (rv) {
                    (void)AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute, rv);
                    CFRelease(rv);
                }
            }
        }

        if (ins.length == 0) {
            copy_lit(method_out, method_cap, "ax_caret");
            CFRelease(el);
            return CUA_ACT_OK_VERIFIED;
        }

        // Safari auto-selects the entire value of an unfocused web input when it receives
        // focus. Collapse that unintended selection to the end before inserting so mode=1
        // appends instead of overwriting existing text.
        if (!is_secure && mode == 1 && !was_focused) {
            (void)AXUIElementSetAttributeValue(el, kAXFocusedAttribute, kCFBooleanTrue);
            NSString *sel_now = ax_copy_string_single(el, kAXSelectedTextAttribute);
            if (sel_now && sel_now.length > 0 && ax_element_in_web_area(el)) {
                NSString *cur = ax_copy_string_single(el, kAXValueAttribute);
                if (cur) {
                    CFRange r = CFRangeMake((CFIndex)cur.length, 0);
                    AXValueRef rv = AXValueCreate(kAXValueTypeCFRange, &r);
                    if (rv) {
                        (void)AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute, rv);
                        CFRelease(rv);
                    }
                }
            }
        }

        Boolean selSettable = false;
        AXUIElementIsAttributeSettable(el, kAXSelectedTextAttribute, &selSettable);
        if (selSettable) {
            NSString *before = is_secure ? nil : ax_copy_string_single(el, kAXValueAttribute);
            NSString *before_sel = is_secure ? nil : ax_copy_string_single(el, kAXSelectedTextAttribute);
            long long before_n = is_secure ? ax_copy_char_count(el) : -1;

            AXError err = AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute, (__bridge CFTypeRef)ins);
            if (err == kAXErrorSuccess) {
                if (is_secure) {
                    long long after_n = ax_copy_char_count(el);
                    if (before_n < 0 || after_n < 0 || after_n != before_n) {
                        copy_lit(method_out, method_cap, "ax_selected_text");
                        CFRelease(el);
                        return (before_n >= 0 && after_n >= 0 && after_n != before_n) ? CUA_ACT_OK_VERIFIED : CUA_ACT_OK_UNVERIFIED;
                    }
                } else {
                    NSString *after = ax_copy_string_single(el, kAXValueAttribute);
                    if (!after) {
                        // Field value cannot be read back; trust kAXErrorSuccess.
                        copy_lit(method_out, method_cap, "ax_selected_text");
                        CFRelease(el);
                        return CUA_ACT_OK_UNVERIFIED;
                    }
                    bool landed = false;
                    if ([after containsString:ins]) {
                        if (!before || ![after isEqualToString:before]) {
                            landed = true;
                        } else {
                            // Replacing a selection identical to `ins` leaves AXValue unchanged
                            // while collapsing AXSelectedText to empty.
                            NSString *after_sel = ax_copy_string_single(el, kAXSelectedTextAttribute);
                            landed = (before_sel && [before_sel isEqualToString:ins] && (!after_sel || after_sel.length == 0));
                        }
                    }
                    if (landed) {
                        copy_lit(method_out, method_cap, "ax_selected_text");
                        CFRelease(el);
                        return CUA_ACT_OK_VERIFIED;
                    }
                    // Web fields (Safari) can report kAXErrorSuccess for AXSelectedText without
                    // modifying the field; fall through to CUA_ACT_FAILED so keystroke fallback runs.
                }
            }
        }

        // Intra-app focus without activating or moving caret via mouse click!
        (void)AXUIElementSetAttributeValue(el, kAXFocusedAttribute, kCFBooleanTrue);
        CFRelease(el);
        return CUA_ACT_FAILED;
    }
}

int32_t cua_hal_ax_select_text(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *needle,
    const char *replacement,
    int32_t nth,
    char *method_out,
    int32_t method_cap
) {
    (void)window_id;
    copy_lit(method_out, method_cap, "");
    if (cua_hal_is_security_prompt_pid(pid)) {
        copy_lit(method_out, method_cap, "security_prompt_refused");
        return CUA_ACT_POLICY_REFUSED;
    }
    if (cua_hal_pid_protects_typing(pid)) {
        copy_lit(method_out, method_cap, "secure_input_refused");
        return CUA_ACT_POLICY_REFUSED;
    }
    if (!needle || !needle[0]) return CUA_ACT_FAILED;
    bool stale = false;
    uint8_t role = CUA_ROLE_GENERIC;
    AXUIElementRef el = ax_cache_resolve(pid, native_id, &role, &stale);
    if (!el) return stale ? CUA_ACT_STALE_REF : CUA_ACT_FAILED;

    @autoreleasepool {
        NSString *want = [NSString stringWithUTF8String:needle];
        if (!want || want.length == 0) { CFRelease(el); return CUA_ACT_FAILED; }
        AXUIElementSetMessagingTimeout(el, 0.5f);
        NSString *cur = ax_copy_string_single(el, kAXValueAttribute);
        if (!cur || cur.length == 0) { CFRelease(el); return CUA_ACT_FAILED; }

        NSRange found = NSMakeRange(NSNotFound, 0);
        NSUInteger pos = 0;
        int32_t target_idx = (nth > 0) ? nth : 0;
        for (int32_t hit = 0; hit <= target_idx && pos < cur.length; hit++) {
            found = [cur rangeOfString:want options:0 range:NSMakeRange(pos, cur.length - pos)];
            if (found.location == NSNotFound) break;
            pos = found.location + found.length;
        }
        if (found.location == NSNotFound) { CFRelease(el); return CUA_ACT_FAILED; }

        (void)AXUIElementSetAttributeValue(el, kAXFocusedAttribute, kCFBooleanTrue);
        CFRange r = CFRangeMake((CFIndex)found.location, (CFIndex)found.length);
        AXValueRef rv = AXValueCreate(kAXValueTypeCFRange, &r);
        if (!rv) { CFRelease(el); return CUA_ACT_FAILED; }
        AXError rerr = AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute, rv);
        CFRelease(rv);
        if (rerr != kAXErrorSuccess) { CFRelease(el); return CUA_ACT_FAILED; }

        if (!replacement || !replacement[0]) {
            copy_lit(method_out, method_cap, "ax_select_text");
            CFRelease(el);
            return CUA_ACT_OK_VERIFIED;
        }
        NSString *rep = [NSString stringWithUTF8String:replacement];
        if (!rep) { CFRelease(el); return CUA_ACT_FAILED; }
        AXError serr = AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute, (__bridge CFTypeRef)rep);
        if (serr == kAXErrorSuccess) {
            copy_lit(method_out, method_cap, "ax_select_replace");
            CFRelease(el);
            return CUA_ACT_OK_VERIFIED;
        }
        CFRelease(el);
        return CUA_ACT_FAILED;
    }
}

int32_t cua_hal_ax_scroll(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    float norm_x,
    float norm_y,
    float dx,
    float dy,
    char *method_out,
    int32_t method_cap
) {
    copy_lit(method_out, method_cap, "");
    if (cua_hal_is_security_prompt_pid(pid)) return CUA_ACT_POLICY_REFUSED;

    // Try headless AXScrollArea scrollbar manipulation first if a ref was given.
    if (native_id != 0) {
        bool stale = false;
        AXUIElementRef el = ax_cache_resolve(pid, native_id, NULL, &stale);
        if (el) {
            @autoreleasepool {
                AXUIElementRef cur = (AXUIElementRef)CFRetain(el);
                AXUIElementRef area = NULL;
                for (int up = 0; up < 6 && cur; up++) {
                    NSString *r = ax_copy_string_single(cur, kAXRoleAttribute);
                    if ([r isEqualToString:@"AXScrollArea"]) {
                        area = (AXUIElementRef)CFRetain(cur);
                        break;
                    }
                    CFTypeRef par = NULL;
                    if (AXUIElementCopyAttributeValue(cur, kAXParentAttribute, &par) == kAXErrorSuccess && par && CFGetTypeID(par) == AXUIElementGetTypeID()) {
                        CFRelease(cur);
                        cur = (AXUIElementRef)par;
                    } else {
                        if (par) CFRelease(par);
                        break;
                    }
                }
                if (cur) CFRelease(cur);

                if (area) {
                    CFStringRef bar_attr = (fabsf(dy) >= fabsf(dx)) ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute;
                    float delta = (fabsf(dy) >= fabsf(dx)) ? dy : dx;
                    CFTypeRef bar = NULL;
                    if (AXUIElementCopyAttributeValue(area, bar_attr, &bar) == kAXErrorSuccess && bar && CFGetTypeID(bar) == AXUIElementGetTypeID()) {
                        AXUIElementRef bar_el = (AXUIElementRef)bar;
                        CFTypeRef vref = NULL;
                        if (AXUIElementCopyAttributeValue(bar_el, kAXValueAttribute, &vref) == kAXErrorSuccess && vref && CFGetTypeID(vref) == CFNumberGetTypeID()) {
                            double cur_v = [(__bridge NSNumber *)vref doubleValue];
                            CFRelease(vref);
                            // +dy scrolls down => scrollbar value moves toward 1.0.
                            double step = fmax(-0.5, fmin(0.5, (double)delta / 1200.0));
                            double next_v = fmax(0.0, fmin(1.0, cur_v + step));
                            NSNumber *num = @(next_v);
                            if (AXUIElementSetAttributeValue(bar_el, kAXValueAttribute, (__bridge CFTypeRef)num) == kAXErrorSuccess) {
                                copy_lit(method_out, method_cap, "ax_scrollbar");
                                CFRelease(bar);
                                CFRelease(area);
                                CFRelease(el);
                                return CUA_ACT_OK_VERIFIED;
                            }
                        } else if (vref) {
                            CFRelease(vref);
                        }
                        CFRelease(bar);
                    }
                    CFRelease(area);
                }
                CFRelease(el);
            }
        }
    }

    // Fallback: SkyLight window-relative scroll wheel (FIXED direction: +dy scrolls down -> negative CG delta!).
    bool ok = cua_hal_post_scroll(pid, window_id, norm_x, norm_y, dx, dy);
    if (ok) {
        copy_lit(method_out, method_cap, "skylight_scroll");
        return CUA_ACT_OK_UNVERIFIED;
    }
    return CUA_ACT_FAILED;
}

int32_t cua_hal_ax_scroll_to(int32_t pid, uint64_t native_id) {
    bool stale = false;
    AXUIElementRef el = ax_cache_resolve(pid, native_id, NULL, &stale);
    if (!el) return stale ? CUA_ACT_STALE_REF : CUA_ACT_FAILED;
    AXUIElementSetMessagingTimeout(el, 0.5f);
    bool ok = AXUIElementPerformAction(el, CFSTR("AXScrollToVisible")) == kAXErrorSuccess;
    CFRelease(el);
    return ok ? CUA_ACT_OK_UNVERIFIED : CUA_ACT_FAILED;
}

static bool    cua_motor_biometric(void);
static int64_t cua_motor_glide(
    int32_t pid,
    uint32_t window_id,
    CGRect bounds,
    double twx,
    double twy,
    int64_t group,
    int64_t subtype,
    bool is_mirror,
    int64_t first_event_num
);

int32_t cua_hal_ax_hover(int32_t pid, uint32_t window_id, uint64_t native_id, float norm_x, float norm_y) {
    if (cua_hal_is_security_prompt_pid(pid)) return CUA_ACT_POLICY_REFUSED;
    if (native_id != 0) {
        bool stale = false;
        AXUIElementRef el = ax_cache_resolve(pid, native_id, NULL, &stale);
        if (el) {
            if (ax_advertises_action(el, CFSTR("AXShowAlternateUI"))) {
                (void)AXUIElementPerformAction(el, CFSTR("AXShowAlternateUI"));
            }
            CFRelease(el);
        }
    }
    CGRect bounds = CGRectZero;
    if (!cua_window_bounds(window_id, &bounds)) return CUA_ACT_FAILED;
    double wx = bounds.size.width * norm_x;
    double wy = bounds.size.height * norm_y;
    CGPoint pt = CGPointMake(bounds.origin.x + wx, bounds.origin.y + wy);

    bool is_mirror = cua_pid_is_iphone_mirror(pid);
    if (is_mirror && window_id != 0) {
        (void)cua_sl_prime_background_window(pid, window_id, true);
        usleep(12 * 1000);
    }
    if (cua_motor_biometric()) {
        (void)cua_motor_glide(pid, window_id, bounds, wx, wy, 0, 0, is_mirror, 1);
        return CUA_ACT_OK_UNVERIFIED;
    }
    CGEventRef mv = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
    if (!mv) return CUA_ACT_FAILED;
    cua_sl_stamp_mouse_fields(mv, pid, window_id, 0, 2, 0, 0, 0, wx, wy);
    cua_sl_post_event_to_pid(pid, mv, false);
    CFRelease(mv);
    return CUA_ACT_OK_UNVERIFIED;
}

// Reads the live untruncated UTF-8 AXValue (falling back to AXTitle/AXDescription) of a cached AX node.
// Returns bytes written (excluding NUL), or -1 if unavailable/stale.
int32_t cua_hal_ax_read_value(int32_t pid, uint64_t native_id, char *buf, int32_t cap) {
    if (!buf || cap <= 0) return -1;
    buf[0] = '\0';
    if (pid <= 0 || native_id == 0) return -1;
    @autoreleasepool {
        bool stale = false;
        AXUIElementRef elem = ax_cache_resolve(pid, native_id, NULL, &stale);
        if (!elem) return -1;
        AXUIElementSetMessagingTimeout(elem, 0.4f);

        NSString *text = nil;
        CFTypeRef val = NULL;
        if (AXUIElementCopyAttributeValue(elem, kAXValueAttribute, &val) == kAXErrorSuccess && val) {
            if (CFGetTypeID(val) == CFStringGetTypeID()) {
                text = (__bridge NSString *)val;
            } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
                text = [(__bridge NSNumber *)val stringValue];
            }
            if (text) text = [text copy];
            CFRelease(val);
        }
        if (!text || text.length == 0) {
            text = ax_copy_string_single(elem, kAXTitleAttribute);
        }
        if (!text || text.length == 0) {
            text = ax_copy_string_single(elem, kAXDescriptionAttribute);
        }
        CFRelease(elem);
        if (!text) return 0;
        copy_cstr(buf, (size_t)cap, text);
        return (int32_t)strlen(buf);
    }
}

static NSString *ax_norm_label_cmp(NSString *s) {
    if (!s || s.length == 0) return @"";
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSArray<NSString *> *parts = [s componentsSeparatedByCharactersInSet:ws];
    NSMutableArray<NSString *> *non_empty = [NSMutableArray arrayWithCapacity:parts.count];
    for (NSString *p in parts) {
        if (p.length > 0) [non_empty addObject:p];
    }
    return [[non_empty componentsJoinedByString:@" "] lowercaseString];
}

static bool ax_elem_is_related(AXUIElementRef hit, AXUIElementRef target) {
    if (!hit || !target) return false;
    if (CFEqual(hit, target)) return true;
    // Check up to 3 parent hops from hit -> target (e.g. AXStaticText inside AXButton).
    AXUIElementRef cur = (AXUIElementRef)CFRetain(hit);
    for (int hop = 0; hop < 3; hop++) {
        CFTypeRef par = NULL;
        if (AXUIElementCopyAttributeValue(cur, kAXParentAttribute, &par) != kAXErrorSuccess || !par) break;
        CFRelease(cur);
        if (CFGetTypeID(par) != AXUIElementGetTypeID()) {
            CFRelease(par);
            return false;
        }
        cur = (AXUIElementRef)par;
        if (CFEqual(cur, target)) {
            CFRelease(cur);
            return true;
        }
    }
    CFRelease(cur);
    // Check 1 parent hop from target -> hit (e.g. target is child cell hit-testing its row).
    CFTypeRef tpar = NULL;
    if (AXUIElementCopyAttributeValue(target, kAXParentAttribute, &tpar) == kAXErrorSuccess && tpar) {
        bool eq = (CFGetTypeID(tpar) == AXUIElementGetTypeID()) && CFEqual(tpar, hit);
        CFRelease(tpar);
        if (eq) return true;
    }
    return false;
}

// O(1) single-element pre-action AX target guard.
// Verifies live role, accessible name, normalized bounds drift, window identity,
// and optional point hit-test in one batched Mach IPC without walking the AX tree.
int32_t cua_hal_ax_verify_target(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    uint8_t expected_role,
    const char *expected_label,
    float exp_x,
    float exp_y,
    float exp_w,
    float exp_h,
    float move_thresh,
    float resize_thresh,
    bool check_hit_test,
    CuaAxVerifyResult *out
) {
    if (!out) return CUA_GUARD_UNSUPPORTED;
    memset(out, 0, sizeof(*out));
    out->live_enabled = true;
    if (pid <= 0 || native_id == 0 || !AXIsProcessTrusted()) {
        out->status = CUA_GUARD_GONE;
        copy_lit(out->detail, sizeof(out->detail), "missing pid, native_id, or AX permission");
        return out->status;
    }
    init_batch_attr_arrays();
    @autoreleasepool {
        bool stale = false;
        uint8_t cached_role = CUA_ROLE_GENERIC;
        uint32_t cached_wid = 0;
        AXUIElementRef el = ax_cache_resolve_raw(pid, native_id, &cached_role, NULL, NULL, NULL, &cached_wid, &stale);
        if (!el) {
            out->status = CUA_GUARD_GONE;
            copy_lit(out->detail, sizeof(out->detail), stale ? "AX remote token is stale or process restarted" : "AX element not in cache");
            return out->status;
        }

        AXUIElementSetMessagingTimeout(el, 0.2f);
        CFArrayRef vals = NULL;
        AXError berr = AXUIElementCopyMultipleAttributeValues(el, g_batch_attrs_menu, 0, &vals);
        if (berr != kAXErrorSuccess || !vals || CFArrayGetCount(vals) < BAT_COUNT_NO_CHILDREN) {
            if (vals) CFRelease(vals);
            CFRelease(el);
            out->status = CUA_GUARD_GONE;
            snprintf(out->detail, sizeof(out->detail), "AX element disappeared (err=%d)", (int)berr);
            return out->status;
        }

        NSString *role_s    = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_ROLE));
        NSString *subrole_s = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_SUBROLE));
        NSString *title     = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_TITLE));
        NSString *desc      = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_DESC));
        NSString *ph        = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_PLACEHOLDER));
        NSString *help      = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_HELP));
        NSString *lbl_val   = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, BAT_LABEL_VAL));
        CFTypeRef title_ui  = CFArrayGetValueAtIndex(vals, BAT_TITLE_UI);
        bool enabled        = cf_to_bool(CFArrayGetValueAtIndex(vals, BAT_ENABLED), true);
        CGRect r = CGRectZero;
        bool has_rect = cf_pos_size_to_rect(CFArrayGetValueAtIndex(vals, BAT_POS), CFArrayGetValueAtIndex(vals, BAT_SIZE), &r);

        uint8_t live_role = map_ax_role(role_s, subrole_s);
        if (live_role == CUA_ROLE_GENERIC && role_s && [role_s isEqualToString:@"AXWebArea"]) {
            Boolean val_settable = false;
            AXUIElementIsAttributeSettable(el, kAXValueAttribute, &val_settable);
            if (val_settable || (desc && [desc.lowercaseString containsString:@"message body"])) {
                live_role = CUA_ROLE_TEXT_FIELD;
            }
        }
        bool is_chrome = false;
        NSString *chrome_lbl = synthetic_chrome_label(subrole_s, &is_chrome);
        NSString *label = nil;
        if (lbl_val.length > 0) label = lbl_val;
        else if (chrome_lbl.length > 0) label = chrome_lbl;
        else if (title.length > 0) label = title;
        else if (title_ui && title_ui != kCFNull && CFGetTypeID(title_ui) == AXUIElementGetTypeID()) {
            AXUIElementRef tui = (AXUIElementRef)title_ui;
            NSString *t2 = ax_copy_string_single(tui, kAXTitleAttribute);
            if (t2.length == 0) t2 = ax_copy_string_single(tui, kAXValueAttribute);
            if (t2.length == 0) t2 = ax_copy_string_single(tui, kAXDescriptionAttribute);
            if (t2.length > 0) label = t2;
        }
        if (label.length == 0 && desc.length > 0) label = desc;
        if (label.length == 0 && ph.length > 0) label = ph;
        if (label.length == 0 && help.length > 0) label = help;

        // Match ax_walk_node leaf-text hoisting for unlabeled interactive Catalyst/SwiftUI controls.
        bool is_interactive = (live_role == CUA_ROLE_BUTTON || live_role == CUA_ROLE_LINK ||
                               live_role == CUA_ROLE_ROW || live_role == CUA_ROLE_CELL ||
                               live_role == CUA_ROLE_TAB || live_role == CUA_ROLE_MENU_ITEM);
        if (is_interactive && label.length == 0) {
            CFTypeRef ch = NULL;
            if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &ch) == kAXErrorSuccess && ch) {
                if (CFGetTypeID(ch) == CFArrayGetTypeID()) {
                    CFArrayRef arr = (CFArrayRef)ch;
                    CFIndex cn = CFArrayGetCount(arr);
                    if (cn > 0 && cn <= 6) {
                        NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:4];
                        for (CFIndex i = 0; i < cn && i < 4; i++) {
                            AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
                            NSString *cd = ax_copy_string_single(child, kAXDescriptionAttribute);
                            if (cd.length == 0) cd = ax_copy_string_single(child, kAXTitleAttribute);
                            NSString *cv = ax_copy_string_single(child, kAXValueAttribute);
                            if (cd.length > 0 && cv.length > 0 && ![cd isEqualToString:cv]) {
                                [parts addObject:[NSString stringWithFormat:@"%@ — %@", cd, cv]];
                            } else if (cd.length > 0) {
                                [parts addObject:cd];
                            } else if (cv.length > 0) {
                                [parts addObject:cv];
                            }
                        }
                        if (parts.count > 0) label = [parts componentsJoinedByString:@" · "];
                    }
                }
                CFRelease(ch);
            }
        }
        if (!label) label = @"";

        out->live_role = live_role;
        out->live_enabled = enabled;
        copy_cstr(out->live_label, sizeof(out->live_label), label);

        // Window identity + live bounds normalization.
        uint32_t eff_wid = window_id ? window_id : cached_wid;
        CGWindowID live_wid = 0;
        if (cua_sl_ax_get_window(el, &live_wid) && live_wid != 0) {
            out->live_window_id = (uint32_t)live_wid;
            if (eff_wid != 0 && (uint32_t)live_wid != eff_wid) {
                CFRelease(vals);
                CFRelease(el);
                out->status = CUA_GUARD_WINDOW_MISMATCH;
                snprintf(out->detail, sizeof(out->detail), "element moved to window %u (expected %u)", (unsigned)live_wid, (unsigned)eff_wid);
                return out->status;
            }
        } else {
            out->live_window_id = eff_wid;
        }

        CGRect win_rect = CGRectZero;
        bool has_win = (eff_wid != 0) ? cua_window_bounds(eff_wid, &win_rect) : false;
        if (eff_wid != 0 && !has_win) {
            CFRelease(vals);
            CFRelease(el);
            out->status = CUA_GUARD_GONE;
            snprintf(out->detail, sizeof(out->detail), "target window %u no longer exists", (unsigned)eff_wid);
            return out->status;
        }
        if (has_rect && has_win && win_rect.size.width > 1.0 && win_rect.size.height > 1.0) {
            float vw = (float)win_rect.size.width;
            float vh = (float)win_rect.size.height;
            out->live_x = fmaxf(0.0f, fminf(1.0f, (float)(r.origin.x - win_rect.origin.x) / vw));
            out->live_y = fmaxf(0.0f, fminf(1.0f, (float)(r.origin.y - win_rect.origin.y) / vh));
            out->live_w = fmaxf(0.0f, fminf(1.0f, (float)r.size.width / vw));
            out->live_h = fmaxf(0.0f, fminf(1.0f, (float)r.size.height / vh));
        }

        // 1. Check gone/collapsed (empty role + zero bounds).
        if ((!role_s || role_s.length == 0) || (has_rect && (r.size.width <= 0.5 || r.size.height <= 0.5))) {
            CFRelease(vals);
            CFRelease(el);
            out->status = CUA_GUARD_GONE;
            copy_lit(out->detail, sizeof(out->detail), "AX element collapsed or has zero bounds");
            return out->status;
        }

        // 2. Check role drift.
        uint8_t want_role = (expected_role != CUA_ROLE_GENERIC) ? expected_role : cached_role;
        if (want_role != CUA_ROLE_GENERIC && live_role != CUA_ROLE_GENERIC && live_role != want_role) {
            CFRelease(vals);
            CFRelease(el);
            out->status = CUA_GUARD_ROLE_CHANGED;
            snprintf(out->detail, sizeof(out->detail), "role changed from %u to %u", (unsigned)want_role, (unsigned)live_role);
            return out->status;
        }

        // 3. Check accessible label drift.
        if (expected_label && expected_label[0] != '\0') {
            NSString *exp_ns = [NSString stringWithUTF8String:expected_label];
            NSString *exp_norm = ax_norm_label_cmp(exp_ns);
            NSString *live_norm = ax_norm_label_cmp(label);
            bool label_ok = [exp_norm isEqualToString:live_norm];
            if (!label_ok && exp_norm.length >= 100 && [live_norm hasPrefix:exp_norm]) {
                label_ok = true; // Snapshot truncated at 120 bytes
            }
            if (!label_ok) {
                CFRelease(vals);
                CFRelease(el);
                out->status = CUA_GUARD_RELABELLED;
                snprintf(out->detail, sizeof(out->detail), "label changed from \"%s\" to \"%s\"", expected_label, out->live_label);
                return out->status;
            }
        }

        // 4. Check normalized bounds movement and resize drift.
        float m_thresh = (move_thresh > 0.0f) ? move_thresh : 0.04f;
        float r_thresh = (resize_thresh > 0.0f) ? resize_thresh : 0.35f;
        if (has_rect && has_win && exp_w > 0.001f && exp_h > 0.001f) {
            float exp_cx = exp_x + exp_w * 0.5f;
            float exp_cy = exp_y + exp_h * 0.5f;
            float live_cx = out->live_x + out->live_w * 0.5f;
            float live_cy = out->live_y + out->live_h * 0.5f;
            float pd = fmaxf(fabsf(live_cx - exp_cx), fabsf(live_cy - exp_cy));
            float dw_abs = fabsf(out->live_w - exp_w);
            float dh_abs = fabsf(out->live_h - exp_h);
            float sd = fmaxf(dw_abs / fmaxf(exp_w, 0.005f), dh_abs / fmaxf(exp_h, 0.005f));
            out->pos_delta = pd;
            out->size_delta = sd;
            if (pd > m_thresh) {
                CFRelease(vals);
                CFRelease(el);
                out->status = CUA_GUARD_MOVED;
                snprintf(out->detail, sizeof(out->detail), "center shifted by %.3f (> %.3f)", pd, m_thresh);
                return out->status;
            }
            if (sd > r_thresh && fmaxf(dw_abs, dh_abs) > 0.015f) {
                CFRelease(vals);
                CFRelease(el);
                out->status = CUA_GUARD_RESIZED;
                snprintf(out->detail, sizeof(out->detail), "size changed by %.0f%% (> %.0f%%)", sd * 100.0f, r_thresh * 100.0f);
                return out->status;
            }
        }

        // 5. Optional O(1) hit-test occlusion check against the owning app.
        if (check_hit_test && has_rect && r.size.width >= 4.0 && r.size.height >= 4.0) {
            AXUIElementRef app = AXUIElementCreateApplication(pid);
            if (app) {
                AXUIElementSetMessagingTimeout(app, 0.12f);
                AXUIElementRef hit = NULL;
                float hx = (float)(r.origin.x + r.size.width * 0.5);
                float hy = (float)(r.origin.y + r.size.height * 0.5);
                if (AXUIElementCopyElementAtPosition(app, hx, hy, &hit) == kAXErrorSuccess && hit) {
                    if (!ax_elem_is_related(hit, el)) {
                        NSString *hit_role = ax_copy_string_single(hit, kAXRoleAttribute) ?: @"unknown";
                        NSString *hit_lbl = ax_copy_string_single(hit, kAXTitleAttribute) ?: ax_copy_string_single(hit, kAXDescriptionAttribute) ?: @"";
                        CFRelease(hit);
                        CFRelease(app);
                        CFRelease(vals);
                        CFRelease(el);
                        out->status = CUA_GUARD_HIT_TEST_MISMATCH;
                        snprintf(out->detail, sizeof(out->detail), "occluded at center by %s (%s)", hit_role.UTF8String, hit_lbl.UTF8String);
                        return out->status;
                    }
                    CFRelease(hit);
                }
                CFRelease(app);
            }
        }

        CFRelease(vals);
        CFRelease(el);
        out->status = CUA_GUARD_OK;
        return CUA_GUARD_OK;
    }
}

// ── Closed AXMenuBar Command Discovery & Semantic Menu Invocation ───────────

#define CUA_CLOSED_MENU_MAX_ITEMS 60
#define CUA_CLOSED_MENU_MAX_DEPTH 5

static NSString *cua_clean_menu_name(NSString *raw) {
    if (!raw) return @"";
    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([s hasSuffix:@"…"] || [s hasSuffix:@"..."]) {
        if ([s hasSuffix:@"…"]) s = [s substringToIndex:s.length - 1];
        else if ([s hasSuffix:@"..."]) s = [s substringToIndex:s.length - 3];
        s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    return s.lowercaseString;
}

static NSString *cua_format_menu_shortcut(NSString *cmd_char, CFTypeRef mods_ref) {
    if (!cmd_char || cmd_char.length == 0) return @"";
    int mods = 0;
    if (mods_ref && mods_ref != kCFNull && CFGetTypeID(mods_ref) == CFNumberGetTypeID()) {
        CFNumberGetValue((CFNumberRef)mods_ref, kCFNumberIntType, &mods);
    }
    NSMutableString *out = [NSMutableString stringWithCapacity:8];
    if (mods & 4) [out appendString:@"⌃"];
    if (mods & 2) [out appendString:@"⌥"];
    if (mods & 1) [out appendString:@"⇧"];
    if (!(mods & 8)) [out appendString:@"⌘"];
    [out appendString:cmd_char.uppercaseString];
    return out;
}

static bool cua_menu_path_matches_filter(NSString *full_path, NSArray<NSString *> *terms) {
    if (!terms || terms.count == 0) return true;
    NSString *low = full_path.lowercaseString;
    for (NSString *t in terms) {
        if ([low containsString:t]) return true;
    }
    return false;
}

typedef struct {
    int32_t     pid;
    uint64_t    proc_start;
    double      deadline_sec;
    CuaRawNode *out;
    int32_t     cap;
    int32_t     count;
    bool        timed_out;
    __unsafe_unretained NSArray<NSString *> *terms;
} CuaMenuListCtx;

static void cua_walk_closed_menu(CuaMenuListCtx *ctx, AXUIElementRef menu, NSString *prefix, int depth) {
    if (!menu || depth >= CUA_CLOSED_MENU_MAX_DEPTH || ctx->count >= ctx->cap || ctx->timed_out) return;
    if (CACurrentMediaTime() > ctx->deadline_sec) { ctx->timed_out = true; return; }

    CFTypeRef ch = NULL;
    if (AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute, &ch) != kAXErrorSuccess || !ch) return;
    if (CFGetTypeID(ch) != CFArrayGetTypeID()) { CFRelease(ch); return; }

    CFArrayRef arr = (CFArrayRef)ch;
    CFIndex n = CFArrayGetCount(arr);
    // Skip giant user-data menus (History, Bookmarks, Fonts) — they are lists, not commands.
    if (n <= 0 || n > CUA_CLOSED_MENU_MAX_ITEMS) {
        CFRelease(ch);
        return;
    }

    for (CFIndex i = 0; i < n && ctx->count < ctx->cap; i++) {
        if (CACurrentMediaTime() > ctx->deadline_sec) { ctx->timed_out = true; break; }
        AXUIElementRef item = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
        CFArrayRef vals = NULL;
        if (AXUIElementCopyMultipleAttributeValues(item, g_batch_attrs_menu_cmd, 0, &vals) != kAXErrorSuccess || !vals) {
            if (vals) CFRelease(vals);
            continue;
        }
        if (CFArrayGetCount(vals) < MC_COUNT) { CFRelease(vals); continue; }

        NSString *role_s = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, MC_ROLE));
        NSString *title = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, MC_TITLE));
        if (!role_s || ![role_s isEqualToString:@"AXMenuItem"] || !title || title.length == 0) {
            CFRelease(vals);
            continue;
        }
        NSString *clean_t = [title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (clean_t.length == 0) { CFRelease(vals); continue; }

        NSString *full_path = [NSString stringWithFormat:@"%@ > %@", prefix, clean_t];
        CFTypeRef sub_ref = CFArrayGetValueAtIndex(vals, MC_CHILDREN);
        if (sub_ref && sub_ref != kCFNull && CFGetTypeID(sub_ref) == CFArrayGetTypeID() &&
            CFArrayGetCount((CFArrayRef)sub_ref) > 0) {
            AXUIElementRef submenu = (AXUIElementRef)CFArrayGetValueAtIndex((CFArrayRef)sub_ref, 0);
            cua_walk_closed_menu(ctx, submenu, full_path, depth + 1);
            CFRelease(vals);
            continue;
        }

        if (cua_menu_path_matches_filter(full_path, ctx->terms)) {
            bool enabled = cf_to_bool(CFArrayGetValueAtIndex(vals, MC_ENABLED), true);
            NSString *cmd_ch = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, MC_CMD_CHAR));
            NSString *shortcut = cua_format_menu_shortcut(cmd_ch, CFArrayGetValueAtIndex(vals, MC_CMD_MODS));

            CuaRawNode *dst = &ctx->out[ctx->count++];
            memset(dst, 0, sizeof(*dst));
            uint16_t flags = enabled ? CUA_FLAG_ENABLED : 0;
            dst->native_id = ax_cache_store(ctx->pid, ctx->proc_start, 0, CUA_ROLE_MENU_ITEM, flags, false, false, item);
            dst->role = CUA_ROLE_MENU_ITEM;
            dst->flags = flags;
            copy_cstr(dst->label, sizeof(dst->label), full_path);
            copy_cstr(dst->value, sizeof(dst->value), shortcut);
        }
        CFRelease(vals);
    }
    CFRelease(ch);
}

int32_t cua_hal_list_menu_commands(
    int32_t pid,
    const char *filter,
    CuaRawNode *out,
    int32_t cap,
    int32_t timeout_ms
) {
    if (!out || cap <= 0 || pid <= 0 || !AXIsProcessTrusted()) return 0;
    if (cua_hal_is_security_prompt_pid(pid)) return 0;
    init_batch_attr_arrays();
    @autoreleasepool {
        AXUIElementRef app = AXUIElementCreateApplication(pid);
        if (!app) return 0;
        AXUIElementSetMessagingTimeout(app, 0.25f);

        CFTypeRef bar = NULL;
        if (AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute, &bar) != kAXErrorSuccess || !bar) {
            CFRelease(app);
            return 0;
        }
        CFTypeRef titles = NULL;
        if (AXUIElementCopyAttributeValue((AXUIElementRef)bar, kAXChildrenAttribute, &titles) != kAXErrorSuccess ||
            !titles || CFGetTypeID(titles) != CFArrayGetTypeID()) {
            if (titles) CFRelease(titles);
            CFRelease(bar);
            CFRelease(app);
            return 0;
        }

        NSMutableArray<NSString *> *terms = [NSMutableArray array];
        if (filter && filter[0]) {
            NSString *fs = [NSString stringWithUTF8String:filter];
            if (fs) {
                for (NSString *part in [fs componentsSeparatedByString:@"|"]) {
                    NSString *t = [[part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
                    if (t.length > 0) [terms addObject:t];
                }
            }
        }

        CuaMenuListCtx ctx;
        memset(&ctx, 0, sizeof(ctx));
        ctx.pid = pid;
        ctx.proc_start = cua_sl_proc_start_token(pid);
        ctx.deadline_sec = CACurrentMediaTime() + ((timeout_ms > 0 ? timeout_ms : 250) / 1000.0);
        ctx.out = out;
        ctx.cap = cap;
        ctx.terms = terms;

        CFArrayRef tarr = (CFArrayRef)titles;
        CFIndex tn = CFArrayGetCount(tarr);
        // Skip index 0 (Apple menu: belongs to the system).
        for (CFIndex i = 1; i < tn && ctx.count < ctx.cap && !ctx.timed_out; i++) {
            AXUIElementRef top = (AXUIElementRef)CFArrayGetValueAtIndex(tarr, i);
            NSString *top_name = ax_copy_string_single(top, kAXTitleAttribute);
            if (!top_name || top_name.length == 0) continue;
            CFTypeRef sub = NULL;
            if (AXUIElementCopyAttributeValue(top, kAXChildrenAttribute, &sub) == kAXErrorSuccess && sub) {
                if (CFGetTypeID(sub) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)sub) > 0) {
                    AXUIElementRef menu = (AXUIElementRef)CFArrayGetValueAtIndex((CFArrayRef)sub, 0);
                    cua_walk_closed_menu(&ctx, menu, top_name, 0);
                }
                CFRelease(sub);
            }
        }

        CFRelease(titles);
        CFRelease(bar);
        CFRelease(app);
        return ctx.count;
    }
}

typedef struct {
    NSString      *want_clean;
    double         deadline_sec;
    int            best_rank;
    int            match_count;
    AXUIElementRef best_item;
    __unsafe_unretained NSMutableArray<NSString *> *match_paths;
} CuaMenuFindLeafCtx;

static void cua_find_closed_menu_leaf(CuaMenuFindLeafCtx *ctx, AXUIElementRef menu, NSString *prefix, int depth) {
    if (!menu || depth >= CUA_CLOSED_MENU_MAX_DEPTH || CACurrentMediaTime() > ctx->deadline_sec) return;
    CFTypeRef ch = NULL;
    if (AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute, &ch) != kAXErrorSuccess || !ch) return;
    if (CFGetTypeID(ch) != CFArrayGetTypeID()) { CFRelease(ch); return; }

    CFArrayRef arr = (CFArrayRef)ch;
    CFIndex n = CFArrayGetCount(arr);
    if (n <= 0 || n > CUA_CLOSED_MENU_MAX_ITEMS) { CFRelease(ch); return; }

    for (CFIndex i = 0; i < n; i++) {
        if (CACurrentMediaTime() > ctx->deadline_sec) break;
        AXUIElementRef item = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
        CFArrayRef vals = NULL;
        if (AXUIElementCopyMultipleAttributeValues(item, g_batch_attrs_menu_cmd, 0, &vals) != kAXErrorSuccess || !vals) {
            if (vals) CFRelease(vals);
            continue;
        }
        if (CFArrayGetCount(vals) < MC_COUNT) { CFRelease(vals); continue; }
        NSString *role_s = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, MC_ROLE));
        NSString *title = cf_to_nsstring_strict(CFArrayGetValueAtIndex(vals, MC_TITLE));
        if (!role_s || ![role_s isEqualToString:@"AXMenuItem"] || !title || title.length == 0) {
            CFRelease(vals);
            continue;
        }
        NSString *clean_t = [title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *full_path = [NSString stringWithFormat:@"%@ > %@", prefix, clean_t];
        CFTypeRef sub_ref = CFArrayGetValueAtIndex(vals, MC_CHILDREN);
        if (sub_ref && sub_ref != kCFNull && CFGetTypeID(sub_ref) == CFArrayGetTypeID() &&
            CFArrayGetCount((CFArrayRef)sub_ref) > 0) {
            AXUIElementRef submenu = (AXUIElementRef)CFArrayGetValueAtIndex((CFArrayRef)sub_ref, 0);
            cua_find_closed_menu_leaf(ctx, submenu, full_path, depth + 1);
            CFRelease(vals);
            continue;
        }

        NSString *cand_clean = cua_clean_menu_name(clean_t);
        int rank = 0;
        if ([cand_clean isEqualToString:ctx->want_clean]) rank = 3;
        else if ([cand_clean hasPrefix:ctx->want_clean]) rank = 2;
        else if ([cand_clean containsString:ctx->want_clean]) rank = 1;
        if (rank > 0) {
            if (rank > ctx->best_rank) {
                if (ctx->best_item) CFRelease(ctx->best_item);
                ctx->best_item = (AXUIElementRef)CFRetain(item);
                ctx->best_rank = rank;
                ctx->match_count = 1;
                [ctx->match_paths removeAllObjects];
                [ctx->match_paths addObject:full_path];
            } else if (rank == ctx->best_rank) {
                ctx->match_count++;
                if (ctx->match_paths.count < 4) [ctx->match_paths addObject:full_path];
            }
        }
        CFRelease(vals);
    }
    CFRelease(ch);
}

static int32_t cua_press_menu_leaf(AXUIElementRef match, NSString *want, char *err_out, int32_t err_cap) {
    // macOS AXPress on a disabled AXMenuItem returns kAXErrorSuccess while doing
    // nothing; report an explicit error instead of silently lying to the agent.
    CFTypeRef en_val = NULL;
    if (AXUIElementCopyAttributeValue(match, kAXEnabledAttribute, &en_val) == kAXErrorSuccess && en_val) {
        bool is_disabled = (CFGetTypeID(en_val) == CFBooleanGetTypeID() && !CFBooleanGetValue((CFBooleanRef)en_val));
        CFRelease(en_val);
        if (is_disabled) {
            NSString *msg = [NSString stringWithFormat:@"menu item is disabled: %@ (app may need foreground or document focus)", want];
            copy_cstr(err_out, (size_t)err_cap, msg);
            return CUA_ACT_FAILED;
        }
    }
    AXError perr = AXUIElementPerformAction(match, kAXPressAction);
    if (perr == kAXErrorSuccess) return CUA_ACT_OK_VERIFIED;
    if (perr == kAXErrorCannotComplete) {
        // Menu commands like File > Open... / Export... block the app's run loop on a modal sheet.
        return CUA_ACT_OK_UNVERIFIED;
    }
    copy_lit(err_out, err_cap, "menu item press failed");
    return CUA_ACT_FAILED;
}

// Semantically invokes an application menu path ("File > Export > PDF...") or a unique
// leaf command name ("Export as PDF") via AXMenuBar without opening any menus.
int32_t cua_hal_ax_invoke_menu(int32_t pid, const char *menu_path, char *err_out, int32_t err_cap) {
    copy_lit(err_out, err_cap, "");
    if (pid <= 0 || !menu_path || !menu_path[0]) {
        copy_lit(err_out, err_cap, "menu path is required");
        return CUA_ACT_FAILED;
    }
    if (cua_hal_is_security_prompt_pid(pid)) {
        copy_lit(err_out, err_cap, "refused on security prompt");
        return CUA_ACT_POLICY_REFUSED;
    }
    init_batch_attr_arrays();
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:menu_path];
        NSArray<NSString *> *raw_parts = [path componentsSeparatedByString:@">"];
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (NSString *p in raw_parts) {
            NSString *t = [p stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (t.length > 0) [parts addObject:t];
        }
        if (parts.count == 0) {
            copy_lit(err_out, err_cap, "empty menu path");
            return CUA_ACT_FAILED;
        }

        AXUIElementRef app = AXUIElementCreateApplication(pid);
        if (!app) return CUA_ACT_FAILED;
        AXUIElementSetMessagingTimeout(app, 0.5f);

        CFTypeRef bar = NULL;
        if (AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute, &bar) != kAXErrorSuccess || !bar) {
            CFRelease(app);
            copy_lit(err_out, err_cap, "app has no accessible menu bar");
            return CUA_ACT_FAILED;
        }

        // Single command name without ">": resolve directly across closed menus (skipping Apple menu).
        if (parts.count == 1) {
            NSString *want = parts[0];
            NSString *want_clean = cua_clean_menu_name(want);
            CFTypeRef titles = NULL;
            if (AXUIElementCopyAttributeValue((AXUIElementRef)bar, kAXChildrenAttribute, &titles) == kAXErrorSuccess &&
                titles && CFGetTypeID(titles) == CFArrayGetTypeID()) {
                NSMutableArray<NSString *> *paths = [NSMutableArray array];
                CuaMenuFindLeafCtx fctx = {
                    .want_clean = want_clean,
                    .deadline_sec = CACurrentMediaTime() + 0.25,
                    .best_rank = 0,
                    .match_count = 0,
                    .best_item = NULL,
                    .match_paths = paths,
                };
                CFArrayRef tarr = (CFArrayRef)titles;
                for (CFIndex i = 1; i < CFArrayGetCount(tarr); i++) {
                    AXUIElementRef top = (AXUIElementRef)CFArrayGetValueAtIndex(tarr, i);
                    NSString *top_name = ax_copy_string_single(top, kAXTitleAttribute);
                    if (!top_name || top_name.length == 0) continue;
                    CFTypeRef sub = NULL;
                    if (AXUIElementCopyAttributeValue(top, kAXChildrenAttribute, &sub) == kAXErrorSuccess && sub) {
                        if (CFGetTypeID(sub) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)sub) > 0) {
                            AXUIElementRef menu = (AXUIElementRef)CFArrayGetValueAtIndex((CFArrayRef)sub, 0);
                            cua_find_closed_menu_leaf(&fctx, menu, top_name, 0);
                        }
                        CFRelease(sub);
                    }
                }
                CFRelease(titles);
                if (fctx.best_item) {
                    if (fctx.match_count == 1) {
                        int32_t rc = cua_press_menu_leaf(fctx.best_item, want, err_out, err_cap);
                        CFRelease(fctx.best_item);
                        CFRelease(bar);
                        CFRelease(app);
                        return rc;
                    }
                    NSString *joined = [paths componentsJoinedByString:@", "];
                    NSString *msg = [NSString stringWithFormat:@"ambiguous menu command %@ (matches: %@)", want, joined];
                    copy_cstr(err_out, (size_t)err_cap, msg);
                    CFRelease(fctx.best_item);
                    CFRelease(bar);
                    CFRelease(app);
                    return CUA_ACT_FAILED;
                }
            } else if (titles) {
                CFRelease(titles);
            }
        }

        AXUIElementRef container = (AXUIElementRef)bar; // +1

        for (NSUInteger depth = 0; depth < parts.count; depth++) {
            NSString *want = parts[depth];
            CFTypeRef ch = NULL;
            if (AXUIElementCopyAttributeValue(container, kAXChildrenAttribute, &ch) != kAXErrorSuccess || !ch || CFGetTypeID(ch) != CFArrayGetTypeID()) {
                if (ch) CFRelease(ch);
                CFRelease(container);
                CFRelease(app);
                copy_lit(err_out, err_cap, "menu level has no children");
                return CUA_ACT_FAILED;
            }
            CFArrayRef arr = (CFArrayRef)ch;
            AXUIElementRef match = NULL;
            int best_rank = 0; // 3 = exact, 2 = prefix, 1 = contains
            NSString *want_l = cua_clean_menu_name(want);
            for (CFIndex i = 0; i < CFArrayGetCount(arr); i++) {
                AXUIElementRef item = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
                NSString *t = ax_copy_string_single(item, kAXTitleAttribute) ?: @"";
                NSString *tl = cua_clean_menu_name(t);
                int rank = 0;
                if ([tl isEqualToString:want_l]) rank = 3;
                else if ([tl hasPrefix:want_l]) rank = 2;
                else if ([tl containsString:want_l]) rank = 1;
                if (rank > best_rank) {
                    if (match) CFRelease(match);
                    match = (AXUIElementRef)CFRetain(item);
                    best_rank = rank;
                    if (rank == 3) break;
                }
            }
            CFRelease(ch);
            if (!match) {
                CFRelease(container);
                CFRelease(app);
                NSString *msg = [NSString stringWithFormat:@"menu item not found: %@", want];
                copy_cstr(err_out, (size_t)err_cap, msg);
                return CUA_ACT_FAILED;
            }

            if (depth == parts.count - 1) {
                int32_t rc = cua_press_menu_leaf(match, want, err_out, err_cap);
                CFRelease(match);
                CFRelease(container);
                CFRelease(app);
                return rc;
            }

            // Descend into submenu child (AXMenu).
            CFTypeRef sub_ch = NULL;
            AXUIElementRef next_menu = NULL;
            if (AXUIElementCopyAttributeValue(match, kAXChildrenAttribute, &sub_ch) == kAXErrorSuccess && sub_ch && CFGetTypeID(sub_ch) == CFArrayGetTypeID()) {
                CFArrayRef sarr = (CFArrayRef)sub_ch;
                if (CFArrayGetCount(sarr) > 0) {
                    next_menu = (AXUIElementRef)CFRetain(CFArrayGetValueAtIndex(sarr, 0));
                }
            }
            if (sub_ch) CFRelease(sub_ch);
            CFRelease(match);
            CFRelease(container);
            if (!next_menu) {
                CFRelease(app);
                copy_lit(err_out, err_cap, "submenu missing");
                return CUA_ACT_FAILED;
            }
            container = next_menu;
        }
        CFRelease(container);
        CFRelease(app);
        return CUA_ACT_FAILED;
    }
}

static bool ax_menu_walk_shortcut(
    AXUIElementRef container,
    unichar want_ch,
    uint32_t want_ax_mods,
    int depth,
    int *budget,
    AXUIElementRef *out_match,
    bool *out_saw_disabled
) {
    if (!container || depth > 3 || *budget <= 0) return false;
    CFTypeRef ch = NULL;
    if (AXUIElementCopyAttributeValue(container, kAXChildrenAttribute, &ch) != kAXErrorSuccess || !ch) {
        return false;
    }
    if (CFGetTypeID(ch) != CFArrayGetTypeID()) {
        CFRelease(ch);
        return false;
    }
    CFArrayRef arr = (CFArrayRef)ch;
    CFIndex n = CFArrayGetCount(arr);
    CFIndex start = (depth == 0 && n > 1) ? 1 : 0; // Skip Apple menu at bar index 0
    for (CFIndex i = start; i < n && *budget > 0; i++) {
        (*budget)--;
        AXUIElementRef item = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
        if (depth >= 1) {
            NSString *cmd_char = ax_copy_string_single(item, kAXMenuItemCmdCharAttribute);
            if (cmd_char && cmd_char.length == 1) {
                unichar c = [[cmd_char uppercaseString] characterAtIndex:0];
                if (c == want_ch) {
                    uint32_t item_mods = 0;
                    CFTypeRef mv = NULL;
                    if (AXUIElementCopyAttributeValue(item, kAXMenuItemCmdModifiersAttribute, &mv) == kAXErrorSuccess && mv) {
                        if (CFGetTypeID(mv) == CFNumberGetTypeID()) {
                            int32_t m_int = 0;
                            if (CFNumberGetValue((CFNumberRef)mv, kCFNumberSInt32Type, &m_int) && m_int >= 0) {
                                item_mods = (uint32_t)m_int;
                            }
                        }
                        CFRelease(mv);
                    }
                    if (item_mods == want_ax_mods) {
                        bool enabled = true;
                        CFTypeRef ev = NULL;
                        if (AXUIElementCopyAttributeValue(item, kAXEnabledAttribute, &ev) == kAXErrorSuccess && ev) {
                            if (CFGetTypeID(ev) == CFBooleanGetTypeID()) {
                                enabled = CFBooleanGetValue((CFBooleanRef)ev);
                            }
                            CFRelease(ev);
                        }
                        if (enabled) {
                            *out_match = (AXUIElementRef)CFRetain(item);
                            CFRelease(ch);
                            return true;
                        }
                        if (out_saw_disabled) *out_saw_disabled = true;
                    }
                }
            }
        }
        // Descend into submenu (AXMenuBarItem -> AXMenu -> AXMenuItem -> AXMenu)
        if (depth < 3) {
            CFTypeRef sub = NULL;
            if (AXUIElementCopyAttributeValue(item, kAXChildrenAttribute, &sub) == kAXErrorSuccess && sub) {
                if (CFGetTypeID(sub) == CFArrayGetTypeID()) {
                    CFArrayRef sarr = (CFArrayRef)sub;
                    for (CFIndex j = 0; j < CFArrayGetCount(sarr) && *budget > 0; j++) {
                        AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(sarr, j);
                        if (ax_menu_walk_shortcut(child, want_ch, want_ax_mods, depth + 1, budget, out_match, out_saw_disabled)) {
                            CFRelease(sub);
                            CFRelease(ch);
                            return true;
                        }
                    }
                }
                CFRelease(sub);
            }
        }
    }
    CFRelease(ch);
    return false;
}

// Language-independent AppKit menu shortcut invocation via AXMenuBar: matches
// AXMenuItemCmdChar + AXMenuItemCmdModifiers and triggers AXPress in the background.
int32_t cua_hal_ax_invoke_shortcut(
    int32_t pid,
    uint32_t window_id,
    const char *key_char,
    uint32_t mods,
    char *method_out,
    int32_t method_cap
) {
    copy_lit(method_out, method_cap, "");
    if (pid <= 0 || !key_char || !key_char[0] || key_char[1] != '\0') return CUA_ACT_FAILED;
    if ((mods & 8u) == 0) return CUA_ACT_FAILED; // Only Command-based menu shortcuts
    unsigned char raw_c = (unsigned char)key_char[0];
    if (raw_c < 0x21 || raw_c > 0x7e) return CUA_ACT_FAILED;
    if (cua_hal_is_security_prompt_pid(pid)) return CUA_ACT_POLICY_REFUSED;

    // Map CUA mods (1=Shift, 2=Ctrl, 4=Option, 8=Cmd) -> AXMenuItemCmdModifiers
    // (0=Cmd only, 1=Shift, 2=Option, 4=Control, 8=NoCommand).
    uint32_t want_ax_mods = 0;
    if (mods & 1u) want_ax_mods |= kAXMenuItemModifierShift;
    if (mods & 4u) want_ax_mods |= kAXMenuItemModifierOption;
    if (mods & 2u) want_ax_mods |= kAXMenuItemModifierControl;

    @autoreleasepool {
        unichar want_ch = (unichar)toupper(raw_c);
        AXUIElementRef app = AXUIElementCreateApplication(pid);
        if (!app) return CUA_ACT_FAILED;
        AXUIElementSetMessagingTimeout(app, 0.4f);

        CFTypeRef bar = NULL;
        if (AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute, &bar) != kAXErrorSuccess || !bar) {
            CFRelease(app);
            return CUA_ACT_FAILED;
        }
        AXUIElementRef match = NULL;
        bool saw_disabled = false;
        int budget = 320;
        bool found = ax_menu_walk_shortcut((AXUIElementRef)bar, want_ch, want_ax_mods, 0, &budget, &match, &saw_disabled);
        // If the app DOES have this shortcut in its menu bar, but NSMenu validation reports it
        // disabled only because the document window isn't primed as mainWindow in background
        // (e.g. TextEdit Edit > Select All / File > Save), prime the background window once and retry.
        if (!found && saw_disabled && window_id != 0) {
            (void)cua_hal_prime_window(pid, window_id, true);
            usleep(25 * 1000);
            budget = 320;
            found = ax_menu_walk_shortcut((AXUIElementRef)bar, want_ch, want_ax_mods, 0, &budget, &match, NULL);
        }
        CFRelease(bar);
        CFRelease(app);
        if (!found || !match) return CUA_ACT_FAILED;

        AXError perr = AXUIElementPerformAction(match, kAXPressAction);
        CFRelease(match);
        if (perr == kAXErrorSuccess) {
            copy_lit(method_out, method_cap, "ax_menu_shortcut");
            return CUA_ACT_OK_VERIFIED;
        }
        return CUA_ACT_FAILED;
    }
}

bool cua_hal_close_window_or_app(int32_t pid, uint32_t window_id, bool close_app, char *err_out, int32_t err_cap) {
    copy_lit(err_out, err_cap, "");
    if (pid <= 0) {
        copy_lit(err_out, err_cap, "invalid pid");
        return false;
    }
    @autoreleasepool {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *bid = app.bundleIdentifier ?: @"";
        // Protect core OS processes from accidental termination.
        if ([bid isEqualToString:@"com.apple.finder"] || [bid isEqualToString:@"com.apple.dock"] ||
            [bid isEqualToString:@"com.apple.loginwindow"] || [bid isEqualToString:@"com.apple.SystemUIServer"] ||
            [bid isEqualToString:@"com.apple.WindowServer"] || cua_hal_is_security_prompt_pid(pid)) {
            if (close_app) {
                copy_lit(err_out, err_cap, "refused to close protected macOS system process");
                return false;
            }
        }
        if (close_app) {
            if (!app || app.terminated) return true;
            return [app terminate];
        }
        AXUIElementRef ax_app = AXUIElementCreateApplication(pid);
        if (!ax_app) return false;
        AXUIElementRef win = ax_window_for_id(ax_app, pid, window_id);
        CFRelease(ax_app);
        if (!win) {
            copy_lit(err_out, err_cap, "window not accessible");
            return false;
        }
        CFTypeRef close_btn = NULL;
        bool ok = false;
        if (AXUIElementCopyAttributeValue(win, kAXCloseButtonAttribute, &close_btn) == kAXErrorSuccess && close_btn) {
            ok = AXUIElementPerformAction((AXUIElementRef)close_btn, kAXPressAction) == kAXErrorSuccess;
            CFRelease(close_btn);
        }
        CFRelease(win);
        if (!ok) copy_lit(err_out, err_cap, "window has no close button");
        return ok;
    }
}

// ── ScreenCaptureKit Per-Window Capture (Filter Cache + Off-Space + SoM JPEG) ─

#define CUA_SCK_CACHE_CAP 32
typedef struct {
    uint32_t         wid;
    CGRect           bounds;
    double           expires_at;
    SCContentFilter *filter;
} CuaSckPlan;

static pthread_mutex_t g_sck_mu = PTHREAD_MUTEX_INITIALIZER;
static CuaSckPlan      g_sck_cache[CUA_SCK_CACHE_CAP];

static SCContentFilter *sck_cache_get(uint32_t wid, CGRect cur_bounds) {
    double now = CACurrentMediaTime();
    SCContentFilter *out = nil;
    pthread_mutex_lock(&g_sck_mu);
    for (int i = 0; i < CUA_SCK_CACHE_CAP; i++) {
        if (g_sck_cache[i].wid == wid && g_sck_cache[i].filter && now < g_sck_cache[i].expires_at) {
            CGRect b = g_sck_cache[i].bounds;
            if (fabs(b.size.width - cur_bounds.size.width) < 1.0 &&
                fabs(b.size.height - cur_bounds.size.height) < 1.0) {
                out = g_sck_cache[i].filter;
                break;
            }
        }
    }
    pthread_mutex_unlock(&g_sck_mu);
    return out;
}

static void sck_cache_evict(uint32_t wid) {
    if (wid == 0) return;
    pthread_mutex_lock(&g_sck_mu);
    for (int i = 0; i < CUA_SCK_CACHE_CAP; i++) {
        if (g_sck_cache[i].wid == wid) {
            g_sck_cache[i].wid = 0;
            g_sck_cache[i].filter = nil;
            g_sck_cache[i].expires_at = 0;
        }
    }
    pthread_mutex_unlock(&g_sck_mu);
}

static void sck_cache_put(uint32_t wid, CGRect bounds, SCContentFilter *filter) {
    if (!filter || wid == 0) return;
    // Keep the SCContentFilter warm across multi-turn agent loops (60s); bounds mismatch
    // or a capture error evicts it immediately, avoiding 100-250ms SCShareableContent XPC stalls.
    double exp = CACurrentMediaTime() + 60.0;
    pthread_mutex_lock(&g_sck_mu);
    int slot = 0;
    for (int i = 0; i < CUA_SCK_CACHE_CAP; i++) {
        if (g_sck_cache[i].wid == wid || g_sck_cache[i].filter == nil) {
            slot = i;
            break;
        }
        if (g_sck_cache[i].expires_at < g_sck_cache[slot].expires_at) slot = i;
    }
    g_sck_cache[slot].wid = wid;
    g_sck_cache[slot].bounds = bounds;
    g_sck_cache[slot].expires_at = exp;
    g_sck_cache[slot].filter = filter;
    pthread_mutex_unlock(&g_sck_mu);
}

// Captures `window_id` into a +1 CGImageRef using ScreenCaptureKit (occluded-safe,
// showsCursor=NO to avoid SCK coordinate shrink bug) with SkyLight off-Space fallback.
// Exported (non-static) so macos_cua_recorder.m can capture CGImageRef directly with zero JPEG encode/decode.
CGImageRef cua_capture_window_cgimage(uint32_t window_id, int32_t max_w, int32_t max_h) {
    if (window_id == 0) return NULL;
    if (!CGPreflightScreenCaptureAccess()) return NULL;

    @autoreleasepool {
        CGRect cur_bounds = CGRectZero;
        bool has_bounds = cua_window_bounds(window_id, &cur_bounds);

        // Fast synchronous SkyLight WindowServer hardware capture (~5-18ms, native Retina,
        // occluded-safe & off-Space-safe, zero SCShareableContent XPC enumeration stall).
        // Verify aspect matches logical window bounds within 4% so shadow framing can never skew coords.
        CGImageRef hw = cua_sl_capture_window_hw(window_id);
        if (hw) {
            bool aspect_ok = true;
            if (has_bounds && cur_bounds.size.width > 16.0 && cur_bounds.size.height > 16.0) {
                double win_ar = cur_bounds.size.width / cur_bounds.size.height;
                double img_ar = (double)CGImageGetWidth(hw) / (double)CGImageGetHeight(hw);
                if (fabs(img_ar - win_ar) / win_ar > 0.04) aspect_ok = false;
            }
            if (aspect_ok) return hw;
            CGImageRelease(hw);
        }

        SCContentFilter *cached = has_bounds ? sck_cache_get(window_id, cur_bounds) : nil;
        __block CGImageRef captured = NULL;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);

        void (^run_shot)(SCContentFilter *, CGRect) = ^(SCContentFilter *filter, CGRect frame) {
            SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
            float pps = (float)fmax(1.0, (double)filter.pointPixelScale);
            float w = (float)fmax(frame.size.width * pps, 64.0);
            float h = (float)fmax(frame.size.height * pps, 64.0);
            float mw = (max_w > 0) ? (float)max_w : 1280.0f;
            float mh = (max_h > 0) ? (float)max_h : 900.0f;
            float scale = fminf(1.0f, fminf(mw / w, mh / h));
            cfg.width = (size_t)fmaxf(64.0f, roundf(w * scale));
            cfg.height = (size_t)fmaxf(64.0f, roundf(h * scale));
            cfg.showsCursor = NO; // MANDATORY: showsCursor=YES shrinks window & corrupts coordinates!

            [SCScreenshotManager captureImageWithFilter:filter
                                          configuration:cfg
                                      completionHandler:^(CGImageRef image, NSError *capErr) {
                if (!capErr && image) {
                    captured = CGImageRetain(image);
                }
                dispatch_semaphore_signal(sem);
            }];
        };

        if (cached) {
            run_shot(cached, cur_bounds);
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)));
            if (captured) return captured;
            // Stale cached filter failed: evict and fall through to fresh SCShareableContent once.
            sck_cache_evict(window_id);
        }

        {
            [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *error) {
                if (error || !content) {
                    dispatch_semaphore_signal(sem);
                    return;
                }
                SCWindow *target = nil;
                for (SCWindow *w in content.windows) {
                    if (w.windowID == window_id) {
                        target = w;
                        break;
                    }
                }
                if (!target) {
                    dispatch_semaphore_signal(sem);
                    return;
                }
                SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target];
                sck_cache_put(window_id, target.frame, filter);
                run_shot(filter, target.frame);
            }];
        }

        // Uncached SCShareableContent can trigger macOS Sequoia's monthly re-consent prompt;
        // give the user enough time to answer it instead of timing out at 2.5s.
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)));
        if (captured) return captured;

        // Secondary fallback: SkyLight hardware window capture.
        return cua_sl_capture_window_hw(window_id);
    }
}

// For the recorder: one window's pixels as a +1 image with its alpha intact.
CGImageRef cua_capture_window_image(uint32_t window_id, int32_t max_w, int32_t max_h) {
    return cua_capture_window_cgimage(window_id, max_w, max_h);
}

// Encodes `img` (optionally downscaled + Set-of-Marks annotated) into a malloc'd JPEG buffer.
int32_t cua_encode_cgimage_jpeg(
    CGImageRef img,
    int32_t max_dim,
    int32_t quality,
    const CuaSomBox *som_boxes,
    int32_t som_count,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
) {
    if (!img || !out_bytes) return 0;
    *out_bytes = NULL;
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;

    @autoreleasepool {
        size_t iw = CGImageGetWidth(img);
        size_t ih = CGImageGetHeight(img);
        if (iw == 0 || ih == 0) return 0;

        int32_t cap_dim = (max_dim > 64) ? max_dim : 1280;
        double scale = fmin(1.0, (double)cap_dim / (double)fmax((double)iw, (double)ih));
        size_t dw = (size_t)fmax(1.0, round((double)iw * scale));
        size_t dh = (size_t)fmax(1.0, round((double)ih * scale));

        CGImageRef to_encode = img;
        CGImageRef owned_rendered = NULL;

        if (scale < 0.999 || (som_boxes && som_count > 0)) {
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef ctx = CGBitmapContextCreate(
                NULL, dw, dh, 8, dw * 4, cs,
                (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast)
            );
            CGColorSpaceRelease(cs);
            if (ctx) {
                CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)dw, (CGFloat)dh), img);

                // Optional Set-of-Marks (SoM) crisp bounding boxes + @ref tags for visual grounding.
                if (som_boxes && som_count > 0) {
                    NSFont *font = [NSFont monospacedSystemFontOfSize:10.5 weight:NSFontWeightSemibold];
                    NSDictionary *attrs = @{
                        NSFontAttributeName: font,
                        NSForegroundColorAttributeName: [NSColor whiteColor],
                    };
                    NSGraphicsContext *nsctx = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
                    [NSGraphicsContext saveGraphicsState];
                    [NSGraphicsContext setCurrentContext:nsctx];

                    CGColorRef stroke = CGColorCreateSRGB(0.02, 0.59, 0.41, 0.90);
                    CGColorRef tag_bg = CGColorCreateSRGB(0.07, 0.09, 0.11, 0.88);
                    for (int32_t i = 0; i < som_count && i < 120; i++) {
                        CuaSomBox b = som_boxes[i];
                        if (b.w <= 0.001f || b.h <= 0.001f) continue;
                        CGFloat rx = b.x * (CGFloat)dw;
                        CGFloat ry = (1.0 - b.y - b.h) * (CGFloat)dh; // flip top-left -> y-up
                        CGFloat rw = b.w * (CGFloat)dw;
                        CGFloat rh = b.h * (CGFloat)dh;

                        CGContextSetStrokeColorWithColor(ctx, stroke);
                        CGContextSetLineWidth(ctx, 1.25);
                        CGContextStrokeRect(ctx, CGRectMake(rx, ry, rw, rh));

                        NSString *lbl = [NSString stringWithFormat:@"@%u", (unsigned)b.ref];
                        CGSize ts = [lbl sizeWithAttributes:attrs];
                        CGFloat tw = ts.width + 6.0;
                        CGFloat th = ts.height + 2.0;
                        CGFloat tx = rx;
                        CGFloat ty = ry + rh - th;
                        // For short single-line OCR text (e.g. bio emails/handles), place the @ref
                        // badge just to the left (or above) so it never obscures the text itself.
                        if (rh < th + 5.0) {
                            if (rx >= tw + 3.0) {
                                tx = rx - tw - 2.0;
                                ty = ry + (rh - th) * 0.5;
                            } else if (ry + rh + th + 2.0 <= (CGFloat)dh) {
                                tx = rx;
                                ty = ry + rh + 1.0;
                            }
                        }
                        tx = fmax(1.0, fmin((CGFloat)dw - tw - 1.0, tx));
                        ty = fmax(1.0, fmin((CGFloat)dh - th - 1.0, ty));
                        CGRect pill = CGRectMake(tx, ty, tw, th);
                        CGPathRef pp = CGPathCreateWithRoundedRect(pill, 3.0, 3.0, NULL);
                        CGContextSetFillColorWithColor(ctx, tag_bg);
                        CGContextAddPath(ctx, pp);
                        CGContextFillPath(ctx);
                        CGPathRelease(pp);
                        [lbl drawAtPoint:NSMakePoint(tx + 3.0, ty + 1.0) withAttributes:attrs];
                    }
                    CGColorRelease(stroke);
                    CGColorRelease(tag_bg);
                    [NSGraphicsContext restoreGraphicsState];
                }

                owned_rendered = CGBitmapContextCreateImage(ctx);
                CGContextRelease(ctx);
                if (owned_rendered) to_encode = owned_rendered;
            }
        }

        NSMutableData *buf = [NSMutableData dataWithCapacity:32768];
        CGImageDestinationRef dst = CGImageDestinationCreateWithData(
            (__bridge CFMutableDataRef)buf,
            (__bridge CFStringRef)UTTypeJPEG.identifier,
            1,
            NULL
        );
        int32_t out_len = 0;
        if (dst) {
            double q = (quality > 10 && quality <= 100) ? ((double)quality / 100.0) : 0.68;
            NSDictionary *opts = @{ (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(q) };
            CGImageDestinationAddImage(dst, to_encode, (__bridge CFDictionaryRef)opts);
            if (CGImageDestinationFinalize(dst) && buf.length > 0) {
                uint8_t *copy = (uint8_t *)malloc(buf.length);
                if (copy) {
                    memcpy(copy, buf.bytes, buf.length);
                    *out_bytes = copy;
                    out_len = (int32_t)buf.length;
                    if (out_w) *out_w = (int32_t)dw;
                    if (out_h) *out_h = (int32_t)dh;
                }
            }
            CFRelease(dst);
        }
        if (owned_rendered) CGImageRelease(owned_rendered);
        return out_len;
    }
}

typedef struct {
    uint32_t wid;
    float    x, y, w, h;
} CuaPhoneRectSlot;

static pthread_mutex_t g_phone_rect_mu = PTHREAD_MUTEX_INITIALIZER;
static CuaPhoneRectSlot g_phone_rect_cache[8];

static void cua_phone_rect_put(uint32_t wid, float x, float y, float w, float h) {
    if (wid == 0 || w < 0.08f || h < 0.15f) return;
    pthread_mutex_lock(&g_phone_rect_mu);
    int slot = 0;
    for (int i = 0; i < 8; i++) {
        if (g_phone_rect_cache[i].wid == wid || g_phone_rect_cache[i].wid == 0) {
            slot = i;
            break;
        }
    }
    g_phone_rect_cache[slot].wid = wid;
    g_phone_rect_cache[slot].x = x;
    g_phone_rect_cache[slot].y = y;
    g_phone_rect_cache[slot].w = w;
    g_phone_rect_cache[slot].h = h;
    pthread_mutex_unlock(&g_phone_rect_mu);
}

bool cua_hal_get_mirror_phone_rect(uint32_t window_id, float *out_x, float *out_y, float *out_w, float *out_h) {
    if (window_id == 0) return false;
    bool ok = false;
    pthread_mutex_lock(&g_phone_rect_mu);
    for (int i = 0; i < 8; i++) {
        if (g_phone_rect_cache[i].wid == window_id && g_phone_rect_cache[i].w > 0.08f && g_phone_rect_cache[i].h > 0.15f) {
            if (out_x) *out_x = g_phone_rect_cache[i].x;
            if (out_y) *out_y = g_phone_rect_cache[i].y;
            if (out_w) *out_w = g_phone_rect_cache[i].w;
            if (out_h) *out_h = g_phone_rect_cache[i].h;
            ok = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_phone_rect_mu);
    return ok;
}

static bool cua_find_uniform_canvas_content_rect(CGImageRef img, CGRect *out_rect);

int32_t cua_hal_capture_window_jpeg(
    uint32_t window_id,
    int32_t max_dim,
    int32_t quality,
    const CuaSomBox *som_boxes,
    int32_t som_count,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
) {
    int32_t dim = (max_dim > 64) ? max_dim : 1280;
    CGImageRef img = cua_capture_window_cgimage(window_id, dim, dim);
    if (!img) return 0;
    int32_t n = cua_encode_cgimage_jpeg(img, dim, quality, som_boxes, som_count, out_bytes, out_w, out_h);
    CGImageRelease(img);
    return n;
}

int32_t cua_hal_capture_window_jpeg_region(
    uint32_t window_id,
    int32_t max_dim,
    int32_t quality,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    bool trim_canvas,
    const CuaSomBox *som_boxes,
    int32_t som_count,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
) {
    int32_t dim = (max_dim > 64) ? max_dim : 1280;
    CGImageRef img = cua_capture_window_cgimage(window_id, 2200, 2000);
    if (!img) return 0;
    @autoreleasepool {
        float cx = fmaxf(0.0f, fminf(0.95f, crop_x));
        float cy = fmaxf(0.0f, fminf(0.95f, crop_y));
        float cw = (crop_w > 0.05f) ? fminf(crop_w, 1.0f - cx) : (1.0f - cx);
        float ch = (crop_h > 0.05f) ? fminf(crop_h, 1.0f - cy) : (1.0f - cy);

        CGImageRef work_img = img;
        CGImageRef owned_crop = NULL;
        CGImageRef owned_trim = NULL;
        size_t full_w = CGImageGetWidth(img);
        size_t full_h = CGImageGetHeight(img);
        bool do_crop = (cx > 0.001f || cy > 0.001f || cw < 0.999f || ch < 0.999f);
        if (do_crop && full_w > 32 && full_h > 32) {
            CGRect r = CGRectMake(
                floor((double)full_w * cx),
                floor((double)full_h * cy),
                fmax(16.0, floor((double)full_w * cw)),
                fmax(16.0, floor((double)full_h * ch))
            );
            owned_crop = CGImageCreateWithImageInRect(img, r);
            if (owned_crop) {
                work_img = owned_crop;
                cx = (float)(r.origin.x / (double)full_w);
                cy = (float)(r.origin.y / (double)full_h);
                cw = (float)(r.size.width / (double)full_w);
                ch = (float)(r.size.height / (double)full_h);
            } else {
                cx = 0.0f; cy = 0.0f; cw = 1.0f; ch = 1.0f;
            }
        } else {
            cx = 0.0f; cy = 0.0f; cw = 1.0f; ch = 1.0f;
        }

        if (trim_canvas) {
            CGRect trim_r = CGRectZero;
            if (cua_find_uniform_canvas_content_rect(work_img, &trim_r)) {
                size_t ww = CGImageGetWidth(work_img);
                size_t wh = CGImageGetHeight(work_img);
                owned_trim = CGImageCreateWithImageInRect(work_img, trim_r);
                if (owned_trim && ww > 0 && wh > 0) {
                    cx = cx + (float)(trim_r.origin.x / (double)ww) * cw;
                    cy = cy + (float)(trim_r.origin.y / (double)wh) * ch;
                    cw = (float)(trim_r.size.width / (double)ww) * cw;
                    ch = (float)(trim_r.size.height / (double)wh) * ch;
                    work_img = owned_trim;
                    cua_phone_rect_put(window_id, cx, cy, cw, ch);
                }
            }
        }

        // Remap Set-of-Marks boxes from full-window 0..1 coordinates into the cropped phone frame.
        CuaSomBox remapped[128];
        int32_t rcount = 0;
        if (som_boxes && som_count > 0 && cw > 0.01f && ch > 0.01f) {
            for (int32_t i = 0; i < som_count && rcount < 128; i++) {
                CuaSomBox b = som_boxes[i];
                float bx = (b.x - cx) / cw;
                float by = (b.y - cy) / ch;
                float bw = b.w / cw;
                float bh = b.h / ch;
                if (bx + bw <= 0.0f || by + bh <= 0.0f || bx >= 1.0f || by >= 1.0f) continue;
                remapped[rcount].x = fmaxf(0.0f, bx);
                remapped[rcount].y = fmaxf(0.0f, by);
                remapped[rcount].w = fminf(1.0f - remapped[rcount].x, bw);
                remapped[rcount].h = fminf(1.0f - remapped[rcount].y, bh);
                remapped[rcount].ref = b.ref;
                rcount++;
            }
        }

        int32_t n = cua_encode_cgimage_jpeg(
            work_img, dim, quality,
            rcount > 0 ? remapped : NULL, rcount,
            out_bytes, out_w, out_h
        );
        if (owned_trim) CGImageRelease(owned_trim);
        if (owned_crop) CGImageRelease(owned_crop);
        CGImageRelease(img);
        return n;
    }
}

static int32_t cua_stitch_filmstrip_jpeg(
    CGImageRef *frames,
    int32_t got,
    int32_t cap_w,
    int32_t quality,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
) {
    if (!frames || got <= 0 || !out_bytes) return 0;
    if (got == 1) {
        return cua_encode_cgimage_jpeg(frames[0], cap_w, quality, NULL, 0, out_bytes, out_w, out_h);
    }

    size_t fw0 = CGImageGetWidth(frames[0]);
    size_t fh0 = CGImageGetHeight(frames[0]);
    if (fw0 == 0 || fh0 == 0) return 0;

    const int32_t gap = 8;
    int32_t max_tile_w = (cap_w - gap * (got - 1)) / got;
    if (max_tile_w < 64) max_tile_w = 64;
    double scale = fmin(1.0, (double)max_tile_w / (double)fw0);
    size_t tile_w = (size_t)fmax(32.0, round((double)fw0 * scale));
    size_t tile_h = (size_t)fmax(32.0, round((double)fh0 * scale));
    if (tile_h > 960) {
        double hs = 960.0 / (double)tile_h;
        tile_h = 960;
        tile_w = (size_t)fmax(32.0, round((double)tile_w * hs));
    }

    size_t strip_w = tile_w * (size_t)got + (size_t)(gap * (got - 1));
    size_t strip_h = tile_h;

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(
        NULL, strip_w, strip_h, 8, strip_w * 4, cs,
        (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast)
    );
    CGColorSpaceRelease(cs);
    if (!ctx) return 0;

    CGContextSetRGBFillColor(ctx, 0.08, 0.08, 0.09, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)strip_w, (CGFloat)strip_h));
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);

    NSFont *font = [NSFont monospacedSystemFontOfSize:13.0 weight:NSFontWeightSemibold];
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [NSColor whiteColor],
    };
    CGColorRef badge_bg = CGColorCreateSRGB(0.07, 0.09, 0.11, 0.86);
    CGColorRef badge_border = CGColorCreateSRGB(1.0, 1.0, 1.0, 0.24);
    NSGraphicsContext *nsctx = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:nsctx];

    for (int32_t f = 0; f < got; f++) {
        CGFloat ox = (CGFloat)f * (CGFloat)(tile_w + (size_t)gap);
        CGContextDrawImage(ctx, CGRectMake(ox, 0, (CGFloat)tile_w, (CGFloat)tile_h), frames[f]);

        NSString *lbl = [NSString stringWithFormat:@"%d", f + 1];
        CGSize ts = [lbl sizeWithAttributes:attrs];
        CGFloat bw = fmax(22.0, ts.width + 12.0);
        CGFloat bh = fmax(22.0, ts.height + 6.0);
        CGFloat bx = ox + 8.0;
        CGFloat by = (CGFloat)tile_h - bh - 8.0;
        CGRect pill = CGRectMake(bx, by, bw, bh);
        CGPathRef pp = CGPathCreateWithRoundedRect(pill, 6.0, 6.0, NULL);
        CGContextSetFillColorWithColor(ctx, badge_bg);
        CGContextAddPath(ctx, pp);
        CGContextFillPath(ctx);
        CGContextSetStrokeColorWithColor(ctx, badge_border);
        CGContextSetLineWidth(ctx, 1.0);
        CGContextAddPath(ctx, pp);
        CGContextStrokePath(ctx);
        CGPathRelease(pp);
        [lbl drawAtPoint:NSMakePoint(bx + (bw - ts.width) * 0.5, by + (bh - ts.height) * 0.5) withAttributes:attrs];
    }

    [NSGraphicsContext restoreGraphicsState];
    CGColorRelease(badge_bg);
    CGColorRelease(badge_border);

    CGImageRef strip_img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!strip_img) return 0;

    NSMutableData *buf = [NSMutableData dataWithCapacity:65536];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)buf,
        (__bridge CFStringRef)UTTypeJPEG.identifier,
        1,
        NULL
    );
    int32_t out_len = 0;
    if (dst) {
        double q = (quality > 10 && quality <= 100) ? ((double)quality / 100.0) : 0.70;
        NSDictionary *opts = @{ (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(q) };
        CGImageDestinationAddImage(dst, strip_img, (__bridge CFDictionaryRef)opts);
        if (CGImageDestinationFinalize(dst) && buf.length > 0) {
            uint8_t *copy = (uint8_t *)malloc(buf.length);
            if (copy) {
                memcpy(copy, buf.bytes, buf.length);
                *out_bytes = copy;
                out_len = (int32_t)buf.length;
                if (out_w) *out_w = (int32_t)strip_w;
                if (out_h) *out_h = (int32_t)strip_h;
            }
        }
        CFRelease(dst);
    }
    CGImageRelease(strip_img);
    return out_len;
}

int32_t cua_hal_capture_window_filmstrip_jpeg(
    uint32_t window_id,
    int32_t max_width,
    int32_t quality,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    bool trim_canvas,
    int32_t frame_count,
    int32_t interval_ms,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
) {
    if (!out_bytes || window_id == 0) return 0;
    *out_bytes = NULL;
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;

    int32_t nframes = frame_count < 2 ? 2 : (frame_count > 4 ? 4 : frame_count);
    int32_t iv_ms = interval_ms < 150 ? 150 : (interval_ms > 2000 ? 2000 : interval_ms);
    int32_t cap_w = (max_width >= 240) ? max_width : 1440;

    @autoreleasepool {
        CGImageRef frames[4] = { NULL, NULL, NULL, NULL };
        int32_t got = 0;
        bool has_trim = false;
        CGRect cached_trim = CGRectZero;
        size_t cached_ww = 0, cached_wh = 0;

        float cx = fmaxf(0.0f, fminf(0.95f, crop_x));
        float cy = fmaxf(0.0f, fminf(0.95f, crop_y));
        float cw = (crop_w > 0.05f) ? fminf(crop_w, 1.0f - cx) : (1.0f - cx);
        float ch = (crop_h > 0.05f) ? fminf(crop_h, 1.0f - cy) : (1.0f - cy);
        bool do_crop = (cx > 0.001f || cy > 0.001f || cw < 0.999f || ch < 0.999f);

        for (int32_t f = 0; f < nframes; f++) {
            if (f > 0) usleep((useconds_t)iv_ms * 1000);
            CGImageRef raw = cua_capture_window_cgimage(window_id, 1440, 1440);
            if (!raw) continue;

            CGImageRef work_img = raw;
            CGImageRef owned_crop = NULL;
            CGImageRef owned_trim = NULL;
            size_t full_w = CGImageGetWidth(raw);
            size_t full_h = CGImageGetHeight(raw);
            if (do_crop && full_w > 32 && full_h > 32) {
                CGRect r = CGRectMake(
                    floor((double)full_w * cx),
                    floor((double)full_h * cy),
                    fmax(16.0, floor((double)full_w * cw)),
                    fmax(16.0, floor((double)full_h * ch))
                );
                owned_crop = CGImageCreateWithImageInRect(raw, r);
                if (owned_crop) work_img = owned_crop;
            }
            if (trim_canvas) {
                size_t ww = CGImageGetWidth(work_img);
                size_t wh = CGImageGetHeight(work_img);
                CGRect trim_r = CGRectZero;
                bool ok_trim = false;
                if (has_trim && ww == cached_ww && wh == cached_wh) {
                    trim_r = cached_trim;
                    ok_trim = true;
                } else if (cua_find_uniform_canvas_content_rect(work_img, &trim_r)) {
                    cached_trim = trim_r;
                    cached_ww = ww;
                    cached_wh = wh;
                    has_trim = true;
                    ok_trim = true;
                }
                if (ok_trim) {
                    owned_trim = CGImageCreateWithImageInRect(work_img, trim_r);
                    if (owned_trim) work_img = owned_trim;
                }
            }
            CGImageRetain(work_img);
            frames[got++] = work_img;
            if (owned_trim) CGImageRelease(owned_trim);
            if (owned_crop) CGImageRelease(owned_crop);
            CGImageRelease(raw);
        }

        int32_t out_len = cua_stitch_filmstrip_jpeg(frames, got, cap_w, quality, out_bytes, out_w, out_h);
        for (int32_t f = 0; f < got; f++) CGImageRelease(frames[f]);
        return out_len;
    }
}

void cua_hal_free_bytes(uint8_t *ptr) {
    if (ptr) free(ptr);
}

// ── Apple Vision Neural Engine OCR ───────────────────────────────────────────

static pthread_mutex_t           g_vision_mu = PTHREAD_MUTEX_INITIALIZER;
static VNSequenceRequestHandler *g_vision_seq_handler = nil;

static void cua_vision_perform(CGImageRef img, VNRequest *req) {
    if (!img || !req) return;
    pthread_mutex_lock(&g_vision_mu);
    if (!g_vision_seq_handler) {
        g_vision_seq_handler = [[VNSequenceRequestHandler alloc] init];
    }
    NSError *err = nil;
    [g_vision_seq_handler performRequests:@[req] onCGImage:img error:&err];
    pthread_mutex_unlock(&g_vision_mu);
}

void cua_hal_warm_ocr_async(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
            @autoreleasepool {
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                if (!cs) return;
                CGContextRef ctx = CGBitmapContextCreate(NULL, 64, 64, 8, 64 * 4, cs,
                                                         (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
                CGColorSpaceRelease(cs);
                if (!ctx) return;
                CGImageRef img = CGBitmapContextCreateImage(ctx);
                CGContextRelease(ctx);
                if (!img) return;
                VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
                req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
                req.usesLanguageCorrection = NO;
                cua_vision_perform(img, req);
                CGImageRelease(img);
            }
        });
    });
}

static int compare_ocr_reading_order(const void *a, const void *b) {
    const CuaRawNode *na = (const CuaRawNode *)a;
    const CuaRawNode *nb = (const CuaRawNode *)b;
    float ya = na->y + na->h * 0.5f;
    float yb = nb->y + nb->h * 0.5f;
    float band = fmaxf(0.014f, fminf(na->h, nb->h) * 0.65f);
    if (fabsf(ya - yb) > band) {
        return (ya < yb) ? -1 : 1;
    }
    if (na->x < nb->x) return -1;
    if (na->x > nb->x) return 1;
    return 0;
}

// Fast uniform-border auto-trim for canvas apps like Device Hub where a phone bezel sits
// centered in a large solid dark/light background. Returns true and outputs tight pixel rect
// if trimming removes at least 20% of useless margin pixels before Vision OCR.
static bool cua_find_uniform_canvas_content_rect(CGImageRef img, CGRect *out_rect) {
    if (!img || !out_rect) return false;
    size_t w = CGImageGetWidth(img);
    size_t h = CGImageGetHeight(img);
    if (w < 120 || h < 120) return false;

    // Downsample to a tiny 160x160 RGBA probe (<0.1ms) to detect uniform outer padding cleanly.
    size_t pw = (w > 160) ? 160 : w;
    size_t ph = (h > 160) ? 160 : h;
    uint8_t *buf = (uint8_t *)malloc(pw * ph * 4);
    if (!buf) return false;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        buf, pw, ph, 8, pw * 4, cs,
        (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast)
    );
    CGColorSpaceRelease(cs);
    if (!ctx) {
        free(buf);
        return false;
    }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)pw, (CGFloat)ph), img);
    CGContextRelease(ctx);

    // Sample 4 inset corners to confirm a uniform canvas background (e.g. Device Hub #1d1d1d).
    size_t c_coords[4][2] = {
        {2, 2}, {pw - 3, 2}, {2, ph - 3}, {pw - 3, ph - 3}
    };
    uint8_t cr[4], cg[4], cb[4];
    for (int i = 0; i < 4; i++) {
        size_t off = (c_coords[i][1] * pw + c_coords[i][0]) * 4;
        cr[i] = buf[off + 0];
        cg[i] = buf[off + 1];
        cb[i] = buf[off + 2];
    }
    // Find a corner color matched by at least 3 of 4 corners within +/-8 RGB.
    int bg_idx = -1;
    for (int i = 0; i < 4; i++) {
        int matches = 0;
        for (int j = 0; j < 4; j++) {
            if (abs((int)cr[i] - (int)cr[j]) <= 8 &&
                abs((int)cg[i] - (int)cg[j]) <= 8 &&
                abs((int)cb[i] - (int)cb[j]) <= 8) {
                matches++;
            }
        }
        if (matches >= 3) {
            bg_idx = i;
            break;
        }
    }
    if (bg_idx < 0) {
        free(buf);
        return false;
    }
    int br = cr[bg_idx], bg = cg[bg_idx], bb = cb[bg_idx];

    size_t min_x = pw, max_x = 0, min_y = ph, max_y = 0;
    for (size_t y = 0; y < ph; y++) {
        const uint8_t *row = buf + y * pw * 4;
        for (size_t x = 0; x < pw; x++) {
            const uint8_t *px = row + x * 4;
            if (abs((int)px[0] - br) > 12 ||
                abs((int)px[1] - bg) > 12 ||
                abs((int)px[2] - bb) > 12) {
                if (x < min_x) min_x = x;
                if (x > max_x) max_x = x;
                if (y < min_y) min_y = y;
                if (y > max_y) max_y = y;
            }
        }
    }
    free(buf);

    if (max_x <= min_x + 10 || max_y <= min_y + 10) return false;
    double sx = (double)w / (double)pw;
    double sy = (double)h / (double)ph;
    double pad = 8.0;
    double rx = fmax(0.0, floor((double)min_x * sx - pad));
    double ry = fmax(0.0, floor((double)min_y * sy - pad));
    double rx2 = fmin((double)w, ceil((double)(max_x + 1) * sx + pad));
    double ry2 = fmin((double)h, ceil((double)(max_y + 1) * sy + pad));
    double rw = rx2 - rx;
    double rh = ry2 - ry;
    if (rw < 64.0 || rh < 64.0) return false;
    // Only trim when it meaningfully reduces OCR area (>= 20% empty padding).
    if ((rw * rh) > (double)(w * h) * 0.80) return false;

    *out_rect = CGRectMake(rx, ry, rw, rh);
    return true;
}

// Lightweight (<0.5ms) visual control grounding on a tightly trimmed mirrored iPhone frame:
// 1. Detects unlabeled top nav-bar icons (left back/close, right Search/More) when no OCR text sits there.
// 2. Detects bottom rounded chat/DM/search input composer pills (empty OR pre-filled) and emits a
//    clickable CUA_ROLE_TEXT_FIELD ("Composer") so agents can target `role:"input"` without raw coords.
static void cua_append_mirror_visual_controls(
    CGImageRef phone_img,
    float cx, float cy, float cw, float ch,
    CuaRawNode *out, int32_t *io_count, int32_t cap
) {
    if (!phone_img || !out || !io_count || *io_count >= cap) return;
    size_t iw = CGImageGetWidth(phone_img);
    size_t ih = CGImageGetHeight(phone_img);
    if (iw < 120 || ih < 220 || ih < iw) return; // portrait phone frame only

    const size_t pw = 96, ph = 192;
    uint8_t buf[96 * 192 * 4];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        buf, pw, ph, 8, pw * 4, cs,
        (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast)
    );
    CGColorSpaceRelease(cs);
    if (!ctx) return;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)pw, (CGFloat)ph), phone_img);
    CGContextRelease(ctx);

    int32_t ocr_n = *io_count;
    // 1. Top nav-bar unlabeled icons (inset past the rounded black iPhone bezel:
    //    y in 0.092..0.145, left x in 0.080..0.175, right x in 0.820..0.925).
    struct { float x0, x1; const char *label; } nav_slots[2] = {
        { 0.080f, 0.148f, "top-left icon" },
        { 0.820f, 0.925f, "top-right icon" },
    };
    const float nav_y0 = 0.092f, nav_y1 = 0.145f;
    for (int s = 0; s < 2 && *io_count < cap; s++) {
        float wx0 = cx + nav_slots[s].x0 * cw, wx1 = cx + nav_slots[s].x1 * cw;
        float wy0 = cy + nav_y0 * ch, wy1 = cy + nav_y1 * ch;
        bool has_ocr = false;
        for (int32_t i = 0; i < ocr_n; i++) {
            float nx0 = out[i].x, nx1 = out[i].x + out[i].w;
            float ny0 = out[i].y, ny1 = out[i].y + out[i].h;
            if (nx1 > wx0 && nx0 < wx1 && ny1 > wy0 && ny0 < wy1) {
                has_ocr = true;
                break;
            }
        }
        if (has_ocr) continue;
        size_t bgx = (s == 0) ? (size_t)(0.21f * pw) : (size_t)(0.77f * pw);
        size_t bgy = (size_t)(0.118f * ph);
        const uint8_t *bgp = buf + (bgy * pw + bgx) * 4;
        int br = bgp[0], bg = bgp[1], bb = bgp[2];

        size_t px0 = (size_t)(nav_slots[s].x0 * pw), px1 = (size_t)(nav_slots[s].x1 * pw);
        size_t py0 = (size_t)(nav_y0 * ph), py1 = (size_t)(nav_y1 * ph);
        int total = 0, ink = 0;
        double sum_x = 0.0, sum_y = 0.0;
        for (size_t y = py0; y < py1; y++) {
            const uint8_t *row = buf + y * pw * 4;
            for (size_t x = px0; x < px1; x++) {
                const uint8_t *p = row + x * 4;
                total++;
                int diff = abs((int)p[0] - br) + abs((int)p[1] - bg) + abs((int)p[2] - bb);
                if (diff > 75) {
                    ink++;
                    sum_x += (double)x;
                    sum_y += (double)y;
                }
            }
        }
        if (total > 0 && ink * 200 >= total * 3 && ink * 100 <= total * 55) {
            float icx = (float)((sum_x / (double)ink) / (double)pw);
            float icy = (float)((sum_y / (double)ink) / (double)ph);
            CuaRawNode *n = &out[(*io_count)++];
            memset(n, 0, sizeof(*n));
            n->role = CUA_ROLE_BUTTON;
            n->flags = CUA_FLAG_ENABLED | CUA_FLAG_OCR_DERIVED;
            n->x = cx + fmaxf(0.06f, icx - 0.040f) * cw;
            n->y = cy + fmaxf(0.08f, icy - 0.022f) * ch;
            n->w = 0.08f * cw;
            n->h = 0.044f * ch;
            copy_lit(n->label, sizeof(n->label), nav_slots[s].label);
        }
    }

    // 2. Bottom input composer pill (y in 0.80..0.955, x in 0.10..0.78):
    // Detects subtle rounded pill containers (e.g. #F1F1F2 on white or #2C2C2E on black)
    // whether empty ("Mensaje...") or pre-filled with multi-line draft text.
    bool has_composer = false;
    float comp_py_top = 0.0f, comp_py_h = 0.0f;
    size_t comp_r0 = 0, comp_r1 = 0;
    if (*io_count < cap) {
        const uint8_t *pbg = buf + ((size_t)(0.72f * ph) * pw + (size_t)(0.50f * pw)) * 4;
        int pr = pbg[0], pg = pbg[1], pb = pbg[2];
        size_t bx0 = (size_t)(0.12f * pw), bx1 = (size_t)(0.74f * pw);
        size_t by0 = (size_t)(0.81f * ph), by1 = (size_t)(0.945f * ph);
        size_t first_row = ph, last_row = 0;
        int pill_rows = 0;
        for (size_t y = by0; y < by1; y++) {
            const uint8_t *row = buf + y * pw * 4;
            int hit = 0, span = (int)(bx1 - bx0);
            for (size_t x = bx0; x < bx1; x++) {
                const uint8_t *p = row + x * 4;
                int d = abs((int)p[0] - pr) + abs((int)p[1] - pg) + abs((int)p[2] - pb);
                if (d >= 14) hit++;
            }
            if (span > 0 && hit * 100 >= span * 55) {
                if (first_row == ph) first_row = y;
                last_row = y;
                pill_rows++;
            }
        }
        if (pill_rows >= 6 && last_row > first_row + 5 && (last_row - first_row) <= 32) {
            size_t mid_y = (first_row + last_row) / 2;
            const uint8_t *lg = buf + (mid_y * pw + (size_t)(0.078f * pw)) * 4;
            const uint8_t *rg = buf + (mid_y * pw + (size_t)(0.922f * pw)) * 4;
            int ld = abs((int)lg[0] - pr) + abs((int)lg[1] - pg) + abs((int)lg[2] - pb);
            int rd = abs((int)rg[0] - pr) + abs((int)rg[1] - pg) + abs((int)rg[2] - pb);
            if (ld <= 28 && rd <= 28) {
                float py_top = (float)first_row / (float)ph;
                float py_h = (float)(last_row - first_row + 1) / (float)ph;
                CuaRawNode *n = &out[(*io_count)++];
                memset(n, 0, sizeof(*n));
                n->role = CUA_ROLE_TEXT_FIELD;
                n->flags = CUA_FLAG_ENABLED | CUA_FLAG_EDITABLE | CUA_FLAG_OCR_DERIVED;
                n->x = cx + 0.10f * cw;
                n->y = cy + py_top * ch;
                n->w = 0.68f * cw;
                n->h = py_h * ch;
                copy_lit(n->label, sizeof(n->label), "Composer");
                has_composer = true;
                comp_py_top = py_top;
                comp_py_h = py_h;
                comp_r0 = first_row;
                comp_r1 = last_row;
            }
        }
    }

    // Helper block: returns true if any Vision OCR node overlaps phone-relative box [px0,px1]x[py0,py1].
    BOOL (^ocr_overlaps)(float, float, float, float) = ^BOOL(float rx0, float rx1, float ry0, float ry1) {
        float wx0 = cx + rx0 * cw, wx1 = cx + rx1 * cw;
        float wy0 = cy + ry0 * ch, wy1 = cy + ry1 * ch;
        for (int32_t i = 0; i < ocr_n; i++) {
            float nx0 = out[i].x, nx1 = out[i].x + out[i].w;
            float ny0 = out[i].y, ny1 = out[i].y + out[i].h;
            if (nx1 > wx0 && nx0 < wx1 && ny1 > wy0 && ny0 < wy1) return YES;
        }
        return NO;
    };

    // 3. Send button: saturated colored circle/pill immediately right of a detected Composer
    //    (x in [0.80, 0.94] in the same y band as Composer, e.g. blue/pink/green send button).
    if (has_composer && *io_count < cap && !ocr_overlaps(0.79f, 0.95f, comp_py_top, comp_py_top + comp_py_h)) {
        size_t sx0 = (size_t)(0.80f * pw), sx1 = (size_t)(0.94f * pw);
        size_t sy0 = comp_r0, sy1 = comp_r1 + 1;
        if (sy1 > ph) sy1 = ph;
        int total = 0, sat_px = 0;
        double sum_x = 0.0, sum_y = 0.0;
        for (size_t y = sy0; y < sy1; y++) {
            const uint8_t *row = buf + y * pw * 4;
            for (size_t x = sx0; x < sx1; x++) {
                const uint8_t *p = row + x * 4;
                total++;
                int r = p[0], g = p[1], b = p[2];
                int mx = r > g ? (r > b ? r : b) : (g > b ? g : b);
                int mn = r < g ? (r < b ? r : b) : (g < b ? g : b);
                int sat = mx - mn;
                if (sat >= 55 && mx >= 90) {
                    sat_px++;
                    sum_x += (double)x;
                    sum_y += (double)y;
                }
            }
        }
        if (total > 0 && sat_px >= 8 && sat_px * 100 >= total * 8 && sat_px * 100 <= total * 92) {
            float scx = (float)((sum_x / (double)sat_px) / (double)pw);
            float scy = (float)((sum_y / (double)sat_px) / (double)ph);
            CuaRawNode *n = &out[(*io_count)++];
            memset(n, 0, sizeof(*n));
            n->role = CUA_ROLE_BUTTON;
            n->flags = CUA_FLAG_ENABLED | CUA_FLAG_OCR_DERIVED;
            n->x = cx + fmaxf(0.78f, scx - 0.042f) * cw;
            n->y = cy + fmaxf(0.78f, scy - 0.024f) * ch;
            n->w = 0.084f * cw;
            n->h = 0.048f * ch;
            copy_lit(n->label, sizeof(n->label), "Send");
        }
    }

    // 4. Bottom iOS tab bar unlabeled icons ("tab-bar icon 1" .. "tab-bar icon 5"):
    //    Only when y in [0.90, 0.97] has a uniform tab-bar background, no Composer occupies
    //    that band, and slots contain distinct icon ink without overlapping OCR labels.
    if (*io_count < cap && !(has_composer && (comp_py_top + comp_py_h) > 0.87f)) {
        const float probe_xs[5] = { 0.10f, 0.28f, 0.50f, 0.72f, 0.90f };
        int br_s[5], bg_s[5], bb_s[5];
        size_t bar_y = (size_t)(0.906f * ph);
        for (int i = 0; i < 5; i++) {
            const uint8_t *p = buf + (bar_y * pw + (size_t)(probe_xs[i] * pw)) * 4;
            br_s[i] = p[0]; bg_s[i] = p[1]; bb_s[i] = p[2];
        }
        int bar_bg_idx = -1;
        for (int i = 0; i < 5; i++) {
            int matches = 0;
            for (int j = 0; j < 5; j++) {
                int d = abs(br_s[i] - br_s[j]) + abs(bg_s[i] - bg_s[j]) + abs(bb_s[i] - bb_s[j]);
                if (d <= 28) matches++;
            }
            if (matches >= 3) { bar_bg_idx = i; break; }
        }
        if (bar_bg_idx >= 0) {
            int br = br_s[bar_bg_idx], bg = bg_s[bar_bg_idx], bb = bb_s[bar_bg_idx];
            // Confirm lower bar row (~0.952) also matches the bar background.
            size_t low_y = (size_t)(0.952f * ph);
            int low_match = 0;
            const float low_xs[3] = { 0.10f, 0.50f, 0.90f };
            for (int i = 0; i < 3; i++) {
                const uint8_t *p = buf + (low_y * pw + (size_t)(low_xs[i] * pw)) * 4;
                if (abs((int)p[0] - br) + abs((int)p[1] - bg) + abs((int)p[2] - bb) <= 35) low_match++;
            }
            if (low_match >= 2) {
                bool slot_icon[5] = { false, false, false, false, false };
                float slot_cx[5] = { 0 }, slot_cy[5] = { 0 };
                int ocr_slots = 0, icon_slots = 0;
                for (int k = 0; k < 5; k++) {
                    float sx0 = 0.06f + (float)k * 0.176f;
                    float sx1 = sx0 + 0.176f;
                    if (ocr_overlaps(sx0, sx1, 0.895f, 0.980f)) {
                        ocr_slots++;
                        continue;
                    }
                    size_t ix0 = (size_t)((sx0 + 0.025f) * pw);
                    size_t ix1 = (size_t)((sx1 - 0.025f) * pw);
                    size_t iy0 = (size_t)(0.902f * ph);
                    size_t iy1 = (size_t)(0.960f * ph);
                    int total = 0, ink = 0;
                    double sum_x = 0.0, sum_y = 0.0;
                    for (size_t y = iy0; y < iy1; y++) {
                        const uint8_t *row = buf + y * pw * 4;
                        for (size_t x = ix0; x < ix1; x++) {
                            const uint8_t *p = row + x * 4;
                            total++;
                            int d = abs((int)p[0] - br) + abs((int)p[1] - bg) + abs((int)p[2] - bb);
                            if (d > 60) {
                                ink++;
                                sum_x += (double)x;
                                sum_y += (double)y;
                            }
                        }
                    }
                    if (total > 0 && ink * 100 >= total * 4 && ink * 100 <= total * 68) {
                        slot_icon[k] = true;
                        slot_cx[k] = (float)((sum_x / (double)ink) / (double)pw);
                        slot_cy[k] = (float)((sum_y / (double)ink) / (double)ph);
                        icon_slots++;
                    }
                }
                if (icon_slots > 0 && (ocr_slots + icon_slots) >= 2 && (ocr_slots > 0 || icon_slots >= 3)) {
                    for (int k = 0; k < 5 && *io_count < cap; k++) {
                        if (!slot_icon[k]) continue;
                        CuaRawNode *n = &out[(*io_count)++];
                        memset(n, 0, sizeof(*n));
                        n->role = CUA_ROLE_BUTTON;
                        n->flags = CUA_FLAG_ENABLED | CUA_FLAG_OCR_DERIVED;
                        n->x = cx + fmaxf(0.05f, slot_cx[k] - 0.045f) * cw;
                        n->y = cy + fmaxf(0.89f, slot_cy[k] - 0.025f) * ch;
                        n->w = 0.090f * cw;
                        n->h = 0.050f * ch;
                        snprintf(n->label, sizeof(n->label), "tab-bar icon %d", k + 1);
                    }
                }
            }
        }
    }

    // 5. Right-side vertical engagement rail (TikTok/Reels/Shorts, "rail icon 1".."rail icon 4"):
    //    Only on full-bleed dark/video screens (non-white background) in x in [0.83, 0.95],
    //    y in [0.45, 0.85] where icons do not overlap OCR nodes.
    if (!has_composer && *io_count < cap) {
        const float gxs[4] = { 0.15f, 0.35f, 0.50f, 0.65f };
        const float gys[4] = { 0.25f, 0.40f, 0.55f, 0.70f };
        int bright_neutral = 0;
        long luma_sum = 0;
        for (int yi = 0; yi < 4; yi++) {
            size_t sy = (size_t)(gys[yi] * ph);
            for (int xi = 0; xi < 4; xi++) {
                size_t sx = (size_t)(gxs[xi] * pw);
                const uint8_t *p = buf + (sy * pw + sx) * 4;
                int r = p[0], g = p[1], b = p[2];
                int mx = r > g ? (r > b ? r : b) : (g > b ? g : b);
                int mn = r < g ? (r < b ? r : b) : (g < b ? g : b);
                int lum = (r * 77 + g * 150 + b * 29) >> 8;
                luma_sum += lum;
                if (r > 215 && g > 215 && b > 215 && (mx - mn) < 25) bright_neutral++;
            }
        }
        int mean_luma = (int)(luma_sum / 16);
        if (bright_neutral < 8 && mean_luma <= 195) {
            bool band_hit[4] = { false, false, false, false };
            float band_cx[4] = { 0 }, band_cy[4] = { 0 };
            int rail_hits = 0;
            for (int b = 0; b < 4; b++) {
                float by0 = 0.45f + (float)b * 0.10f;
                float icon_y1 = by0 + 0.068f;
                if (ocr_overlaps(0.83f, 0.95f, by0, icon_y1)) continue;
                size_t ref_x = (size_t)(0.76f * pw);
                size_t ref_y = (size_t)((by0 + 0.036f) * ph);
                const uint8_t *refp = buf + (ref_y * pw + ref_x) * 4;
                int rr = refp[0], rg = refp[1], rb = refp[2];

                size_t rx0 = (size_t)(0.845f * pw), rx1 = (size_t)(0.935f * pw);
                size_t ry0 = (size_t)((by0 + 0.008f) * ph), ry1 = (size_t)(icon_y1 * ph);
                int total = 0, hits = 0;
                double sum_x = 0.0, sum_y = 0.0;
                for (size_t y = ry0; y < ry1; y++) {
                    const uint8_t *row = buf + y * pw * 4;
                    for (size_t x = rx0; x < rx1; x++) {
                        const uint8_t *p = row + x * 4;
                        total++;
                        int r = p[0], g = p[1], bval = p[2];
                        int mx = r > g ? (r > bval ? r : bval) : (g > bval ? g : bval);
                        int mn = r < g ? (r < bval ? r : bval) : (g < bval ? g : bval);
                        int lum = (r * 77 + g * 150 + bval * 29) >> 8;
                        int sat = mx - mn;
                        int bgd = abs(r - rr) + abs(g - rg) + abs(bval - rb);
                        if (bgd > 50 && (lum > 185 || sat > 70 || bgd > 95)) {
                            hits++;
                            sum_x += (double)x;
                            sum_y += (double)y;
                        }
                    }
                }
                if (total > 0 && hits * 100 >= total * 8 && hits * 100 <= total * 75) {
                    band_hit[b] = true;
                    band_cx[b] = (float)((sum_x / (double)hits) / (double)pw);
                    band_cy[b] = (float)((sum_y / (double)hits) / (double)ph);
                    rail_hits++;
                }
            }
            if (rail_hits >= 2) {
                int idx = 1;
                for (int b = 0; b < 4 && *io_count < cap; b++) {
                    if (!band_hit[b]) continue;
                    CuaRawNode *n = &out[(*io_count)++];
                    memset(n, 0, sizeof(*n));
                    n->role = CUA_ROLE_BUTTON;
                    n->flags = CUA_FLAG_ENABLED | CUA_FLAG_OCR_DERIVED;
                    n->x = cx + fmaxf(0.81f, band_cx[b] - 0.045f) * cw;
                    n->y = cy + fmaxf(0.43f, band_cy[b] - 0.025f) * ch;
                    n->w = 0.090f * cw;
                    n->h = 0.050f * ch;
                    snprintf(n->label, sizeof(n->label), "rail icon %d", idx++);
                }
            }
        }
    }

    // 6. Modal sheet grabber / close ("sheet grabber", "close modal"):
    //    Detects a dimmed top backdrop above a contrasting sheet edge, then checks for a
    //    centered top grabber pill or top-right unlabeled close icon when not in OCR.
    if (*io_count < cap) {
        size_t top_y = (size_t)(0.14f * ph);
        const size_t cols[3] = { (size_t)(0.25f * pw), (size_t)(0.50f * pw), (size_t)(0.75f * pw) };
        int tr[3], tg[3], tb[3], tlum[3];
        bool dimmed_top = true;
        for (int c = 0; c < 3; c++) {
            const uint8_t *p = buf + (top_y * pw + cols[c]) * 4;
            tr[c] = p[0]; tg[c] = p[1]; tb[c] = p[2];
            tlum[c] = (tr[c] * 77 + tg[c] * 150 + tb[c] * 29) >> 8;
            if (tlum[c] >= 90) dimmed_top = false;
        }
        if (dimmed_top) {
            size_t sheet_row = 0;
            int sr = 0, sg = 0, sb = 0;
            size_t scan_y0 = (size_t)(0.24f * ph);
            size_t scan_y1 = (size_t)(0.62f * ph);
            for (size_t y = scan_y0; y < scan_y1; y++) {
                const uint8_t *p0 = buf + (y * pw + cols[0]) * 4;
                const uint8_t *p1 = buf + (y * pw + cols[1]) * 4;
                const uint8_t *p2 = buf + (y * pw + cols[2]) * 4;
                int l0 = (p0[0] * 77 + p0[1] * 150 + p0[2] * 29) >> 8;
                int l1 = (p1[0] * 77 + p1[1] * 150 + p1[2] * 29) >> 8;
                int l2 = (p2[0] * 77 + p2[1] * 150 + p2[2] * 29) >> 8;
                int d01 = abs((int)p0[0] - (int)p1[0]) + abs((int)p0[1] - (int)p1[1]) + abs((int)p0[2] - (int)p1[2]);
                int d12 = abs((int)p1[0] - (int)p2[0]) + abs((int)p1[1] - (int)p2[1]) + abs((int)p1[2] - (int)p2[2]);
                bool bright_jump = (l0 - tlum[0] >= 45) && (l1 - tlum[1] >= 45) && (l2 - tlum[2] >= 45);
                bool dark_sheet_jump = (d01 <= 24 && d12 <= 24) &&
                    (abs((int)p0[0] - tr[0]) + abs((int)p0[1] - tg[0]) + abs((int)p0[2] - tb[0]) >= 40) &&
                    (abs((int)p2[0] - tr[2]) + abs((int)p2[1] - tg[2]) + abs((int)p2[2] - tb[2]) >= 40);
                if ((bright_jump || dark_sheet_jump) && d01 <= 30 && d12 <= 30 && y + 10 < ph) {
                    const uint8_t *q0 = buf + ((y + 8) * pw + cols[0]) * 4;
                    const uint8_t *q2 = buf + ((y + 8) * pw + cols[2]) * 4;
                    int s0 = abs((int)q0[0] - (int)p0[0]) + abs((int)q0[1] - (int)p0[1]) + abs((int)q0[2] - (int)p0[2]);
                    int s2 = abs((int)q2[0] - (int)p2[0]) + abs((int)q2[1] - (int)p2[1]) + abs((int)q2[2] - (int)p2[2]);
                    if (s0 <= 30 && s2 <= 30) {
                        sheet_row = y;
                        sr = p0[0]; sg = p0[1]; sb = p0[2];
                        break;
                    }
                }
            }
            if (sheet_row > 0) {
                float sheet_py = (float)sheet_row / (float)ph;
                // 6a. Centered top grabber pill
                if (*io_count < cap && !ocr_overlaps(0.38f, 0.62f, sheet_py, sheet_py + 0.042f)) {
                    size_t gx0 = (size_t)(0.40f * pw), gx1 = (size_t)(0.60f * pw);
                    size_t gy0 = sheet_row + 1;
                    size_t gy1 = (size_t)fminf((float)ph, (sheet_py + 0.036f) * (float)ph);
                    int total = 0, hits = 0;
                    double sum_x = 0.0, sum_y = 0.0;
                    for (size_t y = gy0; y < gy1; y++) {
                        const uint8_t *fl = buf + (y * pw + cols[0]) * 4;
                        const uint8_t *fr = buf + (y * pw + cols[2]) * 4;
                        int dl = abs((int)fl[0] - sr) + abs((int)fl[1] - sg) + abs((int)fl[2] - sb);
                        int dr = abs((int)fr[0] - sr) + abs((int)fr[1] - sg) + abs((int)fr[2] - sb);
                        if (dl > 22 || dr > 22) continue;
                        const uint8_t *row = buf + y * pw * 4;
                        for (size_t x = gx0; x < gx1; x++) {
                            const uint8_t *p = row + x * 4;
                            total++;
                            int d = abs((int)p[0] - sr) + abs((int)p[1] - sg) + abs((int)p[2] - sb);
                            if (d >= 24) {
                                hits++;
                                sum_x += (double)x;
                                sum_y += (double)y;
                            }
                        }
                    }
                    if (total > 0 && hits >= 4 && hits * 100 <= total * 55) {
                        float gcx = (float)((sum_x / (double)hits) / (double)pw);
                        float gcy = (float)((sum_y / (double)hits) / (double)ph);
                        CuaRawNode *n = &out[(*io_count)++];
                        memset(n, 0, sizeof(*n));
                        n->role = CUA_ROLE_BUTTON;
                        n->flags = CUA_FLAG_ENABLED | CUA_FLAG_OCR_DERIVED;
                        n->x = cx + fmaxf(0.35f, gcx - 0.075f) * cw;
                        n->y = cy + fmaxf(0.20f, gcy - 0.015f) * ch;
                        n->w = 0.15f * cw;
                        n->h = 0.030f * ch;
                        copy_lit(n->label, sizeof(n->label), "sheet grabber");
                    }
                }
                // 6b. Top-right unlabeled modal close (`×`) button
                if (*io_count < cap && !ocr_overlaps(0.81f, 0.94f, sheet_py + 0.010f, sheet_py + 0.080f)) {
                    size_t kx0 = (size_t)(0.82f * pw), kx1 = (size_t)(0.93f * pw);
                    size_t ky0 = (size_t)fminf((float)ph, (sheet_py + 0.014f) * (float)ph);
                    size_t ky1 = (size_t)fminf((float)ph, (sheet_py + 0.075f) * (float)ph);
                    int total = 0, ink = 0;
                    double sum_x = 0.0, sum_y = 0.0;
                    for (size_t y = ky0; y < ky1; y++) {
                        const uint8_t *row = buf + y * pw * 4;
                        for (size_t x = kx0; x < kx1; x++) {
                            const uint8_t *p = row + x * 4;
                            total++;
                            int d = abs((int)p[0] - sr) + abs((int)p[1] - sg) + abs((int)p[2] - sb);
                            if (d > 65) {
                                ink++;
                                sum_x += (double)x;
                                sum_y += (double)y;
                            }
                        }
                    }
                    if (total > 0 && ink * 200 >= total * 6 && ink * 100 <= total * 55) {
                        float kcx = (float)((sum_x / (double)ink) / (double)pw);
                        float kcy = (float)((sum_y / (double)ink) / (double)ph);
                        CuaRawNode *n = &out[(*io_count)++];
                        memset(n, 0, sizeof(*n));
                        n->role = CUA_ROLE_BUTTON;
                        n->flags = CUA_FLAG_ENABLED | CUA_FLAG_OCR_DERIVED;
                        n->x = cx + fmaxf(0.80f, kcx - 0.040f) * cw;
                        n->y = cy + fmaxf(0.20f, kcy - 0.022f) * ch;
                        n->w = 0.080f * cw;
                        n->h = 0.044f * ch;
                        copy_lit(n->label, sizeof(n->label), "close modal");
                    }
                }
            }
        }
    }
}

static int32_t cua_ocr_cgimage_region_ex(
    uint32_t window_id,
    CGImageRef img,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    bool fast_level,
    CuaRawNode *out,
    int32_t cap
) {
    if (!img || !out || cap <= 0) return 0;
    @autoreleasepool {
        float cx = fmaxf(0.0f, fminf(0.95f, crop_x));
        float cy = fmaxf(0.0f, fminf(0.95f, crop_y));
        float cw = (crop_w > 0.05f) ? fminf(crop_w, 1.0f - cx) : (1.0f - cx);
        float ch = (crop_h > 0.05f) ? fminf(crop_h, 1.0f - cy) : (1.0f - cy);

        CGImageRef work_img = img;
        CGImageRef owned_crop = NULL;
        CGImageRef owned_trim = NULL;
        size_t full_w = CGImageGetWidth(img);
        size_t full_h = CGImageGetHeight(img);
        bool do_crop = (cx > 0.001f || cy > 0.001f || cw < 0.999f || ch < 0.999f);
        if (do_crop && full_w > 32 && full_h > 32) {
            CGRect r = CGRectMake(
                floor((double)full_w * cx),
                floor((double)full_h * cy),
                fmax(16.0, floor((double)full_w * cw)),
                fmax(16.0, floor((double)full_h * ch))
            );
            owned_crop = CGImageCreateWithImageInRect(img, r);
            if (owned_crop) {
                work_img = owned_crop;
                cx = (float)(r.origin.x / (double)full_w);
                cy = (float)(r.origin.y / (double)full_h);
                cw = (float)(r.size.width / (double)full_w);
                ch = (float)(r.size.height / (double)full_h);
            } else {
                cx = 0.0f; cy = 0.0f; cw = 1.0f; ch = 1.0f;
            }
        } else {
            cx = 0.0f; cy = 0.0f; cw = 1.0f; ch = 1.0f;
        }

        // Trim uniform dark/light canvas padding around mirrored phone bezels (e.g. Device Hub)
        // so Vision OCR runs strictly on the phone pixels (faster + sharper small text).
        CGRect trim_r = CGRectZero;
        if (do_crop && cua_find_uniform_canvas_content_rect(work_img, &trim_r)) {
            size_t ww = CGImageGetWidth(work_img);
            size_t wh = CGImageGetHeight(work_img);
            owned_trim = CGImageCreateWithImageInRect(work_img, trim_r);
            if (owned_trim && ww > 0 && wh > 0) {
                cx = cx + (float)(trim_r.origin.x / (double)ww) * cw;
                cy = cy + (float)(trim_r.origin.y / (double)wh) * ch;
                cw = (float)(trim_r.size.width / (double)ww) * cw;
                ch = (float)(trim_r.size.height / (double)wh) * ch;
                work_img = owned_trim;
                if (window_id != 0) cua_phone_rect_put(window_id, cx, cy, cw, ch);
            }
        }

        __block int32_t count = 0;
        VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] initWithCompletionHandler:^(VNRequest *request, NSError *error) {
            if (error) return;
            for (VNRecognizedTextObservation *obs in request.results) {
                if (count >= cap) break;
                VNRecognizedText *top = [[obs topCandidates:1] firstObject];
                if (!top || top.string.length == 0) continue;

                // Vision boundingBox uses bottom-left origin; flip Y to top-left 0..1
                // and project back into full-window normalized coordinates.
                CGRect bb = obs.boundingBox;
                CuaRawNode *n = &out[count++];
                memset(n, 0, sizeof(*n));
                n->role = CUA_ROLE_BUTTON;
                n->flags = CUA_FLAG_ENABLED | CUA_FLAG_OCR_DERIVED;
                n->x = cx + (float)bb.origin.x * cw;
                n->y = cy + (float)(1.0 - bb.origin.y - bb.size.height) * ch;
                n->w = (float)bb.size.width * cw;
                n->h = (float)bb.size.height * ch;
                copy_cstr(n->label, sizeof(n->label), top.string);
            }
        }];
        // Accurate ANE recognition catches small iPhone Mirroring & icon labels cleanly;
        // disabling language correction/auto-detect + pruning tiny (<1.1% height) background
        // video watermarks + reusing one shared VNSession keeps Vision ANE fast & sharp.
        size_t pixels = CGImageGetWidth(work_img) * CGImageGetHeight(work_img);
        req.recognitionLevel = (fast_level || pixels > 1400 * 1400) ? VNRequestTextRecognitionLevelFast : VNRequestTextRecognitionLevelAccurate;
        req.usesLanguageCorrection = NO;
        req.automaticallyDetectsLanguage = NO;
        req.minimumTextHeight = 0.011f;
        if (@available(macOS 13.0, *)) {
            req.revision = VNRecognizeTextRequestRevision3;
        }

        cua_vision_perform(work_img, req);
        if (window_id != 0 && do_crop && count < cap) {
            cua_append_mirror_visual_controls(work_img, cx, cy, cw, ch, out, &count, cap);
        }
        if (owned_trim) CGImageRelease(owned_trim);
        if (owned_crop) CGImageRelease(owned_crop);

        if (count > 1) {
            qsort(out, (size_t)count, sizeof(CuaRawNode), compare_ocr_reading_order);
        }
        for (int32_t i = 0; i < count; i++) {
            out[i].native_id = (uint64_t)(i + 1) | (1ULL << 60);
        }
        return count;
    }
}

int32_t cua_ocr_cgimage(CGImageRef img, CuaRawNode *out, int32_t cap) {
    return cua_ocr_cgimage_region_ex(0, img, 0.0f, 0.0f, 1.0f, 1.0f, false, out, cap);
}

int32_t cua_hal_capture_window_ocr_region(
    uint32_t window_id,
    int32_t max_w,
    int32_t max_h,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    CuaRawNode *out,
    int32_t cap
) {
    if (!out || cap <= 0 || window_id == 0) return 0;
    CGImageRef captured = cua_capture_window_cgimage(window_id, max_w, max_h);
    if (!captured) return 0;
    int32_t count = cua_ocr_cgimage_region_ex(window_id, captured, crop_x, crop_y, crop_w, crop_h, false, out, cap);
    CGImageRelease(captured);
    return count;
}

int32_t cua_hal_capture_window_ocr_region_fast(
    uint32_t window_id,
    int32_t max_w,
    int32_t max_h,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    CuaRawNode *out,
    int32_t cap
) {
    if (!out || cap <= 0 || window_id == 0) return 0;
    CGImageRef captured = cua_capture_window_cgimage(window_id, max_w, max_h);
    if (!captured) return 0;
    int32_t count = cua_ocr_cgimage_region_ex(window_id, captured, crop_x, crop_y, crop_w, crop_h, true, out, cap);
    CGImageRelease(captured);
    return count;
}

uint64_t cua_hal_window_frame_hash(
    uint32_t window_id,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h
) {
    if (window_id == 0) return 0;
    @autoreleasepool {
        CGImageRef img = cua_sl_capture_window_hw(window_id);
        if (!img) return 0;
        size_t full_w = CGImageGetWidth(img);
        size_t full_h = CGImageGetHeight(img);
        CGImageRef work_img = img;
        CGImageRef owned_crop = NULL;
        float cx = fmaxf(0.0f, fminf(0.95f, crop_x));
        float cy = fmaxf(0.0f, fminf(0.95f, crop_y));
        float cw = (crop_w > 0.05f) ? fminf(crop_w, 1.0f - cx) : (1.0f - cx);
        float ch = (crop_h > 0.05f) ? fminf(crop_h, 1.0f - cy) : (1.0f - cy);
        if ((cx > 0.001f || cy > 0.001f || cw < 0.999f || ch < 0.999f) && full_w > 32 && full_h > 32) {
            CGRect r = CGRectMake(
                floor((double)full_w * cx),
                floor((double)full_h * cy),
                fmax(16.0, floor((double)full_w * cw)),
                fmax(16.0, floor((double)full_h * ch))
            );
            owned_crop = CGImageCreateWithImageInRect(img, r);
            if (owned_crop) work_img = owned_crop;
        }
        uint8_t buf[32 * 32 * 4];
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(
            buf, 32, 32, 8, 32 * 4, cs,
            (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast)
        );
        CGColorSpaceRelease(cs);
        if (!ctx) {
            if (owned_crop) CGImageRelease(owned_crop);
            CGImageRelease(img);
            return 0;
        }
        CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
        CGContextDrawImage(ctx, CGRectMake(0, 0, 32, 32), work_img);
        CGContextRelease(ctx);
        if (owned_crop) CGImageRelease(owned_crop);
        CGImageRelease(img);

        uint64_t h = 14695981039346656037ULL;
        for (int y = 4; y < 32; y++) {
            const uint8_t *row = buf + y * 32 * 4;
            for (int x = 0; x < 32; x++) {
                const uint8_t *p = row + x * 4;
                uint64_t q = ((uint64_t)(p[0] >> 3) << 10) | ((uint64_t)(p[1] >> 3) << 5) | (uint64_t)(p[2] >> 3);
                h = (h ^ q) * 1099511628211ULL;
            }
        }
        return h ? h : 1ULL;
    }
}

// Extracts one crop_px x crop_px patch centered at (norm_x, norm_y) from `img`,
// downsamples to 16x16 Rec.709 luma, and computes its 64-bit difference hash.
static bool cua_extract_micro_crop_from_cgimage(
    CGImageRef img,
    float norm_x,
    float norm_y,
    int32_t crop_px,
    CuaMicroCrop *out
) {
    if (!img || !out) return false;
    memset(out, 0, sizeof(*out));
    size_t full_w = CGImageGetWidth(img);
    size_t full_h = CGImageGetHeight(img);
    if (full_w < 16 || full_h < 16) return false;

    int32_t req = (crop_px >= 16 && crop_px <= 256) ? crop_px : 64;
    size_t min_dim = (full_w < full_h) ? full_w : full_h;
    size_t side = ((size_t)req < min_dim) ? (size_t)req : min_dim;
    if (side < 16) side = 16;

    float nx = fmaxf(0.0f, fminf(1.0f, norm_x));
    float ny = fmaxf(0.0f, fminf(1.0f, norm_y));
    double cx = (double)nx * (double)full_w;
    double cy = (double)ny * (double)full_h;
    double x0 = floor(cx - (double)side * 0.5);
    double y0 = floor(cy - (double)side * 0.5);
    if (x0 < 0.0) x0 = 0.0;
    if (y0 < 0.0) y0 = 0.0;
    if (x0 + (double)side > (double)full_w) x0 = (double)(full_w - side);
    if (y0 + (double)side > (double)full_h) y0 = (double)(full_h - side);

    CGImageRef sub = CGImageCreateWithImageInRect(img, CGRectMake(x0, y0, (CGFloat)side, (CGFloat)side));
    if (!sub) return false;

    uint8_t rgba[16 * 16 * 4];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        rgba, 16, 16, 8, 16 * 4, cs,
        (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast)
    );
    CGColorSpaceRelease(cs);
    if (!ctx) {
        CGImageRelease(sub);
        return false;
    }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
    CGContextDrawImage(ctx, CGRectMake(0, 0, 16, 16), sub);
    CGContextRelease(ctx);
    CGImageRelease(sub);

    for (int i = 0; i < 256; i++) {
        const uint8_t *p = rgba + i * 4;
        out->luma[i] = (uint8_t)((54u * p[0] + 183u * p[1] + 19u * p[2]) >> 8);
    }

    // 64-bit horizontal gradient dHash (8 rows x 8 adjacent column pairs over 16x16 luma).
    static const int cols[9] = { 0, 2, 4, 6, 8, 10, 12, 14, 15 };
    uint64_t dh = 0;
    int bit = 0;
    for (int r = 0; r < 8; r++) {
        int y = r * 2;
        for (int c = 0; c < 8; c++) {
            uint8_t a = out->luma[y * 16 + cols[c]];
            uint8_t b = out->luma[y * 16 + cols[c + 1]];
            if (a > b) dh |= (1ULL << bit);
            bit++;
        }
    }
    out->valid = true;
    out->dhash = dh;
    out->norm_x = nx;
    out->norm_y = ny;
    out->crop_w_norm = (float)side / (float)full_w;
    out->crop_h_norm = (float)side / (float)full_h;
    return true;
}

bool cua_hal_capture_micro_crop(uint32_t window_id, float norm_x, float norm_y, int32_t crop_px, CuaMicroCrop *out) {
    if (!out || window_id == 0) return false;
    memset(out, 0, sizeof(*out));
    @autoreleasepool {
        CGImageRef img = cua_sl_capture_window_hw(window_id);
        if (!img) img = cua_capture_window_cgimage(window_id, 1600, 1600);
        if (!img) return false;
        bool ok = cua_extract_micro_crop_from_cgimage(img, norm_x, norm_y, crop_px, out);
        CGImageRelease(img);
        return ok;
    }
}

int32_t cua_hal_capture_micro_crops_batch(
    uint32_t window_id,
    const float *norm_xs,
    const float *norm_ys,
    int32_t count,
    int32_t crop_px,
    CuaMicroCrop *out
) {
    if (!out || !norm_xs || !norm_ys || count <= 0 || window_id == 0) return 0;
    @autoreleasepool {
        CGImageRef img = cua_sl_capture_window_hw(window_id);
        if (!img) img = cua_capture_window_cgimage(window_id, 1600, 1600);
        if (!img) return 0;
        int32_t ok_cnt = 0;
        for (int32_t i = 0; i < count; i++) {
            if (cua_extract_micro_crop_from_cgimage(img, norm_xs[i], norm_ys[i], crop_px, &out[i])) {
                ok_cnt++;
            }
        }
        CGImageRelease(img);
        return ok_cnt;
    }
}

int32_t cua_hal_capture_window_ocr(
    uint32_t window_id,
    int32_t max_w,
    int32_t max_h,
    CuaRawNode *out,
    int32_t cap
) {
    return cua_hal_capture_window_ocr_region(window_id, max_w, max_h, 0.0f, 0.0f, 1.0f, 1.0f, out, cap);
}

// ── Human Motor Profile (max vs biometric) ───────────────────────────────────
// max:       teleporting pointer + instant keystrokes (benchmark / OSWorld speed).
// biometric: minimum-jerk curved trajectories with a bell-curve velocity profile
//            and tiny natural overshoot, log-normal digraph-aware keystroke cadence,
//            and organic dwell variance on taps and scrolls. Perception still runs
//            at ANE speed; only the outgoing motor signal is slowed to human time.
static atomic_int g_motor_mode = 0; // 0 = max, 1 = biometric

void cua_hal_set_motor(int32_t mode) { atomic_store(&g_motor_mode, mode != 0 ? 1 : 0); }
int32_t cua_hal_get_motor(void)      { return (int32_t)atomic_load(&g_motor_mode); }
static bool cua_motor_biometric(void) { return atomic_load(&g_motor_mode) != 0; }

static double cua_rand01(void) {
    return (double)arc4random() / 4294967296.0;
}
// Box-Muller normal(0,1): human timing is Gaussian in log-space, not uniform.
static double cua_rand_gauss(void) {
    double u1 = cua_rand01();
    double u2 = cua_rand01();
    if (u1 < 1e-9) u1 = 1e-9;
    return sqrt(-2.0 * log(u1)) * cos(6.283185307179586 * u2);
}
// Flash–Hogan minimum-jerk position (bell-shaped velocity, zero accel at both ends).
static double cua_minjerk(double t) {
    if (t <= 0.0) return 0.0;
    if (t >= 1.0) return 1.0;
    return t * t * t * (10.0 + t * (-15.0 + 6.0 * t));
}
static double cua_motor_clamp(double v, double lo, double hi) {
    if (lo > hi) { double tmp = lo; lo = hi; hi = tmp; }
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}
static char cua_lower_ascii(unichar c) {
    if (c >= 'A' && c <= 'Z') return (char)(c - 'A' + 'a');
    if (c >= 'a' && c <= 'z') return (char)c;
    return 0;
}
// Common English bigrams are typed as one motor chunk (noticeably faster than isolated keys).
static double cua_digraph_speed(unichar prev, unichar ch) {
    if (prev == 0) return 1.0;
    char p = cua_lower_ascii(prev), c = cua_lower_ascii(ch);
    if (p == 0 || c == 0) {
        if (prev == ch) return 1.18; // repeated non-letter: brief re-strike delay
        return 1.0;
    }
    static const char *fast[] = {
        "th","he","in","er","an","re","on","at","en","nd","ti","es","or","te","of",
        "ed","is","it","al","ar","st","to","nt","ng","se","ha","as","ou","io","le",
        "ve","co","me","de","hi","ri","ro","ic","ne","ea","ra","ce","li","ch","ll",
        "be","ma","si","om","ur","ca","el","ta","la","ns","di","fo","ho","pe","ec",
        "pr","no","ct","us","ac","il","tr","ly","nc","et","ut","ss","so","rs","un",
        "lo","wa","ge","ie","wh","ee","wi","em","ad","ol","rt","po","we","na","ul"
    };
    for (size_t i = 0; i < sizeof(fast) / sizeof(fast[0]); i++) {
        if (fast[i][0] == p && fast[i][1] == c) return 0.62;
    }
    if (p == c) return 1.18; // double letters: brief hold, slightly slower
    return 1.0;
}
// One inter-key interval in microseconds: right-skewed log-normal around a per-key median,
// with faster digraphs and deliberate micro-pauses at punctuation / sentence ends.
static useconds_t cua_typing_interval_us(unichar prev, unichar ch, bool is_mirror) {
    double med_ms = is_mirror ? 132.0 : 104.0;
    if (ch == '.' || ch == '!' || ch == '?') med_ms *= 2.6;
    else if (ch == ',' || ch == ';' || ch == ':') med_ms *= 2.0;
    else if (ch == '\n' || ch == '\r' || ch == '\t') med_ms *= 3.2;
    else if (ch == ' ') med_ms *= 1.15;
    else med_ms *= cua_digraph_speed(prev, ch);
    if (ch >= 'A' && ch <= 'Z') med_ms *= 1.12; // shifted chord costs a little more
    double ms = med_ms * exp(0.42 * cua_rand_gauss());
    if (ms < 24.0) ms = 24.0;
    if (ms > 900.0) ms = 900.0;
    return (useconds_t)(ms * 1000.0);
}

// Last pointer position seen across moves (scoped to window_id), so each trajectory starts
// where the last ended inside the same window without gliding in from negative/off-window coords.
static pthread_mutex_t g_motor_pt_mu = PTHREAD_MUTEX_INITIALIZER;
static CGPoint  g_motor_last_global = {0, 0};
static uint32_t g_motor_last_wid = 0;
static bool     g_motor_have_last = false;

static void cua_motor_remember_point(uint32_t window_id, CGPoint pt) {
    pthread_mutex_lock(&g_motor_pt_mu);
    g_motor_last_global = pt;
    g_motor_last_wid = window_id;
    g_motor_have_last = true;
    pthread_mutex_unlock(&g_motor_pt_mu);
}

// Pure trajectory planner shared by cua_motor_glide and unit tests.
// Generates window-local pixel coordinates (out_wx, out_wy) and matching global points (out_pts),
// keeping every intermediate point strictly inside the window bounds and landing on exact (twx, twy).
static int cua_motor_plan_glide(
    CGRect bounds,
    uint32_t window_id,
    bool have_last,
    uint32_t last_wid,
    CGPoint last_global,
    double twx,
    double twy,
    bool is_mirror,
    CGPoint *out_pts,
    double *out_wx,
    double *out_wy,
    int cap,
    int *out_main_count,
    useconds_t *out_step_us
) {
    if (cap <= 0 || !out_pts || !out_wx || !out_wy) return 0;
    double w = bounds.size.width > 0.0 ? bounds.size.width : 0.0;
    double h = bounds.size.height > 0.0 ? bounds.size.height : 0.0;
    double min_wx = twx < 0.0 ? twx : 0.0;
    double max_wx = twx > w ? twx : w;
    double min_wy = twy < 0.0 ? twy : 0.0;
    double max_wy = twy > h ? twy : h;
    CGPoint target = CGPointMake(bounds.origin.x + twx, bounds.origin.y + twy);

    double swx = 0.0, swy = 0.0;
    bool use_last = false;
    if (have_last && last_wid == window_id) {
        double lx = last_global.x - bounds.origin.x;
        double ly = last_global.y - bounds.origin.y;
        if (lx >= min_wx && lx <= max_wx && ly >= min_wy && ly <= max_wy) {
            swx = lx;
            swy = ly;
            use_last = true;
        }
    }
    if (!use_last) {
        double off_x = is_mirror ? 16.0 : 48.0;
        double off_y = is_mirror ? 10.0 : 30.0;
        if (twx - off_x >= min_wx) swx = twx - off_x;
        else if (twx + off_x <= max_wx) swx = twx + off_x;
        else swx = (min_wx + max_wx) * 0.5;
        if (twy - off_y >= min_wy) swy = twy - off_y;
        else if (twy + off_y <= max_wy) swy = twy + off_y;
        else swy = (min_wy + max_wy) * 0.5;
        swx = cua_motor_clamp(swx, min_wx, max_wx);
        swy = cua_motor_clamp(swy, min_wy, max_wy);
    }

    double dx = twx - swx, dy = twy - swy;
    double dist = hypot(dx, dy);
    if (dist < 1.5) {
        out_wx[0] = twx;
        out_wy[0] = twy;
        out_pts[0] = target;
        if (out_main_count) *out_main_count = 1;
        if (out_step_us) *out_step_us = 0;
        return 1;
    }

    double ux = dx / dist, uy = dy / dist;
    // Fitts-like duration: linear in log2(distance), with natural trial-to-trial variance.
    double dur = 0.10 + 0.055 * log2(1.0 + dist / 12.0) + cua_rand_gauss() * 0.018;
    if (dur < 0.08) dur = 0.08;
    if (dur > 0.75) dur = 0.75;
    int steps = (int)ceil(dur * 120.0);
    if (steps < 8) steps = 8;
    if (steps > 64) steps = 64;
    if (steps > cap) steps = cap;
    useconds_t step_us = (useconds_t)(dur * 1e6 / (double)steps);

    // Curvature (perpendicular bow) and a 0.6–2.6% overshoot past the target, clamped to window bounds.
    double curve_px = (cua_rand01() * 2.0 - 1.0) * 0.055 * dist;
    double over_px = dist > 24.0 ? dist * (0.006 + 0.020 * cua_rand01()) : 0.0;
    double owx = cua_motor_clamp(twx + ux * over_px, min_wx, max_wx);
    double owy = cua_motor_clamp(twy + uy * over_px, min_wy, max_wy);
    if (hypot(owx - twx, owy - twy) < 0.5) {
        owx = twx;
        owy = twy;
        over_px = 0.0;
    }
    double perpx = -uy, perpy = ux;

    int n = 0;
    for (int i = 1; i <= steps && n < cap; i++) {
        double t = (double)i / (double)steps;
        double e = cua_minjerk(t);
        double bow = curve_px * sin(3.141592653589793 * t);
        double wx = cua_motor_clamp(swx + (owx - swx) * e + perpx * bow, min_wx, max_wx);
        double wy = cua_motor_clamp(swy + (owy - swy) * e + perpy * bow, min_wy, max_wy);
        if (i == steps && over_px == 0.0) {
            wx = twx;
            wy = twy;
        }
        out_wx[n] = wx;
        out_wy[n] = wy;
        out_pts[n] = CGPointMake(bounds.origin.x + wx, bounds.origin.y + wy);
        n++;
    }
    if (out_main_count) *out_main_count = n;
    if (out_step_us) *out_step_us = step_us;

    // Settle back onto the true target, decelerating like a real corrective submovement.
    if (over_px > 0.0 && n < cap) {
        int settle = 3 + (int)arc4random_uniform(3);
        if (settle > cap - n) settle = cap - n;
        for (int i = 1; i <= settle; i++) {
            double t = (double)i / (double)settle;
            double e = 1.0 - (1.0 - t) * (1.0 - t); // ease-out
            double wx = (i == settle) ? twx : cua_motor_clamp(owx + (twx - owx) * e, min_wx, max_wx);
            double wy = (i == settle) ? twy : cua_motor_clamp(owy + (twy - owy) * e, min_wy, max_wy);
            out_wx[n] = wx;
            out_wy[n] = wy;
            out_pts[n] = CGPointMake(bounds.origin.x + wx, bounds.origin.y + wy);
            n++;
        }
    }
    return n;
}

// Posts a human minimum-jerk pointer path to (twx, twy) in window-local pixel coords,
// with a small perpendicular bow and a tiny overshoot that settles back onto the target.
// Returns the next free mouse event number so the click that follows keeps a monotonic stream.
static int64_t cua_motor_glide(
    int32_t pid,
    uint32_t window_id,
    CGRect bounds,
    double twx,
    double twy,
    int64_t group,
    int64_t subtype,
    bool is_mirror,
    int64_t first_event_num
) {
    CGPoint target = CGPointMake(bounds.origin.x + twx, bounds.origin.y + twy);

    pthread_mutex_lock(&g_motor_pt_mu);
    bool have_last = g_motor_have_last;
    uint32_t last_wid = g_motor_last_wid;
    CGPoint last_global = g_motor_last_global;
    pthread_mutex_unlock(&g_motor_pt_mu);

    CGPoint pts[80];
    double wxs[80], wys[80];
    int main_n = 0;
    useconds_t step_us = 0;
    int total = cua_motor_plan_glide(
        bounds, window_id, have_last, last_wid, last_global,
        twx, twy, is_mirror, pts, wxs, wys, 80, &main_n, &step_us
    );

    int64_t evnum = first_event_num;
    for (int i = 0; i < total; i++) {
        CGEventRef ev = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pts[i], kCGMouseButtonLeft);
        if (ev) {
            cua_sl_stamp_mouse_fields(ev, pid, window_id, group, evnum++, 0, 0, subtype, wxs[i], wys[i]);
            cua_sl_post_event_to_pid(pid, ev, false);
            CFRelease(ev);
        }
        if (total > 1) {
            if (i < main_n) usleep(step_us);
            else usleep((useconds_t)((6.0 + cua_rand01() * 9.0) * 1000.0));
        }
    }

    cua_motor_remember_point(window_id, target);
    return evnum;
}

// Splits a pixel scroll delta into 2..5 uneven integer notches whose sum exactly matches
// lround(-dx), lround(-dy) so small scrolls never vanish due to float rounding.
static int cua_scroll_split_deltas(float dx, float dy, int parts, int32_t *out_dx, int32_t *out_dy, int cap) {
    if (!out_dx || !out_dy || cap <= 0) return 0;
    if (parts < 1) parts = 1;
    if (parts > 8) parts = 8;
    if (parts > cap) parts = cap;
    int32_t total_dx = (int32_t)lround(-(double)dx);
    int32_t total_dy = (int32_t)lround(-(double)dy);
    if (total_dx == 0 && total_dy == 0) return 0;

    double w[8];
    double sumw = 0.0;
    for (int i = 0; i < parts; i++) {
        w[i] = 0.6 + cua_rand01();
        sumw += w[i];
    }
    int32_t sent_dx = 0, sent_dy = 0;
    int emitted = 0;
    for (int i = 0; i < parts; i++) {
        int32_t cdx, cdy;
        if (i == parts - 1) {
            cdx = total_dx - sent_dx;
            cdy = total_dy - sent_dy;
        } else {
            cdx = (int32_t)lround((double)total_dx * (w[i] / sumw));
            cdy = (int32_t)lround((double)total_dy * (w[i] / sumw));
            // Never overshoot total magnitude on an intermediate notch.
            if (total_dx > 0 && sent_dx + cdx > total_dx) cdx = total_dx - sent_dx;
            if (total_dx < 0 && sent_dx + cdx < total_dx) cdx = total_dx - sent_dx;
            if (total_dy > 0 && sent_dy + cdy > total_dy) cdy = total_dy - sent_dy;
            if (total_dy < 0 && sent_dy + cdy < total_dy) cdy = total_dy - sent_dy;
        }
        if (cdx == 0 && cdy == 0) continue;
        out_dx[emitted] = cdx;
        out_dy[emitted] = cdy;
        sent_dx += cdx;
        sent_dy += cdy;
        emitted++;
    }
    return emitted;
}

// Deterministic self-test for biometric motor geometry, digraph speed, and scroll splitting.
bool cua_hal_motor_selftest(char *err_out, int32_t err_cap) {
    copy_lit(err_out, err_cap, "");
    // 1. Digraph speed: fast bigrams, double letters, and non-ASCII non-aliasing.
    if (fabs(cua_digraph_speed('t', 'h') - 0.62) > 1e-6) { copy_lit(err_out, err_cap, "fast bigram th failed"); return false; }
    if (fabs(cua_digraph_speed('T', 'H') - 0.62) > 1e-6) { copy_lit(err_out, err_cap, "fast bigram TH failed"); return false; }
    if (fabs(cua_digraph_speed('t', 't') - 1.18) > 1e-6) { copy_lit(err_out, err_cap, "double letter tt failed"); return false; }
    if (fabs(cua_digraph_speed('o', 'o') - 1.18) > 1e-6) { copy_lit(err_out, err_cap, "double letter oo failed"); return false; }
    if (fabs(cua_digraph_speed((unichar)0x0161, 'n') - 1.0) > 1e-6) { copy_lit(err_out, err_cap, "non-ASCII truncated to ASCII 'a'"); return false; }
    if (fabs(cua_digraph_speed((unichar)0x00E9, (unichar)0x00E9) - 1.18) > 1e-6) { copy_lit(err_out, err_cap, "repeated non-ASCII failed"); return false; }

    // 2. Glide geometry: window-local pixels (NOT 0..1), clamped inside bounds, exact final target.
    CGRect bounds = CGRectMake(300.0, 150.0, 1200.0, 800.0);
    double cases[][2] = {
        {600.0, 400.0}, {0.0, 0.0}, {2.0, 2.0}, {1199.0, 799.0}, {1200.0, 800.0}, {10.0, 790.0}
    };
    for (int trial = 0; trial < 40; trial++) {
        for (size_t c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
            double twx = cases[c][0], twy = cases[c][1];
            bool have_last = (trial % 3) != 0;
            uint32_t last_wid = (trial % 3 == 1) ? 42 : 99; // test both same-window and cross-window!
            CGPoint last_pt = (last_wid == 42)
                ? CGPointMake(bounds.origin.x + 120.0, bounds.origin.y + 80.0)
                : CGPointMake(3500.0, 2200.0);
            CGPoint pts[80];
            double wxs[80], wys[80];
            int main_n = 0;
            useconds_t step_us = 0;
            int n = cua_motor_plan_glide(bounds, 42, have_last, last_wid, last_pt, twx, twy, false, pts, wxs, wys, 80, &main_n, &step_us);
            if (n <= 0) { copy_lit(err_out, err_cap, "glide emitted 0 points"); return false; }
            for (int i = 0; i < n; i++) {
                if (wxs[i] < -1e-6 || wxs[i] > bounds.size.width + 1e-6 ||
                    wys[i] < -1e-6 || wys[i] > bounds.size.height + 1e-6) {
                    copy_lit(err_out, err_cap, "glide point escaped window bounds");
                    return false;
                }
                if (fabs((pts[i].x - bounds.origin.x) - wxs[i]) > 1e-6 ||
                    fabs((pts[i].y - bounds.origin.y) - wys[i]) > 1e-6) {
                    copy_lit(err_out, err_cap, "glide window-local coords mismatched global coords");
                    return false;
                }
            }
            if (fabs(wxs[n - 1] - twx) > 1e-6 || fabs(wys[n - 1] - twy) > 1e-6) {
                copy_lit(err_out, err_cap, "glide final point missed target");
                return false;
            }
            if (c == 0 && n > 1 && wxs[n / 2] < 5.0) {
                copy_lit(err_out, err_cap, "glide wx appears normalized instead of pixel-space");
                return false;
            }
        }
    }

    // 3. Scroll delta split: exact integer sum preservation including small deltas.
    float scases[][2] = {
        {0.0f, 1.0f}, {0.0f, 2.0f}, {0.0f, -1.0f}, {0.0f, -2.0f},
        {1.0f, 150.0f}, {-240.0f, 480.0f}, {0.0f, 0.0f}, {-3.0f, 5.0f}
    };
    for (size_t c = 0; c < sizeof(scases) / sizeof(scases[0]); c++) {
        for (int parts = 2; parts <= 5; parts++) {
            int32_t odx[8], ody[8];
            int cnt = cua_scroll_split_deltas(scases[c][0], scases[c][1], parts, odx, ody, 8);
            int32_t exp_x = (int32_t)lround(-(double)scases[c][0]);
            int32_t exp_y = (int32_t)lround(-(double)scases[c][1]);
            int32_t sum_x = 0, sum_y = 0;
            for (int i = 0; i < cnt; i++) { sum_x += odx[i]; sum_y += ody[i]; }
            if (sum_x != exp_x || sum_y != exp_y) {
                copy_lit(err_out, err_cap, "scroll split sum drifted from target");
                return false;
            }
            if ((exp_x != 0 || exp_y != 0) && cnt == 0) {
                copy_lit(err_out, err_cap, "scroll split dropped non-zero scroll");
                return false;
            }
        }
    }
    return true;
}

// ── Targeted Background Input (SkyLight SLEventPostToPid + Full Field Stamping)

static atomic_llong g_click_group_seq = 1000;

static pthread_mutex_t g_prime_mu = PTHREAD_MUTEX_INITIALIZER;
static int32_t         g_prime_pid = 0;
static uint32_t        g_prime_wid = 0;
static bool            g_prime_key = false;
static double          g_prime_at  = 0.0;

static void cua_prime_window_cached(int32_t pid, uint32_t window_id, bool make_key, useconds_t settle_us) {
    if (pid <= 0 || window_id == 0) return;
    double now = CACurrentMediaTime();
    bool skip = false;
    pthread_mutex_lock(&g_prime_mu);
    if (g_prime_pid == pid && g_prime_wid == window_id && g_prime_key == make_key && (now - g_prime_at) < 0.40) {
        skip = true;
    } else {
        g_prime_pid = pid;
        g_prime_wid = window_id;
        g_prime_key = make_key;
        g_prime_at  = now;
    }
    pthread_mutex_unlock(&g_prime_mu);
    if (skip) return;
    (void)cua_sl_prime_background_window(pid, window_id, make_key);
    if (settle_us > 0) usleep(settle_us);
}

// Posts real hardware kCGEventFlagsChanged events for modifier keys (Shift=56, Ctrl=59,
// Option=58, Command=55) so iPhone Mirroring / Device Hub forwards modifier state over HID.
static void cua_post_modifier_flags_changed(int32_t pid, CGKeyCode mod_kc, CGEventFlags flags, bool key_down, bool use_auth) {
    CGEventRef ev = CGEventCreateKeyboardEvent(NULL, mod_kc, key_down);
    if (!ev) return;
    CGEventSetType(ev, kCGEventFlagsChanged);
    CGEventSetFlags(ev, flags);
    cua_sl_post_event_to_pid(pid, ev, use_auth);
    CFRelease(ev);
}

static void cua_post_mods_flags_changed(int32_t pid, uint32_t mods, bool down, bool use_auth) {
    CGEventFlags accum = 0;
    if (down) {
        if (mods & 8) { accum |= kCGEventFlagMaskCommand;   cua_post_modifier_flags_changed(pid, 55, accum, true, use_auth); usleep(1000); }
        if (mods & 2) { accum |= kCGEventFlagMaskControl;   cua_post_modifier_flags_changed(pid, 59, accum, true, use_auth); usleep(1000); }
        if (mods & 4) { accum |= kCGEventFlagMaskAlternate; cua_post_modifier_flags_changed(pid, 58, accum, true, use_auth); usleep(1000); }
        if (mods & 1) { accum |= kCGEventFlagMaskShift;     cua_post_modifier_flags_changed(pid, 56, accum, true, use_auth); usleep(1000); }
    } else {
        if (mods & 1) accum |= kCGEventFlagMaskShift;
        if (mods & 4) accum |= kCGEventFlagMaskAlternate;
        if (mods & 2) accum |= kCGEventFlagMaskControl;
        if (mods & 8) accum |= kCGEventFlagMaskCommand;
        if (mods & 1) { accum &= ~kCGEventFlagMaskShift;     cua_post_modifier_flags_changed(pid, 56, accum, false, use_auth); usleep(800); }
        if (mods & 4) { accum &= ~kCGEventFlagMaskAlternate; cua_post_modifier_flags_changed(pid, 58, accum, false, use_auth); usleep(800); }
        if (mods & 2) { accum &= ~kCGEventFlagMaskControl;   cua_post_modifier_flags_changed(pid, 59, accum, false, use_auth); usleep(800); }
        if (mods & 8) { accum &= ~kCGEventFlagMaskCommand;   cua_post_modifier_flags_changed(pid, 55, accum, false, use_auth); usleep(800); }
    }
}

bool cua_hal_post_mouse_ex(
    int32_t pid,
    uint32_t window_id,
    float norm_x,
    float norm_y,
    bool is_right,
    bool is_double,
    bool is_chromium,
    char *method_out,
    int32_t method_cap
) {
    copy_lit(method_out, method_cap, "");
    if (pid <= 0 || cua_hal_is_security_prompt_pid(pid)) return false;
    CGRect bounds = CGRectZero;
    if (!cua_window_bounds(window_id, &bounds)) return false;

    bool is_mirror = cua_pid_is_iphone_mirror(pid);
    // Wait briefly if the user is actively typing on the physical keyboard (skip for PID-targeted
    // mirror surfaces where mouse events zero modifier flags and never collide with Mac typing).
    if (!is_mirror) {
        (void)cua_hal_wait_hid_typing_quiet(320, 2500);
    }

    double wx = bounds.size.width * norm_x;
    double wy = bounds.size.height * norm_y;
    CGPoint pt = CGPointMake(bounds.origin.x + wx, bounds.origin.y + wy);

    int64_t group = atomic_fetch_add(&g_click_group_seq, 1);
    bool needs_key_prime = is_mirror || cua_sl_pid_needs_key_prime(pid, NULL);
    // Use standard mouse subtype (0) for iPhone Mirroring, Chromium/Electron, and custom
    // WebKit/Gecko/Metal/iWork windows; NX_SUBTYPE_MOUSE_TOUCH (3) crashes Electron renderers.
    int64_t subtype = (needs_key_prime || is_chromium) ? 0 : 3;
    CGEventType down_t = is_right ? kCGEventRightMouseDown : kCGEventLeftMouseDown;
    CGEventType up_t   = is_right ? kCGEventRightMouseUp   : kCGEventLeftMouseUp;
    CGMouseButton btn  = is_right ? kCGMouseButtonRight    : kCGMouseButtonLeft;
    int64_t btn_num    = is_right ? 1 : 0;

    // Prime background window before pointer delivery (zero focus steal):
    // - iPhone Mirroring, Safari, Firefox, iWork, Zed, Ghostty need make_key=true.
    // - Chromium/Electron/CEF/QtWebEngine need gentle ApplicationActivated priming (make_key=false)
    //   WITHOUT sending negative-coordinate (-1,-1) synthetic clicks, which trigger
    //   Blink/V8 IMMEDIATE_CRASH (SIGTRAP) in Electron renderers such as Notion Calendar.
    if (needs_key_prime && window_id != 0) {
        cua_prime_window_cached(pid, window_id, true, is_mirror ? (8 * 1000) : (18 * 1000));
    } else if (is_chromium && window_id != 0) {
        cua_prime_window_cached(pid, window_id, false, 15 * 1000);
    }

    // Step 1: Hover/Move primer so the app registers pointer coordinates inside the window.
    // In biometric mode this is a minimum-jerk curved glide with overshoot instead of a teleport.
    int64_t evnum = 1;
    if (cua_motor_biometric()) {
        evnum = cua_motor_glide(pid, window_id, bounds, wx, wy, group, subtype, is_mirror, evnum);
        usleep(is_mirror ? (16 * 1000) : (10 * 1000)); // pointer at rest before the press
    } else {
        CGEventRef mv = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
        if (mv) {
            cua_sl_stamp_mouse_fields(mv, pid, window_id, group, evnum++, 0, 0, subtype, wx, wy);
            cua_sl_post_event_to_pid(pid, mv, false);
            CFRelease(mv);
            if (is_mirror) usleep(5 * 1000);
            else if (needs_key_prime || is_chromium) usleep(12 * 1000);
        }
    }

    int clicks = is_double ? 2 : 1;
    for (int c = 1; c <= clicks; c++) {
        CGEventRef down = CGEventCreateMouseEvent(NULL, down_t, pt, btn);
        CGEventRef up   = CGEventCreateMouseEvent(NULL, up_t, pt, btn);
        if (!down || !up) {
            if (down) CFRelease(down);
            if (up) CFRelease(up);
            return false;
        }
        int64_t down_num = evnum + (int64_t)(c - 1) * 2;
        int64_t up_num   = down_num + 1;
        cua_sl_stamp_mouse_fields(down, pid, window_id, group, down_num, c, btn_num, subtype, wx, wy);
        cua_sl_stamp_mouse_fields(up,   pid, window_id, group, up_num,   c, btn_num, subtype, wx, wy);
        cua_sl_post_event_to_pid(pid, down, false); // NEVER attach keyboard auth to mouse events!
        // Organic press dwell: humans hold a click/tap far longer than a synthetic 2 ms.
        useconds_t hold = is_mirror ? (22 * 1000) : ((needs_key_prime || is_chromium) ? (12 * 1000) : 2000);
        if (cua_motor_biometric()) {
            hold = (useconds_t)((is_mirror ? 46.0 : 34.0) * 1000.0 + cua_rand01() * (is_mirror ? 62.0 : 40.0) * 1000.0);
        }
        usleep(hold);
        cua_sl_post_event_to_pid(pid, up, false);
        CFRelease(down);
        CFRelease(up);
        if (c < clicks) {
            useconds_t gap = is_mirror ? (28 * 1000) : (45 * 1000);
            if (cua_motor_biometric()) {
                gap = (useconds_t)((is_mirror ? 70.0 : 58.0) * 1000.0 + cua_rand01() * 70.0 * 1000.0);
            }
            usleep(gap);
        }
    }
    copy_lit(method_out, method_cap, is_mirror ? "skylight_touch" : (cua_hal_skylight_available() ? "skylight_click" : "cgevent_click"));
    return true;
}

bool cua_hal_post_mouse(int32_t pid, uint32_t window_id, float norm_x, float norm_y, bool is_right, bool is_double) {
    return cua_hal_post_mouse_ex(pid, window_id, norm_x, norm_y, is_right, is_double, false, NULL, 0);
}

bool cua_hal_post_scroll(int32_t pid, uint32_t window_id, float norm_x, float norm_y, float dx, float dy) {
    if (pid <= 0 || cua_hal_is_security_prompt_pid(pid)) return false;
    CGRect bounds = CGRectZero;
    if (!cua_window_bounds(window_id, &bounds)) return false;
    double wx = bounds.size.width * norm_x;
    double wy = bounds.size.height * norm_y;
    CGPoint pt = CGPointMake(bounds.origin.x + wx, bounds.origin.y + wy);

    bool is_mirror = cua_pid_is_iphone_mirror(pid);
    if (is_mirror && window_id != 0) {
        (void)cua_sl_prime_background_window(pid, window_id, true);
        usleep(12 * 1000);
    }

    // Standardize direction to match browser DOM scrollBy(+dx, +dy):
    // positive dy = scroll DOWN content (CoreGraphics pixel delta is negative!).
    if (cua_motor_biometric()) {
        // Organic pointer arrival, then a short momentum-style wheel stream of 2-5
        // uneven notches whose exact integer sum equals lround(-dx), lround(-dy).
        (void)cua_motor_glide(pid, window_id, bounds, wx, wy, 0, 0, is_mirror, 1);
        usleep((useconds_t)((6.0 + cua_rand01() * 16.0) * 1000.0));
        int parts = 2 + (int)arc4random_uniform(4);
        int32_t ndx[8], ndy[8];
        int n = cua_scroll_split_deltas(dx, dy, parts, ndx, ndy, 8);
        if (n == 0) return true;
        bool posted = false;
        for (int i = 0; i < n; i++) {
            CGEventRef ev = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, ndy[i], ndx[i]);
            if (!ev) continue;
            CGEventSetFlags(ev, 0);
            CGEventSetLocation(ev, pt);
            cua_sl_set_window_location(ev, wx, wy);
            cua_sl_set_int_field(ev, 40, (int64_t)pid);
            if (window_id != 0) {
                cua_sl_set_int_field(ev, 51, (int64_t)window_id);
                cua_sl_set_int_field(ev, 91, (int64_t)window_id);
                cua_sl_set_int_field(ev, 92, (int64_t)window_id);
            }
            cua_sl_post_event_to_pid(pid, ev, false);
            CFRelease(ev);
            posted = true;
            if (i < n - 1) usleep((useconds_t)((7.0 + cua_rand01() * 26.0) * 1000.0));
        }
        return posted;
    }

    CGEventRef mv = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
    if (mv) {
        cua_sl_stamp_mouse_fields(mv, pid, window_id, 0, 2, 0, 0, 0, wx, wy);
        cua_sl_post_event_to_pid(pid, mv, false);
        CFRelease(mv);
    }

    int32_t cg_dy = (int32_t)(-dy);
    int32_t cg_dx = (int32_t)(-dx);
    CGEventRef ev = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, cg_dy, cg_dx);
    if (!ev) return false;
    CGEventSetFlags(ev, 0);
    CGEventSetLocation(ev, pt);
    cua_sl_set_window_location(ev, wx, wy);
    cua_sl_set_int_field(ev, 40, (int64_t)pid);
    if (window_id != 0) {
        cua_sl_set_int_field(ev, 51, (int64_t)window_id);
        cua_sl_set_int_field(ev, 91, (int64_t)window_id);
        cua_sl_set_int_field(ev, 92, (int64_t)window_id);
    }
    cua_sl_post_event_to_pid(pid, ev, false);
    CFRelease(ev);
    return true;
}

// ── Complete macOS Keycode Table + Carbon TIS Layout + Physical Key Synthesis ─

typedef struct {
    const char *name;
    uint16_t    keycode;
} CuaKeyNameEntry;

static const CuaKeyNameEntry kKeyTable[] = {
    {"a", 0}, {"s", 1}, {"d", 2}, {"f", 3}, {"h", 4}, {"g", 5}, {"z", 6}, {"x", 7},
    {"c", 8}, {"v", 9}, {"b", 11}, {"q", 12}, {"w", 13}, {"e", 14}, {"r", 15},
    {"y", 16}, {"t", 17}, {"1", 18}, {"2", 19}, {"3", 20}, {"4", 21}, {"6", 22},
    {"5", 23}, {"=", 24}, {"equal", 24}, {"9", 25}, {"7", 26}, {"-", 27}, {"minus", 27},
    {"8", 28}, {"0", 29}, {"]", 30}, {"bracketright", 30}, {"o", 31}, {"u", 32},
    {"[", 33}, {"bracketleft", 33}, {"i", 34}, {"p", 35},
    {"enter", 36}, {"return", 36},
    {"l", 37}, {"j", 38}, {"'", 39}, {"quote", 39}, {"k", 40}, {";", 41}, {"semicolon", 41},
    {"\\", 42}, {"backslash", 42}, {",", 43}, {"comma", 43}, {"/", 44}, {"slash", 44},
    {"n", 45}, {"m", 46}, {".", 47}, {"period", 47},
    {"tab", 48}, {"space", 49}, {" ", 49}, {"`", 50}, {"backquote", 50},
    {"backspace", 51}, {"escape", 53}, {"esc", 53},
    {"f17", 64}, {"f18", 79}, {"f19", 80}, {"f20", 90},
    {"f5", 96}, {"f6", 97}, {"f7", 98}, {"f3", 99}, {"f8", 100}, {"f9", 101},
    {"f11", 103}, {"f13", 105}, {"f16", 106}, {"f14", 107}, {"f10", 109},
    {"f12", 111}, {"f15", 113}, {"help", 114}, {"home", 115}, {"pageup", 116},
    {"delete", 117}, {"forwarddelete", 117}, {"f4", 118}, {"end", 119}, {"f2", 120},
    {"pagedown", 121}, {"f1", 122},
    {"left", 123}, {"arrowleft", 123},
    {"right", 124}, {"arrowright", 124},
    {"down", 125}, {"arrowdown", 125},
    {"up", 126}, {"arrowup", 126},
};

static bool lookup_us_keycode_for_char(unichar ch, uint16_t *out_kc, bool *out_shift) {
    if (out_shift) *out_shift = false;
    if (ch == '\n' || ch == '\r') { *out_kc = 36; return true; }
    if (ch == '\t') { *out_kc = 48; return true; }
    if (ch == ' ')  { *out_kc = 49; return true; }

    static const char *shifted_syms = ")!@#$%^&*(+_{}|:\"<>?~";
    static const uint16_t shifted_kcs[21] = {
        29, 18, 19, 20, 21, 23, 22, 26, 28, 25, 24, 27, 33, 30, 42, 41, 39, 43, 47, 44, 50
    };
    if (ch >= 'A' && ch <= 'Z') {
        if (out_shift) *out_shift = true;
        ch = (unichar)(ch - 'A' + 'a');
    } else if (ch < 128) {
        const char *p = strchr(shifted_syms, (char)ch);
        if (p) {
            if (out_shift) *out_shift = true;
            *out_kc = shifted_kcs[p - shifted_syms];
            return true;
        }
    }
    if (ch < 128) {
        char buf[2] = { (char)ch, 0 };
        for (size_t i = 0; i < sizeof(kKeyTable) / sizeof(kKeyTable[0]); i++) {
            if (strcmp(kKeyTable[i].name, buf) == 0) {
                *out_kc = kKeyTable[i].keycode;
                return true;
            }
        }
    }
    return false;
}

// Translates a single ASCII character to the active macOS keyboard layout's virtual keycode
// (supports AZERTY / QWERTZ / Dvorak shortcuts cleanly!), cached for 10s to avoid repeating
// Carbon TIS + 51-iteration UCKeyTranslate on every keypress.
static pthread_mutex_t g_kbd_layout_mu = PTHREAD_MUTEX_INITIALIZER;
static int16_t         g_kbd_layout_map[26];
static double          g_kbd_layout_at = 0.0;

static bool lookup_layout_keycode(char lower_ch, uint16_t *out_kc) {
    if (lower_ch < 'a' || lower_ch > 'z') return false;
    int idx = lower_ch - 'a';
    double now = CACurrentMediaTime();

    pthread_mutex_lock(&g_kbd_layout_mu);
    if (g_kbd_layout_at > 0.0 && (now - g_kbd_layout_at) < 10.0) {
        int16_t cached = g_kbd_layout_map[idx];
        pthread_mutex_unlock(&g_kbd_layout_mu);
        if (cached >= 0) {
            *out_kc = (uint16_t)cached;
            return true;
        }
        return false;
    }
    pthread_mutex_unlock(&g_kbd_layout_mu);

    int16_t fresh[26];
    for (int i = 0; i < 26; i++) fresh[i] = -1;
    bool loaded = false;

    TISInputSourceRef src = TISCopyCurrentKeyboardLayoutInputSource();
    if (src) {
        CFDataRef layout_data = (CFDataRef)TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData);
        if (layout_data) {
            const UCKeyboardLayout *layout = (const UCKeyboardLayout *)CFDataGetBytePtr(layout_data);
            if (layout) {
                loaded = true;
                UInt32 kbd_type = LMGetKbdType();
                for (UInt16 kc = 0; kc <= 50; kc++) {
                    UInt32 dead = 0;
                    UniChar chars[4];
                    UniCharCount len = 0;
                    OSStatus st = UCKeyTranslate(
                        layout, kc, kUCKeyActionDisplay, 0, kbd_type,
                        kUCKeyTranslateNoDeadKeysBit, &dead, 4, &len, chars
                    );
                    if (st == noErr && len == 1) {
                        int c = tolower((int)chars[0]);
                        if (c >= 'a' && c <= 'z' && fresh[c - 'a'] < 0) {
                            fresh[c - 'a'] = (int16_t)kc;
                        }
                    }
                }
            }
        }
        CFRelease(src);
    }

    if (loaded) {
        pthread_mutex_lock(&g_kbd_layout_mu);
        memcpy(g_kbd_layout_map, fresh, sizeof(fresh));
        g_kbd_layout_at = now;
        pthread_mutex_unlock(&g_kbd_layout_mu);
        if (fresh[idx] >= 0) {
            *out_kc = (uint16_t)fresh[idx];
            return true;
        }
    }
    return false;
}

static uint16_t resolve_key_name(const char *key_name, bool use_active_layout) {
    if (!key_name || !key_name[0]) return 36;
    char low[32];
    size_t n = strlen(key_name);
    if (n >= sizeof(low)) n = sizeof(low) - 1;
    for (size_t i = 0; i < n; i++) low[i] = (char)tolower((unsigned char)key_name[i]);
    low[n] = '\0';

    if (use_active_layout && n == 1 && low[0] >= 'a' && low[0] <= 'z') {
        uint16_t lkc = 0;
        if (lookup_layout_keycode(low[0], &lkc)) return lkc;
    }
    for (size_t i = 0; i < sizeof(kKeyTable) / sizeof(kKeyTable[0]); i++) {
        if (strcmp(kKeyTable[i].name, low) == 0) return kKeyTable[i].keycode;
    }
    return 36;
}

static bool cua_hal_post_key_internal(int32_t pid, uint16_t keycode, uint32_t mods, bool physical_keycode_only) {
    if (pid <= 0 || cua_hal_is_security_prompt_pid(pid) || cua_hal_pid_protects_typing(pid)) return false;
    CGEventFlags flags = 0;
    if (mods & 1) flags |= kCGEventFlagMaskShift;
    if (mods & 2) flags |= kCGEventFlagMaskControl;
    if (mods & 4) flags |= kCGEventFlagMaskAlternate;
    if (mods & 8) flags |= kCGEventFlagMaskCommand;

    bool is_phys_mod = (mods != 0) && (physical_keycode_only || cua_pid_is_iphone_mirror(pid));

    CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keycode, true);
    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keycode, false);
    if (!down || !up) {
        if (down) CFRelease(down);
        if (up) CFRelease(up);
        return false;
    }
    CGEventSetFlags(down, flags);
    // Mac Catalyst stuck-key fix: omit Command flag on key-up so background Catalyst apps
    // never drop the key-up and stick repeating. On mirror HID, keep flags consistent until release.
    CGEventSetFlags(up, is_phys_mod ? flags : (flags & ~kCGEventFlagMaskCommand));
    bool use_auth = is_phys_mod || (mods == 0); // Mirror HID requires keyboard auth + real FlagsChanged!
    if (is_phys_mod) {
        cua_post_mods_flags_changed(pid, mods, true, true);
    }
    cua_sl_post_event_to_pid(pid, down, use_auth);
    usleep(1500);
    cua_sl_post_event_to_pid(pid, up, use_auth);
    if (is_phys_mod) {
        usleep(1000);
        cua_post_mods_flags_changed(pid, mods, false, true);
    }
    CFRelease(down);
    CFRelease(up);
    return true;
}

bool cua_hal_post_key(int32_t pid, uint16_t keycode, uint32_t mods) {
    return cua_hal_post_key_internal(pid, keycode, mods, false);
}

static int32_t cua_resolve_panel_xpc_pid(int32_t pid, uint32_t window_id) {
    if (pid <= 0 || window_id == 0) return pid;
    @autoreleasepool {
        NSDictionary *info = cua_copy_window_dict(window_id);
        if (!info) return pid;
        int layer = [info[(id)kCGWindowLayer] intValue];
        NSString *title = info[(id)kCGWindowName] ?: @"";
        NSString *tl = title.lowercaseString;
        bool is_panel = (layer > 0) ||
                        [tl isEqualToString:@"save"] || [tl isEqualToString:@"open"] ||
                        [tl isEqualToString:@"export"] || [tl hasPrefix:@"save "] ||
                        [tl hasPrefix:@"open "] || [tl hasPrefix:@"export "];
        if (!is_panel) return pid;
        NSRunningApplication *host = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *hname = host.localizedName ?: (info[(id)kCGWindowOwnerName] ?: @"");
        if (hname.length == 0) return pid;
        NSString *needle = [NSString stringWithFormat:@"(%@)", hname];
        for (NSRunningApplication *ra in [NSWorkspace sharedWorkspace].runningApplications) {
            if ([ra.bundleIdentifier isEqualToString:@"com.apple.appkit.xpc.openAndSavePanelService"]) {
                NSString *rn = ra.localizedName ?: @"";
                if ([rn containsString:needle]) {
                    return (int32_t)ra.processIdentifier;
                }
            }
        }
        return pid;
    }
}

bool cua_hal_prime_window(int32_t pid, uint32_t window_id, bool make_key) {
    if (pid <= 0 || window_id == 0 || cua_hal_is_security_prompt_pid(pid)) return false;
    return cua_sl_prime_background_window(pid, window_id, make_key);
}

bool cua_hal_post_key_named(
    int32_t pid,
    uint32_t window_id,
    const char *key_name,
    uint32_t mods,
    bool physical_keycode_only,
    char *method_out,
    int32_t method_cap
) {
    copy_lit(method_out, method_cap, "");
    if (pid <= 0 || cua_hal_is_security_prompt_pid(pid)) return false;
    if (cua_hal_pid_protects_typing(pid)) {
        copy_lit(method_out, method_cap, "secure_input_refused");
        return false;
    }
    int32_t target_pid = physical_keycode_only ? pid : cua_resolve_panel_xpc_pid(pid, window_id);
    if (target_pid != pid && cua_hal_pid_protects_typing(target_pid)) {
        copy_lit(method_out, method_cap, "secure_input_refused");
        return false;
    }
    if (window_id != 0) {
        if (target_pid != pid) {
            (void)cua_sl_prime_background_window(pid, window_id, true);
            (void)cua_sl_prime_background_window(target_pid, window_id, true);
            usleep(18 * 1000);
        } else if (physical_keycode_only || cua_sl_pid_needs_key_prime(pid, NULL)) {
            cua_prime_window_cached(pid, window_id, true, physical_keycode_only ? (8 * 1000) : (15 * 1000));
        } else if (cua_sl_pid_is_chromium_family(pid, NULL)) {
            cua_prime_window_cached(pid, window_id, false, 12 * 1000);
        }
    }
    uint16_t kc = resolve_key_name(key_name, !physical_keycode_only);
    bool ok = cua_hal_post_key_internal(target_pid, kc, mods, physical_keycode_only);
    if (ok) copy_lit(method_out, method_cap, physical_keycode_only ? "skylight_key_physical" : "skylight_key");
    return ok;
}

static void flush_unicode_chunk(int32_t pid, const UniChar *chunk, NSUInteger *chunk_n) {
    if (!chunk_n || *chunk_n == 0) return;
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, 0, false);
    if (down && up) {
        CGEventSetFlags(down, 0); // Prevent Chrome uppercase Shift leak
        CGEventSetFlags(up, 0);
        CGEventKeyboardSetUnicodeString(down, *chunk_n, chunk);
        CGEventKeyboardSetUnicodeString(up, *chunk_n, chunk);
        cua_sl_post_event_to_pid(pid, down, true);
        usleep(1000);
        cua_sl_post_event_to_pid(pid, up, true);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    *chunk_n = 0;
}

// Types Spanish/French/German/Portuguese/Italian/Nordic accented letters and symbols on
// mirrored iOS hardware keyboards via Apple US Option dead-keys (Option+e/n/`/i/u + base letter)
// or direct Option combos (¡ ¿ ç ß € £ « » ø å æ œ), falling back to diacritic-folded ASCII for
// other Latin letters (e.g. ă→a, ș→s, ț→t, ł→l) so multilingual DMs never drop letters.
static bool cua_post_mirror_multilingual_char(int32_t pid, unichar ch) {
    // 1. Direct Option(+Shift) combos (dead_kc == 0xFFFF means single Option combo)
    uint16_t direct_kc = 0xFFFF;
    uint32_t direct_mods = 4; // Option
    switch (ch) {
        case 0x00A1: direct_kc = 18; direct_mods = 4; break; // ¡ Option+1
        case 0x00BF: direct_kc = 44; direct_mods = 5; break; // ¿ Option+Shift+/
        case 0x00E7: direct_kc = 8;  direct_mods = 4; break; // ç Option+c
        case 0x00C7: direct_kc = 8;  direct_mods = 5; break; // Ç Option+Shift+c
        case 0x00DF: direct_kc = 1;  direct_mods = 4; break; // ß Option+s
        case 0x20AC: direct_kc = 19; direct_mods = 5; break; // € Option+Shift+2
        case 0x00A3: direct_kc = 20; direct_mods = 4; break; // £ Option+3
        case 0x00A5: direct_kc = 16; direct_mods = 4; break; // ¥ Option+y
        case 0x00AB: direct_kc = 42; direct_mods = 4; break; // « Option+backslash
        case 0x00BB: direct_kc = 42; direct_mods = 5; break; // » Option+Shift+backslash
        case 0x00F8: direct_kc = 31; direct_mods = 4; break; // ø Option+o
        case 0x00D8: direct_kc = 31; direct_mods = 5; break; // Ø Option+Shift+o
        case 0x00E5: direct_kc = 0;  direct_mods = 4; break; // å Option+a
        case 0x00C5: direct_kc = 0;  direct_mods = 5; break; // Å Option+Shift+a
        case 0x00E6: direct_kc = 39; direct_mods = 4; break; // æ Option+'
        case 0x00C6: direct_kc = 39; direct_mods = 5; break; // Æ Option+Shift+'
        case 0x0153: direct_kc = 12; direct_mods = 4; break; // œ Option+q
        case 0x0152: direct_kc = 12; direct_mods = 5; break; // Œ Option+Shift+q
        default: break;
    }
    if (direct_kc != 0xFFFF) {
        cua_hal_post_key_internal(pid, direct_kc, direct_mods, true);
        usleep(4000);
        return true;
    }

    // 2. Apple US Option dead-keys: Acute(e=14), Grave(`=50), Tilde(n=45), Circumflex(i=34), Umlaut(u=32)
    uint16_t dead_kc = 0xFFFF;
    unichar base_ch = 0;
    switch (ch) {
        // Acute: Option+e
        case 0x00E1: dead_kc = 14; base_ch = 'a'; break; // á
        case 0x00C1: dead_kc = 14; base_ch = 'A'; break; // Á
        case 0x00E9: dead_kc = 14; base_ch = 'e'; break; // é
        case 0x00C9: dead_kc = 14; base_ch = 'E'; break; // É
        case 0x00ED: dead_kc = 14; base_ch = 'i'; break; // í
        case 0x00CD: dead_kc = 14; base_ch = 'I'; break; // Í
        case 0x00F3: dead_kc = 14; base_ch = 'o'; break; // ó
        case 0x00D3: dead_kc = 14; base_ch = 'O'; break; // Ó
        case 0x00FA: dead_kc = 14; base_ch = 'u'; break; // ú
        case 0x00DA: dead_kc = 14; base_ch = 'U'; break; // Ú
        // Grave: Option+`
        case 0x00E0: dead_kc = 50; base_ch = 'a'; break; // à
        case 0x00C0: dead_kc = 50; base_ch = 'A'; break; // À
        case 0x00E8: dead_kc = 50; base_ch = 'e'; break; // è
        case 0x00C8: dead_kc = 50; base_ch = 'E'; break; // È
        case 0x00EC: dead_kc = 50; base_ch = 'i'; break; // ì
        case 0x00CC: dead_kc = 50; base_ch = 'I'; break; // Ì
        case 0x00F2: dead_kc = 50; base_ch = 'o'; break; // ò
        case 0x00D2: dead_kc = 50; base_ch = 'O'; break; // Ò
        case 0x00F9: dead_kc = 50; base_ch = 'u'; break; // ù
        case 0x00D9: dead_kc = 50; base_ch = 'U'; break; // Ù
        // Tilde: Option+n
        case 0x00F1: dead_kc = 45; base_ch = 'n'; break; // ñ
        case 0x00D1: dead_kc = 45; base_ch = 'N'; break; // Ñ
        case 0x00E3: dead_kc = 45; base_ch = 'a'; break; // ã
        case 0x00C3: dead_kc = 45; base_ch = 'A'; break; // Ã
        case 0x00F5: dead_kc = 45; base_ch = 'o'; break; // õ
        case 0x00D5: dead_kc = 45; base_ch = 'O'; break; // Õ
        // Circumflex: Option+i
        case 0x00E2: dead_kc = 34; base_ch = 'a'; break; // â
        case 0x00C2: dead_kc = 34; base_ch = 'A'; break; // Â
        case 0x00EA: dead_kc = 34; base_ch = 'e'; break; // ê
        case 0x00CA: dead_kc = 34; base_ch = 'E'; break; // Ê
        case 0x00EE: dead_kc = 34; base_ch = 'i'; break; // î
        case 0x00CE: dead_kc = 34; base_ch = 'I'; break; // Î
        case 0x00F4: dead_kc = 34; base_ch = 'o'; break; // ô
        case 0x00D4: dead_kc = 34; base_ch = 'O'; break; // Ô
        case 0x00FB: dead_kc = 34; base_ch = 'u'; break; // û
        case 0x00DB: dead_kc = 34; base_ch = 'U'; break; // Û
        // Umlaut / Diaeresis: Option+u
        case 0x00E4: dead_kc = 32; base_ch = 'a'; break; // ä
        case 0x00C4: dead_kc = 32; base_ch = 'A'; break; // Ä
        case 0x00EB: dead_kc = 32; base_ch = 'e'; break; // ë
        case 0x00CB: dead_kc = 32; base_ch = 'E'; break; // Ë
        case 0x00EF: dead_kc = 32; base_ch = 'i'; break; // ï
        case 0x00CF: dead_kc = 32; base_ch = 'I'; break; // Ï
        case 0x00F6: dead_kc = 32; base_ch = 'o'; break; // ö
        case 0x00D6: dead_kc = 32; base_ch = 'O'; break; // Ö
        case 0x00FC: dead_kc = 32; base_ch = 'u'; break; // ü
        case 0x00DC: dead_kc = 32; base_ch = 'U'; break; // Ü
        case 0x00FF: dead_kc = 32; base_ch = 'y'; break; // ÿ
        default: break;
    }
    if (dead_kc != 0xFFFF && base_ch != 0) {
        uint16_t bkc = 0; bool bsh = false;
        if (lookup_us_keycode_for_char(base_ch, &bkc, &bsh)) {
            cua_hal_post_key_internal(pid, dead_kc, 4 /* Option */, true);
            usleep(4500);
            cua_hal_post_key_internal(pid, bkc, bsh ? 1 : 0, true);
            usleep(3500);
            return true;
        }
    }

    // 3. Fallback for other Latin diacritics without US Option dead-keys (e.g. ă→a, ș→s, ț→t, ł→l):
    // fold diacritics to ASCII base letter so words stay legible instead of dropping characters.
    NSString *one = [NSString stringWithCharacters:&ch length:1];
    NSString *folded = [one stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:[NSLocale localeWithLocaleIdentifier:@"en_US"]];
    if (folded.length == 1) {
        unichar fc = [folded characterAtIndex:0];
        if (fc == 0x0142) fc = 'l'; // ł
        else if (fc == 0x0141) fc = 'L'; // Ł
        else if (fc == 0x0131) fc = 'i'; // ı
        uint16_t fkc = 0; bool fsh = false;
        if (lookup_us_keycode_for_char(fc, &fkc, &fsh)) {
            cua_hal_post_key_internal(pid, fkc, fsh ? 1 : 0, true);
            usleep(3000);
            return true;
        }
    }
    return false;
}

// Batched Unicode typing (up to 16 UTF-16 units/event) OR physical US keycode synthesis
// (required for iPhone Mirroring com.apple.ScreenContinuity & Screen Sharing / iOS Simulator).
bool cua_hal_post_text_ex(
    int32_t pid,
    uint32_t window_id,
    const char *utf8_text,
    bool physical_keycode_only,
    char *method_out,
    int32_t method_cap
) {
    copy_lit(method_out, method_cap, "");
    if (pid <= 0 || !utf8_text || !utf8_text[0] || cua_hal_is_security_prompt_pid(pid)) return false;
    if (cua_hal_pid_protects_typing(pid)) {
        copy_lit(method_out, method_cap, "secure_input_refused");
        return false;
    }
    int32_t target_pid = physical_keycode_only ? pid : cua_resolve_panel_xpc_pid(pid, window_id);
    if (target_pid != pid && cua_hal_pid_protects_typing(target_pid)) {
        copy_lit(method_out, method_cap, "secure_input_refused");
        return false;
    }
    if (window_id != 0) {
        if (target_pid != pid) {
            (void)cua_sl_prime_background_window(pid, window_id, true);
            (void)cua_sl_prime_background_window(target_pid, window_id, true);
            usleep(18 * 1000);
        } else if (physical_keycode_only || cua_sl_pid_needs_key_prime(pid, NULL)) {
            cua_prime_window_cached(pid, window_id, true, physical_keycode_only ? (8 * 1000) : (15 * 1000));
        } else if (cua_sl_pid_is_chromium_family(pid, NULL)) {
            cua_prime_window_cached(pid, window_id, false, 12 * 1000);
        }
    }
    pid = target_pid;
    @autoreleasepool {
        NSString *s = [NSString stringWithUTF8String:utf8_text];
        if (!s) return false;
        NSUInteger len = s.length;

        // SwiftUI/AppKit key-handler apps (Calculator) and Metal/GPUI terminals & editors
        // (Ghostty, Zed, Alacritty, Kitty) inspect virtual keycodes and drop batched keycode=0 Unicode chunks.
        if (!physical_keycode_only && cua_sl_pid_needs_physical_keys(pid, NULL)) {
            physical_keycode_only = true;
        }

        if (physical_keycode_only) {
            // Synthesize real physical keycodes + hardware kCGEventFlagsChanged Shift transitions
            // so Device Hub / iPhone Mirroring preserves uppercase letters & shifted punctuation (!?@:).
            bool is_mirror = cua_pid_is_iphone_mirror(pid);
            bool shift_held = false;
            NSUInteger burst_chars = 0;
            unichar prev_ch = 0; // previous typed key, for digraph-aware cadence
            for (NSUInteger i = 0; i < len; i++) {
                unichar ch = [s characterAtIndex:i];
                // Collapse CRLF to single LF so multiline drafts never send double Return.
                if (ch == '\r' && (i + 1) < len && [s characterAtIndex:(i + 1)] == '\n') continue;
                // Handle UTF-16 surrogate pairs (e.g. emoji) cleanly instead of splitting.
                if (ch >= 0xD800 && ch <= 0xDBFF && (i + 1) < len) {
                    UniChar low = [s characterAtIndex:(i + 1)];
                    i++;
                    if (is_mirror) continue;
                    if (shift_held) {
                        cua_post_modifier_flags_changed(pid, 56 /* kVK_Shift */, 0, false, true);
                        shift_held = false;
                        usleep(1000);
                    }
                    UniChar pair[2] = { ch, low };
                    NSUInteger pair_n = 2;
                    flush_unicode_chunk(pid, pair, &pair_n);
                    if (cua_motor_biometric()) {
                        usleep(cua_typing_interval_us(prev_ch, ch, is_mirror));
                    }
                    prev_ch = ch;
                    continue;
                }
                // Normalize smart typography to US ASCII physical keys so em-dashes / curly quotes
                // never fall through to keycode=0 (which iOS HID translates as literal 'a'!).
                switch (ch) {
                    case 0x2018: case 0x2019: case 0x2032: ch = '\''; break; // ‘ ’ ′
                    case 0x201C: case 0x201D: case 0x2033: ch = '"';  break; // “ ” ″
                    case 0x2013: case 0x2014: case 0x2212: ch = '-';  break; // – — −
                    case 0x00A0: case 0x2009: case 0x202F: ch = ' ';  break; // nbsp / thin spaces
                    default: break;
                }
                if (ch == 0x2026) { // … -> "..."
                    if (shift_held) {
                        cua_post_modifier_flags_changed(pid, 56, 0, false, true);
                        shift_held = false;
                        usleep(1000);
                    }
                    uint16_t dot_kc = 0; bool dot_sh = false;
                    if (lookup_us_keycode_for_char('.', &dot_kc, &dot_sh)) {
                        for (int d = 0; d < 3; d++) {
                            CGEventRef dn = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)dot_kc, true);
                            CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)dot_kc, false);
                            if (dn && up) {
                                CGEventSetFlags(dn, 0); CGEventSetFlags(up, 0);
                                cua_sl_post_event_to_pid(pid, dn, true);
                                usleep(cua_motor_biometric()
                                    ? (useconds_t)((is_mirror ? 16.0 : 12.0) * 1000.0 + cua_rand01() * 20.0 * 1000.0)
                                    : 900);
                                cua_sl_post_event_to_pid(pid, up, true);
                            }
                            if (dn) CFRelease(dn);
                            if (up) CFRelease(up);
                            usleep(cua_motor_biometric()
                                ? cua_typing_interval_us(prev_ch, '.', is_mirror)
                                : 1200);
                            prev_ch = '.';
                        }
                    }
                    continue;
                }
                uint16_t kc = 0;
                bool shift = false;
                if (lookup_us_keycode_for_char(ch, &kc, &shift)) {
                    if (shift != shift_held) {
                        cua_post_modifier_flags_changed(pid, 56 /* kVK_Shift */, shift ? kCGEventFlagMaskShift : 0, shift, true);
                        shift_held = shift;
                        usleep(1200);
                    }
                    CGEventFlags fl = shift ? kCGEventFlagMaskShift : 0;
                    CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)kc, true);
                    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)kc, false);
                    if (down && up) {
                        CGEventSetFlags(down, fl);
                        CGEventSetFlags(up, fl);
                        cua_sl_post_event_to_pid(pid, down, true);
                        usleep(cua_motor_biometric()
                            ? (useconds_t)((is_mirror ? 16.0 : 12.0) * 1000.0 + cua_rand01() * 24.0 * 1000.0)
                            : (is_mirror ? 1500 : 900));
                        cua_sl_post_event_to_pid(pid, up, true);
                    }
                    if (down) CFRelease(down);
                    if (up) CFRelease(up);
                    // Human motor profile: log-normal, digraph-aware inter-key interval.
                    usleep(cua_motor_biometric() ? cua_typing_interval_us(prev_ch, ch, is_mirror)
                                                 : (is_mirror ? 3000 : 1300));
                    prev_ch = ch;
                    // Device Hub's mirrored iOS HID queue drops bursts beyond ~55 rapid key events;
                    // a brief drain pause every 20 chars keeps 100+ char outreach DMs 100% lossless.
                    if (is_mirror) {
                        burst_chars++;
                        if (burst_chars >= 20) {
                            burst_chars = 0;
                            usleep(24 * 1000);
                        }
                    }
                } else {
                    if (shift_held) {
                        cua_post_modifier_flags_changed(pid, 56 /* kVK_Shift */, 0, false, true);
                        shift_held = false;
                        usleep(1000);
                    }
                    // On Device Hub / iPhone Mirroring, synthesize accented European letters/symbols
                    // via Apple hardware Option dead-keys (á é í ó ú ñ ¿ ¡ ç ß ö ü ...) or Latin fold;
                    // never post keycode=0 (which iOS HID translates as literal 'a').
                    if (is_mirror) {
                        if (cua_post_mirror_multilingual_char(pid, ch)) {
                            if (cua_motor_biometric()) {
                                usleep(cua_typing_interval_us(prev_ch, ch, is_mirror));
                            }
                            prev_ch = ch;
                            burst_chars += 2;
                            if (burst_chars >= 20) {
                                burst_chars = 0;
                                usleep(24 * 1000);
                            }
                        }
                        continue;
                    }
                    // Non-ASCII fallback for macOS desktop apps: Unicode event.
                    UniChar u = ch;
                    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
                    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, 0, false);
                    if (down && up) {
                        CGEventSetFlags(down, 0);
                        CGEventSetFlags(up, 0);
                        CGEventKeyboardSetUnicodeString(down, 1, &u);
                        CGEventKeyboardSetUnicodeString(up, 1, &u);
                        cua_sl_post_event_to_pid(pid, down, true);
                        cua_sl_post_event_to_pid(pid, up, true);
                    }
                    if (down) CFRelease(down);
                    if (up) CFRelease(up);
                    if (cua_motor_biometric()) {
                        usleep(cua_typing_interval_us(prev_ch, ch, is_mirror));
                    }
                    prev_ch = ch;
                }
            }
            if (shift_held) {
                cua_post_modifier_flags_changed(pid, 56 /* kVK_Shift */, 0, false, true);
            }
            // Give Device Hub / mirrored iOS a length-scaled tail drain so 150-250 char DMs
            // finish draining out of the mirrored iOS HID queue before returning (prevents
            // screenshots or subsequent taps from racing the final 15-20 characters).
            if (is_mirror && len > 0) {
                useconds_t drain_ms = (useconds_t)(60 + len * 2);
                if (drain_ms > 420) drain_ms = 420;
                if (len <= 20) drain_ms = 45;
                usleep(drain_ms * 1000);
            }
            copy_lit(method_out, method_cap, "skylight_text_physical");
            return true;
        }

        // Fast batched Unicode path (<= 16 UTF-16 units per CGEvent; Apple cap is 20).
        // Real Return (36) / Tab (48) keycodes for \n, \r, \t (Chrome/LibreOffice ignore Unicode \n).
        // For Enter-to-send chat apps (Messages, Slack, Discord, WhatsApp, Telegram), use
        // Option+Return (Messages) or Shift+Return so \n inserts a soft newline instead of sending!
        uint32_t nl_mods = 0;
        char bid_txt[128] = {0};
        cua_sl_pid_copy_bundle_id(pid, bid_txt, sizeof(bid_txt));
        if (strcmp(bid_txt, "com.apple.MobileSMS") == 0) {
            nl_mods = 4; // Option+Return in Apple Messages
        } else if (strcmp(bid_txt, "com.tinyspeck.slackmacgap") == 0 ||
                   strcmp(bid_txt, "com.hnc.Discord") == 0 ||
                   strcmp(bid_txt, "net.whatsapp.WhatsApp") == 0 ||
                   strcmp(bid_txt, "ru.keepcoder.Telegram") == 0) {
            nl_mods = 1; // Shift+Return in Slack / Discord / WhatsApp / Telegram
        }
        // Biometric: one character (or UTF-16 surrogate pair) per event with human log-normal
        // cadence (no 16-char bursts), so keystroke rhythm is indistinguishable from a person.
        if (cua_motor_biometric()) {
            unichar prev_ch = 0;
            for (NSUInteger i = 0; i < len; i++) {
                UniChar ch = [s characterAtIndex:i];
                // Collapse CRLF to single LF so multiline drafts never send double Return.
                if (ch == '\r' && (i + 1) < len && [s characterAtIndex:(i + 1)] == '\n') continue;
                if (ch == '\n' || ch == '\r' || ch == '\t') {
                    (void)cua_hal_post_key(pid, (ch == '\t') ? 48 : 36, (ch == '\t') ? 0 : nl_mods);
                    usleep(cua_typing_interval_us(prev_ch, ch, false));
                    prev_ch = ch;
                    continue;
                }
                // Keep UTF-16 surrogate pairs (emoji / supplementary Unicode) atomic in one CGEvent.
                if (ch >= 0xD800 && ch <= 0xDBFF && (i + 1) < len) {
                    UniChar pair[2] = { ch, [s characterAtIndex:(i + 1)] };
                    NSUInteger pair_n = 2;
                    flush_unicode_chunk(pid, pair, &pair_n);
                    i++;
                    usleep(cua_typing_interval_us(prev_ch, ch, false));
                    prev_ch = ch;
                    continue;
                }
                UniChar one = ch;
                NSUInteger one_n = 1;
                flush_unicode_chunk(pid, &one, &one_n);
                usleep(cua_typing_interval_us(prev_ch, ch, false));
                prev_ch = ch;
            }
            copy_lit(method_out, method_cap, "skylight_text_human");
            return true;
        }

        UniChar chunk[16];
        NSUInteger chunk_n = 0;

        for (NSUInteger i = 0; i < len; i++) {
            UniChar ch = [s characterAtIndex:i];
            if (ch == '\n' || ch == '\r' || ch == '\t') {
                flush_unicode_chunk(pid, chunk, &chunk_n);
                (void)cua_hal_post_key(pid, (ch == '\t') ? 48 : 36, (ch == '\t') ? 0 : nl_mods);
                continue;
            }
            chunk[chunk_n++] = ch;
            if (chunk_n == 16) flush_unicode_chunk(pid, chunk, &chunk_n);
        }
        flush_unicode_chunk(pid, chunk, &chunk_n);
        copy_lit(method_out, method_cap, "skylight_text_batched");
        return true;
    }
}

bool cua_hal_post_text(int32_t pid, const char *utf8_text) {
    return cua_hal_post_text_ex(pid, 0, utf8_text, false, NULL, 0);
}

// ── Strict Keys-Only Locked-Screen Delivery (Zero AX / Zero Pointer / Re-Checked) ─

static int32_t cua_locked_recheck_guard(int32_t pid, uint32_t window_id) {
    if (pid <= 0 || window_id == 0 || cua_hal_is_security_prompt_pid(pid)) {
        return CUA_LOCKED_DELIVER_POLICY_REFUSED;
    }
    if (!cua_hal_is_screen_locked()) {
        return CUA_LOCKED_DELIVER_UNLOCKED_ABORT;
    }
    bool target_onscreen = false;
    int32_t siblings = cua_hal_locked_on_screen_siblings(pid, window_id, &target_onscreen);
    if (siblings < 0 || !target_onscreen) {
        return CUA_LOCKED_DELIVER_OFFSCREEN_ABORT;
    }
    if (siblings > 0) {
        return CUA_LOCKED_DELIVER_SIBLING_ABORT;
    }
    return CUA_LOCKED_DELIVER_OK;
}

static int32_t cua_locked_flush_unicode_chunk(int32_t pid, uint32_t window_id, const UniChar *chunk, NSUInteger *chunk_n) {
    if (!chunk_n || *chunk_n == 0) return CUA_LOCKED_DELIVER_OK;
    int32_t g = cua_locked_recheck_guard(pid, window_id);
    if (g != CUA_LOCKED_DELIVER_OK) {
        *chunk_n = 0;
        return g;
    }
    flush_unicode_chunk(pid, chunk, chunk_n);
    return CUA_LOCKED_DELIVER_OK;
}

int32_t cua_hal_post_key_locked_only(
    int32_t pid,
    uint32_t window_id,
    const char *key_name,
    uint32_t mods,
    bool physical_keycode_only,
    char *method_out,
    int32_t method_cap
) {
    copy_lit(method_out, method_cap, "");
    int32_t g = cua_locked_recheck_guard(pid, window_id);
    if (g != CUA_LOCKED_DELIVER_OK) return g;

    if (physical_keycode_only || cua_sl_pid_needs_key_prime(pid, NULL)) {
        cua_prime_window_cached(pid, window_id, true, physical_keycode_only ? (8 * 1000) : (15 * 1000));
    } else if (cua_sl_pid_is_chromium_family(pid, NULL)) {
        cua_prime_window_cached(pid, window_id, false, 12 * 1000);
    }

    // Re-check immediately before key-down in case the session unlocked or a sibling opened during prime.
    g = cua_locked_recheck_guard(pid, window_id);
    if (g != CUA_LOCKED_DELIVER_OK) return g;

    uint16_t kc = resolve_key_name(key_name, !physical_keycode_only);
    bool ok = cua_hal_post_key_internal(pid, kc, mods, physical_keycode_only);
    if (!ok) return CUA_LOCKED_DELIVER_FAILED;
    copy_lit(method_out, method_cap, physical_keycode_only ? "skylight_locked_key_physical" : "skylight_locked_key");
    return CUA_LOCKED_DELIVER_OK;
}

int32_t cua_hal_post_text_locked_only(
    int32_t pid,
    uint32_t window_id,
    const char *utf8_text,
    bool physical_keycode_only,
    char *method_out,
    int32_t method_cap
) {
    copy_lit(method_out, method_cap, "");
    int32_t g = cua_locked_recheck_guard(pid, window_id);
    if (g != CUA_LOCKED_DELIVER_OK) return g;
    if (!utf8_text || !utf8_text[0]) {
        copy_lit(method_out, method_cap, "skylight_locked_text_noop");
        return CUA_LOCKED_DELIVER_OK;
    }

    if (physical_keycode_only || cua_sl_pid_needs_key_prime(pid, NULL)) {
        cua_prime_window_cached(pid, window_id, true, physical_keycode_only ? (8 * 1000) : (15 * 1000));
    } else if (cua_sl_pid_is_chromium_family(pid, NULL)) {
        cua_prime_window_cached(pid, window_id, false, 12 * 1000);
    }

    @autoreleasepool {
        NSString *s = [NSString stringWithUTF8String:utf8_text];
        if (!s) return CUA_LOCKED_DELIVER_FAILED;
        NSUInteger len = s.length;

        if (!physical_keycode_only) {
            NSRunningApplication *ra_chk = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            if (cua_sl_pid_needs_physical_keys(pid, ra_chk.bundleIdentifier.UTF8String)) {
                physical_keycode_only = true;
            }
        }

        if (physical_keycode_only) {
            bool is_mirror = cua_pid_is_iphone_mirror(pid);
            bool shift_held = false;
            NSUInteger burst_chars = 0;
            unichar prev_ch = 0;
            for (NSUInteger i = 0; i < len; i++) {
                unichar ch = [s characterAtIndex:i];
                if (ch == '\r' && (i + 1) < len && [s characterAtIndex:(i + 1)] == '\n') continue;

                // Re-verify lock + sole on-screen window right before every key-down.
                g = cua_locked_recheck_guard(pid, window_id);
                if (g != CUA_LOCKED_DELIVER_OK) {
                    if (shift_held) {
                        cua_post_modifier_flags_changed(pid, 56 /* kVK_Shift */, 0, false, true);
                    }
                    return g;
                }

                if (ch >= 0xD800 && ch <= 0xDBFF && (i + 1) < len) {
                    UniChar low = [s characterAtIndex:(i + 1)];
                    i++;
                    if (is_mirror) continue;
                    if (shift_held) {
                        cua_post_modifier_flags_changed(pid, 56 /* kVK_Shift */, 0, false, true);
                        shift_held = false;
                        usleep(1000);
                    }
                    UniChar pair[2] = { ch, low };
                    NSUInteger pair_n = 2;
                    flush_unicode_chunk(pid, pair, &pair_n);
                    if (cua_motor_biometric()) {
                        usleep(cua_typing_interval_us(prev_ch, ch, is_mirror));
                    }
                    prev_ch = ch;
                    continue;
                }
                switch (ch) {
                    case 0x2018: case 0x2019: case 0x2032: ch = '\''; break;
                    case 0x201C: case 0x201D: case 0x2033: ch = '"';  break;
                    case 0x2013: case 0x2014: case 0x2212: ch = '-';  break;
                    case 0x00A0: case 0x2009: case 0x202F: ch = ' ';  break;
                    default: break;
                }
                if (ch == 0x2026) {
                    if (shift_held) {
                        cua_post_modifier_flags_changed(pid, 56, 0, false, true);
                        shift_held = false;
                        usleep(1000);
                    }
                    uint16_t dot_kc = 0; bool dot_sh = false;
                    if (lookup_us_keycode_for_char('.', &dot_kc, &dot_sh)) {
                        for (int d = 0; d < 3; d++) {
                            g = cua_locked_recheck_guard(pid, window_id);
                            if (g != CUA_LOCKED_DELIVER_OK) return g;
                            CGEventRef dn = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)dot_kc, true);
                            CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)dot_kc, false);
                            if (dn && up) {
                                CGEventSetFlags(dn, 0); CGEventSetFlags(up, 0);
                                cua_sl_post_event_to_pid(pid, dn, true);
                                usleep(cua_motor_biometric()
                                    ? (useconds_t)((is_mirror ? 16.0 : 12.0) * 1000.0 + cua_rand01() * 20.0 * 1000.0)
                                    : 900);
                                cua_sl_post_event_to_pid(pid, up, true);
                            }
                            if (dn) CFRelease(dn);
                            if (up) CFRelease(up);
                            usleep(cua_motor_biometric()
                                ? cua_typing_interval_us(prev_ch, '.', is_mirror)
                                : 1200);
                            prev_ch = '.';
                        }
                    }
                    continue;
                }
                uint16_t kc = 0;
                bool shift = false;
                if (lookup_us_keycode_for_char(ch, &kc, &shift)) {
                    if (shift != shift_held) {
                        cua_post_modifier_flags_changed(pid, 56 /* kVK_Shift */, shift ? kCGEventFlagMaskShift : 0, shift, true);
                        shift_held = shift;
                        usleep(1200);
                    }
                    CGEventFlags fl = shift ? kCGEventFlagMaskShift : 0;
                    CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)kc, true);
                    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)kc, false);
                    if (down && up) {
                        CGEventSetFlags(down, fl);
                        CGEventSetFlags(up, fl);
                        cua_sl_post_event_to_pid(pid, down, true);
                        usleep(cua_motor_biometric()
                            ? (useconds_t)((is_mirror ? 16.0 : 12.0) * 1000.0 + cua_rand01() * 24.0 * 1000.0)
                            : (is_mirror ? 1500 : 900));
                        cua_sl_post_event_to_pid(pid, up, true);
                    }
                    if (down) CFRelease(down);
                    if (up) CFRelease(up);
                    usleep(cua_motor_biometric() ? cua_typing_interval_us(prev_ch, ch, is_mirror)
                                                 : (is_mirror ? 3000 : 1300));
                    prev_ch = ch;
                    if (is_mirror) {
                        burst_chars++;
                        if (burst_chars >= 20) {
                            burst_chars = 0;
                            usleep(24 * 1000);
                        }
                    }
                } else {
                    if (shift_held) {
                        cua_post_modifier_flags_changed(pid, 56 /* kVK_Shift */, 0, false, true);
                        shift_held = false;
                        usleep(1000);
                    }
                    if (is_mirror) {
                        if (cua_post_mirror_multilingual_char(pid, ch)) {
                            if (cua_motor_biometric()) {
                                usleep(cua_typing_interval_us(prev_ch, ch, is_mirror));
                            }
                            prev_ch = ch;
                            burst_chars += 2;
                            if (burst_chars >= 20) {
                                burst_chars = 0;
                                usleep(24 * 1000);
                            }
                        }
                        continue;
                    }
                    UniChar u = ch;
                    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
                    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, 0, false);
                    if (down && up) {
                        CGEventSetFlags(down, 0);
                        CGEventSetFlags(up, 0);
                        CGEventKeyboardSetUnicodeString(down, 1, &u);
                        CGEventKeyboardSetUnicodeString(up, 1, &u);
                        cua_sl_post_event_to_pid(pid, down, true);
                        cua_sl_post_event_to_pid(pid, up, true);
                    }
                    if (down) CFRelease(down);
                    if (up) CFRelease(up);
                    if (cua_motor_biometric()) {
                        usleep(cua_typing_interval_us(prev_ch, ch, is_mirror));
                    }
                    prev_ch = ch;
                }
            }
            if (shift_held) {
                cua_post_modifier_flags_changed(pid, 56 /* kVK_Shift */, 0, false, true);
            }
            copy_lit(method_out, method_cap, "skylight_locked_text_physical");
            return CUA_LOCKED_DELIVER_OK;
        }

        uint32_t nl_mods = 0;
        NSRunningApplication *ra_txt = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *bid_txt = ra_txt.bundleIdentifier ?: @"";
        if ([bid_txt isEqualToString:@"com.apple.MobileSMS"]) {
            nl_mods = 4;
        } else if ([bid_txt isEqualToString:@"com.tinyspeck.slackmacgap"] ||
                   [bid_txt isEqualToString:@"com.hnc.Discord"] ||
                   [bid_txt isEqualToString:@"net.whatsapp.WhatsApp"] ||
                   [bid_txt isEqualToString:@"ru.keepcoder.Telegram"]) {
            nl_mods = 1;
        }

        if (cua_motor_biometric()) {
            unichar prev_ch = 0;
            for (NSUInteger i = 0; i < len; i++) {
                UniChar ch = [s characterAtIndex:i];
                if (ch == '\r' && (i + 1) < len && [s characterAtIndex:(i + 1)] == '\n') continue;
                g = cua_locked_recheck_guard(pid, window_id);
                if (g != CUA_LOCKED_DELIVER_OK) return g;
                if (ch == '\n' || ch == '\r' || ch == '\t') {
                    (void)cua_hal_post_key(pid, (ch == '\t') ? 48 : 36, (ch == '\t') ? 0 : nl_mods);
                    usleep(cua_typing_interval_us(prev_ch, ch, false));
                    prev_ch = ch;
                    continue;
                }
                if (ch >= 0xD800 && ch <= 0xDBFF && (i + 1) < len) {
                    UniChar pair[2] = { ch, [s characterAtIndex:(i + 1)] };
                    NSUInteger pair_n = 2;
                    flush_unicode_chunk(pid, pair, &pair_n);
                    i++;
                    usleep(cua_typing_interval_us(prev_ch, ch, false));
                    prev_ch = ch;
                    continue;
                }
                UniChar one = ch;
                NSUInteger one_n = 1;
                flush_unicode_chunk(pid, &one, &one_n);
                usleep(cua_typing_interval_us(prev_ch, ch, false));
                prev_ch = ch;
            }
            copy_lit(method_out, method_cap, "skylight_locked_text_human");
            return CUA_LOCKED_DELIVER_OK;
        }

        UniChar chunk[16];
        NSUInteger chunk_n = 0;
        for (NSUInteger i = 0; i < len; i++) {
            UniChar ch = [s characterAtIndex:i];
            if (ch == '\r' && (i + 1) < len && [s characterAtIndex:(i + 1)] == '\n') continue;
            if (ch == '\n' || ch == '\r' || ch == '\t') {
                g = cua_locked_flush_unicode_chunk(pid, window_id, chunk, &chunk_n);
                if (g != CUA_LOCKED_DELIVER_OK) return g;
                g = cua_locked_recheck_guard(pid, window_id);
                if (g != CUA_LOCKED_DELIVER_OK) return g;
                (void)cua_hal_post_key(pid, (ch == '\t') ? 48 : 36, (ch == '\t') ? 0 : nl_mods);
                continue;
            }
            chunk[chunk_n++] = ch;
            if (chunk_n == 16) {
                g = cua_locked_flush_unicode_chunk(pid, window_id, chunk, &chunk_n);
                if (g != CUA_LOCKED_DELIVER_OK) return g;
            }
        }
        g = cua_locked_flush_unicode_chunk(pid, window_id, chunk, &chunk_n);
        if (g != CUA_LOCKED_DELIVER_OK) return g;
        copy_lit(method_out, method_cap, "skylight_locked_text_batched");
        return CUA_LOCKED_DELIVER_OK;
    }
}

static bool cua_hal_post_drag_internal(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms, uint32_t mods, bool is_swipe) {
    if (pid <= 0 || cua_hal_is_security_prompt_pid(pid)) return false;
    CGRect bounds = CGRectZero;
    if (!cua_window_bounds(window_id, &bounds)) return false;

    int64_t group = atomic_fetch_add(&g_click_group_seq, 1);
    bool is_mirror = cua_pid_is_iphone_mirror(pid);
    if (!is_mirror) {
        (void)cua_hal_wait_hid_typing_quiet(320, 2500);
    }
    bool needs_key_prime = is_mirror || cua_sl_pid_needs_key_prime(pid, NULL);
    bool is_chromium = (!needs_key_prime) && cua_sl_pid_is_chromium_family(pid, NULL);
    if (needs_key_prime && window_id != 0) {
        cua_prime_window_cached(pid, window_id, true, is_mirror ? (8 * 1000) : (18 * 1000));
    } else if (is_chromium && window_id != 0) {
        cua_prime_window_cached(pid, window_id, false, 15 * 1000);
    }

    CGEventFlags flags = 0;
    if (mods & 1) flags |= kCGEventFlagMaskShift;
    if (mods & 2) flags |= kCGEventFlagMaskControl;
    if (mods & 4) flags |= kCGEventFlagMaskAlternate;
    if (mods & 8) flags |= kCGEventFlagMaskCommand;

    uint32_t dur = (duration_ms > 20) ? duration_ms : (is_swipe ? 130 : 180);
    if (cua_motor_biometric()) {
        // Human flick/drag duration: jitter around explicit duration_ms when provided,
        // or choose a believable human band when defaulted.
        if (duration_ms > 20) {
            double jittered = (double)duration_ms * (0.88 + cua_rand01() * 0.24);
            if (jittered < 40.0) jittered = 40.0;
            if (jittered > 65535.0) jittered = 65535.0;
            dur = (uint32_t)jittered;
        } else {
            dur = (uint32_t)((is_swipe ? 140.0 : 200.0) + cua_rand01() * (is_swipe ? 80.0 : 160.0));
        }
    }
    int steps = (is_mirror && dur <= 150) ? 10 : 14;
    if (cua_motor_biometric()) {
        steps = is_swipe ? (10 + (int)arc4random_uniform(5)) : (12 + (int)arc4random_uniform(7));
    }
    uint32_t step_us = (uint32_t)(dur * 1000 / steps);

    double wx0 = bounds.size.width * x0, wy0 = bounds.size.height * y0;
    double wx1 = bounds.size.width * x1, wy1 = bounds.size.height * y1;
    CGPoint p0 = CGPointMake(bounds.origin.x + wx0, bounds.origin.y + wy0);
    CGPoint p1 = CGPointMake(bounds.origin.x + wx1, bounds.origin.y + wy1);

    // A tiny lateral bow keeps touch swipes from being pixel-perfect straight lines.
    double bow_amp = 0.0, bperpx = 0.0, bperpy = 0.0;
    if (cua_motor_biometric()) {
        double swx = wx1 - wx0, swy = wy1 - wy0;
        double slen = hypot(swx, swy);
        if (slen > 1.0) {
            bow_amp = (cua_rand01() * 2.0 - 1.0) * 0.02 * slen;
            bperpx = -swy / slen;
            bperpy = swx / slen;
        }
    }

    int64_t evnum = 1;
    if (cua_motor_biometric() && flags == 0) {
        evnum = cua_motor_glide(pid, window_id, bounds, wx0, wy0, group, 0, is_mirror, evnum);
        usleep(is_mirror ? (12 * 1000) : (8 * 1000));
    } else {
        CGEventRef mv = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, p0, kCGMouseButtonLeft);
        if (mv) {
            cua_sl_stamp_mouse_fields(mv, pid, window_id, group, evnum++, 0, 0, 0, wx0, wy0);
            if (flags) CGEventSetFlags(mv, flags);
            cua_sl_post_event_to_pid(pid, mv, false);
            CFRelease(mv);
            if (is_mirror) usleep(5 * 1000);
            else if (is_chromium) usleep(12 * 1000);
        }
    }

    CGEventRef down = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, p0, kCGMouseButtonLeft);
    if (!down) return false;
    cua_sl_stamp_mouse_fields(down, pid, window_id, group, evnum++, 1, 0, 0, wx0, wy0);
    if (flags) CGEventSetFlags(down, flags);
    cua_sl_post_event_to_pid(pid, down, false);
    CFRelease(down);
    if (cua_motor_biometric()) {
        // Finger contact dwell before motion: a real tap/swipe is never press-and-move in 0 ms.
        usleep((useconds_t)((is_swipe ? 16.0 : 34.0) * 1000.0 + cua_rand01() * (is_swipe ? 34.0 : 46.0) * 1000.0));
    } else {
        usleep(is_mirror ? (10 * 1000) : (12 * 1000));
    }

    double min_wx = fmin(0.0, fmin(wx0, wx1));
    double max_wx = fmax(bounds.size.width, fmax(wx0, wx1));
    double min_wy = fmin(0.0, fmin(wy0, wy1));
    double max_wy = fmax(bounds.size.height, fmax(wy0, wy1));

    for (int i = 1; i <= steps; i++) {
        float t = (float)i / (float)steps;
        // Flick swipes (is_swipe=true) accelerate (t^1.35) so iOS receives release velocity
        // for TikTok FYP paging & edge swipes; non-inertia list drags decelerate smoothly
        // (cubic ease-out on mirror, MinJerk on desktop) so UIScrollView stops dead still.
        float e;
        if (is_swipe) {
            e = powf(t, 1.35f);
        } else if (is_mirror) {
            float inv = 1.0f - t;
            e = 1.0f - inv * inv * inv;
        } else {
            e = t * t * t * (10.0f + t * (-15.0f + 6.0f * t));
        }
        double wx = wx0 + (wx1 - wx0) * e;
        double wy = wy0 + (wy1 - wy0) * e;
        if (bow_amp != 0.0 && i < steps) {
            double bow = bow_amp * sin(3.141592653589793 * (double)t);
            wx = cua_motor_clamp(wx + bperpx * bow, min_wx, max_wx);
            wy = cua_motor_clamp(wy + bperpy * bow, min_wy, max_wy);
        }
        CGPoint p = CGPointMake(bounds.origin.x + wx, bounds.origin.y + wy);
        CGEventRef drag = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDragged, p, kCGMouseButtonLeft);
        if (drag) {
            cua_sl_stamp_mouse_fields(drag, pid, window_id, group, evnum++, 1, 0, 0, wx, wy);
            if (flags) CGEventSetFlags(drag, flags);
            cua_sl_post_event_to_pid(pid, drag, false);
            CFRelease(drag);
        }
        if (cua_motor_biometric()) {
            // Jittered frame gaps: a human hand never emits perfectly even samples.
            double j = (double)step_us * 0.5;
            usleep((useconds_t)((double)step_us - j * 0.5 + cua_rand01() * j));
        } else {
            usleep(step_us);
        }
    }

    if (!is_swipe) {
        // Hold briefly at the final drag point on mirrored iOS so UIScrollView sees 0 px/s
        // release velocity and stops cleanly without momentum overshoot.
        if (cua_motor_biometric()) {
            usleep((useconds_t)((is_mirror ? 75.0 : 12.0) * 1000.0 + cua_rand01() * (is_mirror ? 30.0 : 18.0) * 1000.0));
        } else {
            usleep(is_mirror ? (75 * 1000) : (8 * 1000));
        }
    }
    CGEventRef up = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, p1, kCGMouseButtonLeft);
    if (up) {
        cua_sl_stamp_mouse_fields(up, pid, window_id, group, evnum++, 1, 0, 0, wx1, wy1);
        if (flags) CGEventSetFlags(up, flags);
        cua_sl_post_event_to_pid(pid, up, false);
        CFRelease(up);
    }
    if (cua_motor_biometric()) {
        cua_motor_remember_point(window_id, p1);
    }
    return true;
}

bool cua_hal_post_drag_ex(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms, uint32_t mods) {
    return cua_hal_post_drag_internal(pid, window_id, x0, y0, x1, y1, duration_ms, mods, false);
}

bool cua_hal_post_drag(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    return cua_hal_post_drag_internal(pid, window_id, x0, y0, x1, y1, duration_ms, 0, false);
}

bool cua_hal_post_swipe(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    return cua_hal_post_drag_internal(pid, window_id, x0, y0, x1, y1, duration_ms, 0, true);
}

bool cua_hal_post_swipe_ex(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms, bool inertia) {
    return cua_hal_post_drag_internal(pid, window_id, x0, y0, x1, y1, duration_ms, 0, inertia);
}

// ── Native macOS Trackpad Gestures (Pinch / Rotate / Smart Zoom / Pan / Swipe) ──

static double cua_gesture_smoothstep(double t) {
    if (t <= 0.0) return 0.0;
    if (t >= 1.0) return 1.0;
    return t * t * (3.0 - 2.0 * t);
}

static int64_t cua_gesture_swipe_dir(double dx, double dy) {
    if (fabs(dx) < 1e-6 && fabs(dy) < 1e-6) return 0;
    if (fabs(dx) >= fabs(dy)) {
        return dx > 0.0 ? 8 /* right */ : 4 /* left */;
    }
    return dy > 0.0 ? 2 /* down */ : 1 /* up */;
}

static CGEventRef cua_build_trackpad_gesture_event(
    int kind,
    uint32_t phase,
    CGPoint pt,
    double wx,
    double wy,
    int32_t pid,
    uint32_t wid,
    double value,
    int32_t pan_cg_dx,
    int32_t pan_cg_dy,
    int64_t swipe_dir,
    int *out_err
) {
    if (out_err) *out_err = 0;

    if (kind == CUA_GESTURE_PAN) {
        CGEventRef ev = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, pan_cg_dy, pan_cg_dx);
        if (!ev) {
            if (out_err) *out_err = -1;
            return NULL;
        }
        CGEventSetFlags(ev, 0);
        CGEventSetLocation(ev, pt);
        CGEventSetIntegerValueField(ev, kCGScrollWheelEventIsContinuous, 1);
        CGEventSetIntegerValueField(ev, kCGScrollWheelEventScrollPhase, (int64_t)phase);
        cua_sl_set_window_location(ev, wx, wy);
        if (pid > 0) cua_sl_set_int_field(ev, 40, (int64_t)pid);
        if (wid != 0) {
            cua_sl_set_int_field(ev, 51, (int64_t)wid);
            cua_sl_set_int_field(ev, 91, (int64_t)wid);
            cua_sl_set_int_field(ev, 92, (int64_t)wid);
        }
        @autoreleasepool {
            NSEvent *check = [NSEvent eventWithCGEvent:ev];
            if (check == nil || check.type != NSEventTypeScrollWheel) {
                CFRelease(ev);
                if (out_err) *out_err = -2;
                return NULL;
            }
        }
        return ev;
    }

    int64_t hid_type = 0;
    NSEventType expected_type = NSEventTypeGesture;
    switch (kind) {
    case CUA_GESTURE_PINCH:
        hid_type = 8;
        expected_type = NSEventTypeMagnify;
        break;
    case CUA_GESTURE_ROTATE:
        hid_type = 5;
        expected_type = NSEventTypeRotate;
        break;
    case CUA_GESTURE_SMART_ZOOM:
        hid_type = 22;
        expected_type = NSEventTypeSmartMagnify;
        break;
    case CUA_GESTURE_SWIPE:
        hid_type = 16;
        expected_type = NSEventTypeSwipe;
        break;
    default:
        if (out_err) *out_err = -1;
        return NULL;
    }

    CGEventRef ev = CGEventCreate(NULL);
    if (!ev) {
        if (out_err) *out_err = -1;
        return NULL;
    }
    CGEventSetType(ev, (CGEventType)NSEventTypeGesture);
    CGEventSetLocation(ev, pt);
    CGEventSetFlags(ev, 0);
    cua_sl_set_int_field(ev, 110, hid_type);
    cua_sl_set_int_field(ev, 132, (int64_t)phase);
    if (kind == CUA_GESTURE_PINCH) {
        CGEventSetDoubleValueField(ev, (CGEventField)113, value);
    } else if (kind == CUA_GESTURE_ROTATE) {
        CGEventSetDoubleValueField(ev, (CGEventField)114, value);
    } else if (kind == CUA_GESTURE_SWIPE && phase == kCGGesturePhaseBegan && swipe_dir != 0) {
        cua_sl_set_int_field(ev, 115, swipe_dir);
    }

    cua_sl_set_window_location(ev, wx, wy);
    if (pid > 0) cua_sl_set_int_field(ev, 40, (int64_t)pid);
    if (wid != 0) {
        cua_sl_set_int_field(ev, 51, (int64_t)wid);
        cua_sl_set_int_field(ev, 91, (int64_t)wid);
        cua_sl_set_int_field(ev, 92, (int64_t)wid);
    }

    @autoreleasepool {
        NSEvent *check = [NSEvent eventWithCGEvent:ev];
        if (check == nil || check.type != expected_type) {
            CFRelease(ev);
            if (out_err) *out_err = -2;
            return NULL;
        }
    }
    return ev;
}

int cua_hal_validate_trackpad_gesture(int kind) {
    CGPoint pt = CGPointMake(100.0, 100.0);
    int err = 0;

    if (kind == CUA_GESTURE_SMART_ZOOM) {
        CGEventRef ev = cua_build_trackpad_gesture_event(kind, kCGGesturePhaseNone, pt, 50.0, 50.0, 0, 0, 0.0, 0, 0, 0, &err);
        if (!ev) return err != 0 ? err : -2;
        CFRelease(ev);
        return 0;
    }

    if (kind == CUA_GESTURE_PAN) {
        const uint32_t phases[4] = {
            kCGScrollPhaseBegan,
            kCGScrollPhaseChanged,
            kCGScrollPhaseEnded,
            kCGScrollPhaseCancelled,
        };
        for (int i = 0; i < 4; i++) {
            int32_t d = (phases[i] == kCGScrollPhaseChanged) ? -12 : 0;
            CGEventRef ev = cua_build_trackpad_gesture_event(kind, phases[i], pt, 50.0, 50.0, 0, 0, 0.0, d, d, 0, &err);
            if (!ev) return err != 0 ? err : -2;
            CFRelease(ev);
        }
        return 0;
    }

    if (kind == CUA_GESTURE_PINCH || kind == CUA_GESTURE_ROTATE || kind == CUA_GESTURE_SWIPE) {
        const uint32_t phases[4] = {
            kCGGesturePhaseBegan,
            kCGGesturePhaseChanged,
            kCGGesturePhaseEnded,
            kCGGesturePhaseCancelled,
        };
        for (int i = 0; i < 4; i++) {
            if (kind == CUA_GESTURE_SWIPE && phases[i] == kCGGesturePhaseChanged) continue;
            double v = (phases[i] == kCGGesturePhaseChanged) ? 0.05 : 0.0;
            int64_t dir = (kind == CUA_GESTURE_SWIPE && phases[i] == kCGGesturePhaseBegan) ? 8 : 0;
            CGEventRef ev = cua_build_trackpad_gesture_event(kind, phases[i], pt, 50.0, 50.0, 0, 0, v, 0, 0, dir, &err);
            if (!ev) return err != 0 ? err : -2;
            CFRelease(ev);
        }
        return 0;
    }

    return -1;
}

int cua_hal_post_trackpad_gesture(
    uint32_t wid,
    int pid,
    int kind,
    double x,
    double y,
    double value,
    double dx,
    double dy,
    int steps,
    int duration_ms
) {
    if (pid <= 0 || cua_hal_is_security_prompt_pid((int32_t)pid)) return -1;
    if (kind < CUA_GESTURE_PINCH || kind > CUA_GESTURE_SWIPE) return -1;

    CGRect bounds = CGRectZero;
    if (!cua_window_bounds(wid, &bounds)) return -1;

    double nx = isnan(x) ? 0.5 : fmin(1.0, fmax(0.0, x));
    double ny = isnan(y) ? 0.5 : fmin(1.0, fmax(0.0, y));
    double wx = bounds.size.width * nx;
    double wy = bounds.size.height * ny;
    CGPoint pt = CGPointMake(bounds.origin.x + wx, bounds.origin.y + wy);

    if (steps <= 0) steps = 12;
    if (steps > 60) steps = 60;
    if (duration_ms <= 0) duration_ms = 220;
    if (duration_ms < 16) duration_ms = 16;
    if (duration_ms > 5000) duration_ms = 5000;

    int64_t swipe_dir = 0;
    if (kind == CUA_GESTURE_SWIPE) {
        swipe_dir = cua_gesture_swipe_dir(dx, dy);
        if (swipe_dir == 0) return -1;
    }

    // Prime pointer position over the target window in the background (0 focus steal).
    CGEventRef mv = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
    if (mv) {
        cua_sl_stamp_mouse_fields(mv, (int32_t)pid, wid, 0, 2, 0, 0, 0, wx, wy);
        cua_sl_post_event_to_pid((int32_t)pid, mv, false);
        CFRelease(mv);
    }

    int err = 0;
    if (kind == CUA_GESTURE_SMART_ZOOM) {
        CGEventRef ev = cua_build_trackpad_gesture_event(kind, kCGGesturePhaseNone, pt, wx, wy, (int32_t)pid, wid, 0.0, 0, 0, 0, &err);
        if (!ev) return err != 0 ? err : -2;
        cua_sl_post_event_to_pid((int32_t)pid, ev, false);
        CFRelease(ev);
        return 0;
    }

    const uint32_t ph_began     = (kind == CUA_GESTURE_PAN) ? (uint32_t)kCGScrollPhaseBegan     : (uint32_t)kCGGesturePhaseBegan;
    const uint32_t ph_changed   = (kind == CUA_GESTURE_PAN) ? (uint32_t)kCGScrollPhaseChanged   : (uint32_t)kCGGesturePhaseChanged;
    const uint32_t ph_ended     = (kind == CUA_GESTURE_PAN) ? (uint32_t)kCGScrollPhaseEnded     : (uint32_t)kCGGesturePhaseEnded;
    const uint32_t ph_cancelled = (kind == CUA_GESTURE_PAN) ? (uint32_t)kCGScrollPhaseCancelled : (uint32_t)kCGGesturePhaseCancelled;

    CGEventRef ev_began = cua_build_trackpad_gesture_event(kind, ph_began, pt, wx, wy, (int32_t)pid, wid, 0.0, 0, 0, swipe_dir, &err);
    if (!ev_began) return err != 0 ? err : -2;
    cua_sl_post_event_to_pid((int32_t)pid, ev_began, false);
    CFRelease(ev_began);

    bool active = true;
    int rc = 0;

    if (kind == CUA_GESTURE_SWIPE) {
        usleep((useconds_t)(fmin((double)duration_ms, 80.0) * 1000.0));
    } else {
        double total_cg_dx = -dx;
        double total_cg_dy = -dy;
        int32_t prev_px = 0;
        int32_t prev_py = 0;
        double prev_s = 0.0;
        for (int i = 1; i <= steps; i++) {
            double t = (double)i / (double)steps;
            double cur_s = cua_gesture_smoothstep(t);
            double weight = cur_s - prev_s;
            prev_s = cur_s;

            int t0_ms = (i - 1) * duration_ms / steps;
            int t1_ms = i * duration_ms / steps;
            int dt_ms = t1_ms - t0_ms;
            if (dt_ms > 0) usleep((useconds_t)(dt_ms * 1000));

            double step_val = value * weight;
            int32_t step_px = 0;
            int32_t step_py = 0;
            if (kind == CUA_GESTURE_PAN) {
                int32_t cur_px = (int32_t)lround(total_cg_dx * cur_s);
                int32_t cur_py = (int32_t)lround(total_cg_dy * cur_s);
                step_px = cur_px - prev_px;
                step_py = cur_py - prev_py;
                prev_px = cur_px;
                prev_py = cur_py;
            }

            CGEventRef ev_ch = cua_build_trackpad_gesture_event(kind, ph_changed, pt, wx, wy, (int32_t)pid, wid, step_val, step_px, step_py, 0, &err);
            if (!ev_ch) {
                rc = err != 0 ? err : -2;
                break;
            }
            cua_sl_post_event_to_pid((int32_t)pid, ev_ch, false);
            CFRelease(ev_ch);
        }
    }

    if (rc != 0 && active) {
        int cancel_err = 0;
        CGEventRef ev_cancel = cua_build_trackpad_gesture_event(kind, ph_cancelled, pt, wx, wy, (int32_t)pid, wid, 0.0, 0, 0, 0, &cancel_err);
        if (ev_cancel) {
            cua_sl_post_event_to_pid((int32_t)pid, ev_cancel, false);
            CFRelease(ev_cancel);
        }
        return rc;
    }

    CGEventRef ev_end = cua_build_trackpad_gesture_event(kind, ph_ended, pt, wx, wy, (int32_t)pid, wid, 0.0, 0, 0, 0, &err);
    if (!ev_end) {
        int cancel_err = 0;
        CGEventRef ev_cancel = cua_build_trackpad_gesture_event(kind, ph_cancelled, pt, wx, wy, (int32_t)pid, wid, 0.0, 0, 0, 0, &cancel_err);
        if (ev_cancel) {
            cua_sl_post_event_to_pid((int32_t)pid, ev_cancel, false);
            CFRelease(ev_cancel);
        }
        return err != 0 ? err : -2;
    }
    cua_sl_post_event_to_pid((int32_t)pid, ev_end, false);
    CFRelease(ev_end);
    return 0;
}

int32_t cua_hal_parent_pid(int32_t pid) {
    if (pid <= 1) return 0;
    struct proc_bsdinfo bsd;
    memset(&bsd, 0, sizeof(bsd));
    int n = proc_pidinfo((int)pid, PROC_PIDTBSDINFO, 0, &bsd, (int)sizeof(bsd));
    if (n <= 0) return 0;
    return (int32_t)bsd.pbi_ppid;
}

int32_t cua_hal_clipboard_read(uint8_t **out_text, uint8_t **out_html, int32_t *out_html_len) {
    if (out_text) *out_text = NULL;
    if (out_html) *out_html = NULL;
    if (out_html_len) *out_html_len = 0;
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) return 0;
        const size_t kMaxBytes = 4 * 1024 * 1024;
        int32_t text_len = 0;
        NSString *str = [pb stringForType:NSPasteboardTypeString];
        if (str && out_text) {
            NSData *d = [str dataUsingEncoding:NSUTF8StringEncoding];
            if (d && d.length > 0 && d.length <= kMaxBytes) {
                uint8_t *buf = (uint8_t *)malloc(d.length);
                if (buf) {
                    memcpy(buf, d.bytes, d.length);
                    *out_text = buf;
                    text_len = (int32_t)d.length;
                }
            }
        }
        if (out_html && out_html_len) {
            NSString *html = [pb stringForType:NSPasteboardTypeHTML];
            if (html) {
                NSData *d = [html dataUsingEncoding:NSUTF8StringEncoding];
                if (d && d.length > 0 && d.length <= kMaxBytes) {
                    uint8_t *buf = (uint8_t *)malloc(d.length);
                    if (buf) {
                        memcpy(buf, d.bytes, d.length);
                        *out_html = buf;
                        *out_html_len = (int32_t)d.length;
                    }
                }
            }
        }
        return text_len;
    }
}

bool cua_hal_clipboard_write(const char *utf8_text) {
    if (!utf8_text) return false;
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) return false;
        NSString *s = [NSString stringWithUTF8String:utf8_text];
        if (!s) return false;
        [pb clearContents];
        return [pb setString:s forType:NSPasteboardTypeString];
    }
}

static int cua_clipboard_lock_acquire(void) {
    int fd = open("/tmp/diri-cua-clipboard.lock", O_CREAT | O_RDWR, 0600);
    if (fd >= 0) (void)flock(fd, LOCK_EX);
    return fd;
}

static void cua_clipboard_lock_release(int fd) {
    if (fd >= 0) {
        (void)flock(fd, LOCK_UN);
        close(fd);
    }
}

bool cua_hal_paste_files(
    int32_t pid,
    uint32_t window_id,
    const char *const *paths,
    int32_t count,
    bool physical_keycode_only
) {
    if (pid <= 0 || !paths || count <= 0 || cua_hal_is_security_prompt_pid(pid)) return false;
    int lock_fd = cua_clipboard_lock_acquire();
    @autoreleasepool {
        NSMutableArray<NSPasteboardItem *> *pb_items = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
        for (int32_t i = 0; i < count; i++) {
            if (!paths[i] || !paths[i][0]) continue;
            NSString *ps = [[NSString stringWithUTF8String:paths[i]] stringByExpandingTildeInPath];
            if (!ps || ![[NSFileManager defaultManager] fileExistsAtPath:ps]) continue;
            NSURL *u = [NSURL fileURLWithPath:ps];
            if (!u) continue;
            NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
            [item setString:u.absoluteString forType:NSPasteboardTypeFileURL];
            NSString *ext = ps.pathExtension.lowercaseString;
            if ([ext isEqualToString:@"png"]) {
                NSData *d = [NSData dataWithContentsOfURL:u];
                if (d && d.length <= 16 * 1024 * 1024) [item setData:d forType:NSPasteboardTypePNG];
            } else if ([ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"] || [ext isEqualToString:@"gif"] || [ext isEqualToString:@"tiff"] || [ext isEqualToString:@"tif"]) {
                NSImage *img = [[NSImage alloc] initWithContentsOfURL:u];
                NSData *tiff = img ? [img TIFFRepresentation] : nil;
                if (tiff && tiff.length <= 16 * 1024 * 1024) [item setData:tiff forType:NSPasteboardTypeTIFF];
            }
            [pb_items addObject:item];
        }
        if (pb_items.count == 0) { cua_clipboard_lock_release(lock_fd); return false; }

        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) { cua_clipboard_lock_release(lock_fd); return false; }

        // Snapshot the user's current pasteboard items so pasting attachments never clobbers their clipboard.
        NSMutableArray<NSDictionary<NSPasteboardType, NSData *> *> *saved = [NSMutableArray array];
        for (NSPasteboardItem *item in pb.pasteboardItems) {
            NSMutableDictionary<NSPasteboardType, NSData *> *dict = [NSMutableDictionary dictionary];
            for (NSPasteboardType t in item.types) {
                NSData *d = [item dataForType:t];
                if (d && d.length <= 16 * 1024 * 1024) dict[t] = d;
            }
            if (dict.count > 0) [saved addObject:dict];
        }

        [pb clearContents];
        BOOL wrote = [pb writeObjects:pb_items];
        if (!wrote) { cua_clipboard_lock_release(lock_fd); return false; }

        // Prefer AXMenuBar "Edit > Paste" (reliably dispatches paste: to background WebKit/AppKit
        // first responders like Apple Mail with zero focus steal); fall back to Cmd+V if absent.
        char menu_err[64] = {0};
        int32_t mrc = cua_hal_ax_invoke_menu(pid, "Edit > Paste", menu_err, sizeof(menu_err));
        bool ok = (mrc == CUA_ACT_OK_VERIFIED || mrc == CUA_ACT_OK_UNVERIFIED);
        if (!ok) {
            ok = cua_hal_post_key_named(pid, window_id, "v", 8, physical_keycode_only, NULL, 0);
        }
        // Let the target app ingest the pasteboard (Mail/Notes read asynchronously) before restoring.
        usleep(260 * 1000);

        if (saved.count > 0) {
            [pb clearContents];
            NSMutableArray<NSPasteboardItem *> *restored = [NSMutableArray arrayWithCapacity:saved.count];
            for (NSDictionary<NSPasteboardType, NSData *> *dict in saved) {
                NSPasteboardItem *it = [[NSPasteboardItem alloc] init];
                for (NSPasteboardType t in dict) {
                    [it setData:dict[t] forType:t];
                }
                [restored addObject:it];
            }
            [pb writeObjects:restored];
        }
        cua_clipboard_lock_release(lock_fd);
        return ok;
    }
}

bool cua_hal_paste_text(
    int32_t pid,
    uint32_t window_id,
    const char *utf8_text,
    bool physical_keycode_only
) {
    if (pid <= 0 || !utf8_text || !utf8_text[0] || cua_hal_is_security_prompt_pid(pid) || cua_hal_pid_protects_typing(pid)) return false;
    // Device Hub / iPhone Mirroring does not synchronously pull macOS NSPasteboard on Cmd+V;
    // returning false lets the caller fall back cleanly to lossless physical keycode typing.
    if (physical_keycode_only && cua_pid_is_iphone_mirror(pid)) return false;
    int lock_fd = cua_clipboard_lock_acquire();
    @autoreleasepool {
        NSString *s = [NSString stringWithUTF8String:utf8_text];
        if (!s) { cua_clipboard_lock_release(lock_fd); return false; }
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) { cua_clipboard_lock_release(lock_fd); return false; }

        NSMutableArray<NSDictionary<NSPasteboardType, NSData *> *> *saved = [NSMutableArray array];
        for (NSPasteboardItem *item in pb.pasteboardItems) {
            NSMutableDictionary<NSPasteboardType, NSData *> *dict = [NSMutableDictionary dictionary];
            for (NSPasteboardType t in item.types) {
                NSData *d = [item dataForType:t];
                if (d && d.length <= 16 * 1024 * 1024) dict[t] = d;
            }
            if (dict.count > 0) [saved addObject:dict];
        }

        [pb clearContents];
        BOOL wrote = [pb setString:s forType:NSPasteboardTypeString];
        if (!wrote) { cua_clipboard_lock_release(lock_fd); return false; }

        char menu_err[64] = {0};
        int32_t mrc = cua_hal_ax_invoke_menu(pid, "Edit > Paste", menu_err, sizeof(menu_err));
        bool ok = (mrc == CUA_ACT_OK_VERIFIED || mrc == CUA_ACT_OK_UNVERIFIED);
        if (!ok) {
            ok = cua_hal_post_key_named(pid, window_id, "v", 8, physical_keycode_only, NULL, 0);
        }
        usleep(120 * 1000);

        if (saved.count > 0) {
            [pb clearContents];
            NSMutableArray<NSPasteboardItem *> *restored = [NSMutableArray arrayWithCapacity:saved.count];
            for (NSDictionary<NSPasteboardType, NSData *> *dict in saved) {
                NSPasteboardItem *it = [[NSPasteboardItem alloc] init];
                for (NSPasteboardType t in dict) {
                    [it setData:dict[t] forType:t];
                }
                [restored addObject:it];
            }
            [pb writeObjects:restored];
        }
        cua_clipboard_lock_release(lock_fd);
        return ok;
    }
}

int32_t cua_hal_extract_pdf_text(const char *path_or_url, uint8_t **out_text, int32_t max_chars) {
    if (out_text) *out_text = NULL;
    if (!path_or_url || !path_or_url[0] || !out_text) return 0;
    @autoreleasepool {
        static dispatch_once_t once;
        static Class pdfDocCls = Nil;
        dispatch_once(&once, ^{
            dlopen("/System/Library/Frameworks/PDFKit.framework/PDFKit", RTLD_LAZY);
            pdfDocCls = NSClassFromString(@"PDFDocument");
        });
        if (!pdfDocCls) return 0;

        NSString *src = [NSString stringWithUTF8String:path_or_url];
        if (!src) return 0;
        NSURL *url = nil;
        if ([src hasPrefix:@"http://"] || [src hasPrefix:@"https://"] || [src hasPrefix:@"file://"]) {
            url = [NSURL URLWithString:src];
        } else {
            url = [NSURL fileURLWithPath:[src stringByExpandingTildeInPath]];
        }
        if (!url) return 0;

        NSData *pdfData = nil;
        if (url.isFileURL) {
            pdfData = [NSData dataWithContentsOfURL:url];
        } else {
            NSURLRequest *req = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:8.0];
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block NSData *fetched = nil;
            NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *resp, NSError *err) {
                (void)resp;
                if (!err && d && d.length > 0 && d.length <= 32 * 1024 * 1024) fetched = d;
                dispatch_semaphore_signal(sem);
            }];
            [task resume];
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)));
            pdfData = fetched;
        }
        if (!pdfData || pdfData.length < 8) return 0;

        // Dynamically invoke -[PDFDocument initWithData:], pageCount, pageAtIndex:, string
        SEL initSel = NSSelectorFromString(@"initWithData:");
        id alloced = [pdfDocCls alloc];
        id (*initFn)(id, SEL, NSData *) = (id (*)(id, SEL, NSData *))[alloced methodForSelector:initSel];
        id doc = initFn ? initFn(alloced, initSel, pdfData) : nil;
        if (!doc) return 0;

        NSUInteger (*pageCountFn)(id, SEL) = (NSUInteger (*)(id, SEL))[doc methodForSelector:NSSelectorFromString(@"pageCount")];
        id (*pageAtFn)(id, SEL, NSUInteger) = (id (*)(id, SEL, NSUInteger))[doc methodForSelector:NSSelectorFromString(@"pageAtIndex:")];
        if (!pageCountFn || !pageAtFn) return 0;

        NSUInteger nPages = pageCountFn(doc, NSSelectorFromString(@"pageCount"));
        if (nPages == 0) return 0;
        NSUInteger cap = (max_chars > 0) ? (NSUInteger)max_chars : 32000;
        NSMutableString *buf = [NSMutableString stringWithCapacity:MIN(cap, (NSUInteger)65536)];
        for (NSUInteger i = 0; i < nPages; i++) {
            id page = pageAtFn(doc, NSSelectorFromString(@"pageAtIndex:"), i);
            if (!page) continue;
            NSString *(*strFn)(id, SEL) = (NSString *(*)(id, SEL))[page methodForSelector:NSSelectorFromString(@"string")];
            NSString *ptxt = strFn ? strFn(page, NSSelectorFromString(@"string")) : nil;
            if (ptxt.length > 0) {
                [buf appendFormat:@"--- Page %lu/%lu ---\n%@\n", (unsigned long)(i + 1), (unsigned long)nPages, ptxt];
                if (buf.length >= cap) break;
            }
        }
        if (buf.length == 0) return 0;
        NSString *outStr = (buf.length > cap) ? [buf substringToIndex:cap] : buf;
        NSData *utf8 = [outStr dataUsingEncoding:NSUTF8StringEncoding];
        if (!utf8 || utf8.length == 0) return 0;
        uint8_t *raw = (uint8_t *)malloc(utf8.length);
        if (!raw) return 0;
        memcpy(raw, utf8.bytes, utf8.length);
        *out_text = raw;
        return (int32_t)utf8.length;
    }
}

// ── Active Human Context (<5ms, zero focus steal) ────────────────────────────
// Reads frontmost app/window, active AXSelectedText (highlighted by the person),
// focused element role/caret, and top 3 MRU open windows in front-to-back order.
bool cua_hal_read_active_context(CuaActiveContext *out) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    out->caret_location = -1;

    @autoreleasepool {
        int32_t fpid = cua_hal_frontmost_pid();
        out->frontmost_pid = fpid;
        if (fpid > 0) {
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:fpid];
            if (app) {
                if (app.localizedName.length > 0) {
                    copy_cstr(out->frontmost_app, (int32_t)sizeof(out->frontmost_app), app.localizedName);
                }
                if (app.bundleIdentifier.length > 0) {
                    copy_cstr(out->frontmost_bundle_id, (int32_t)sizeof(out->frontmost_bundle_id), app.bundleIdentifier);
                }
            }
        }

        // Read top 3 MRU normal-layer open windows in CGWindowList front-to-back z-order.
        CuaWindowInfo wins[32];
        int32_t n_wins = cua_hal_list_windows(wins, 32);
        for (int32_t i = 0; i < n_wins; i++) {
            const CuaWindowInfo *w = &wins[i];
            if (w->layer != 0 || w->w < 100.0f || w->h < 100.0f) continue;
            if (out->frontmost_window_id == 0 && (fpid <= 0 || w->pid == fpid)) {
                out->frontmost_window_id = w->window_id;
                if (out->frontmost_pid <= 0) out->frontmost_pid = w->pid;
                if (out->frontmost_app[0] == '\0' && w->app_name[0] != '\0') {
                    copy_lit(out->frontmost_app, (int32_t)sizeof(out->frontmost_app), w->app_name);
                }
                if (out->frontmost_bundle_id[0] == '\0' && w->bundle_id[0] != '\0') {
                    copy_lit(out->frontmost_bundle_id, (int32_t)sizeof(out->frontmost_bundle_id), w->bundle_id);
                }
                if (w->title[0] != '\0') {
                    copy_lit(out->frontmost_title, (int32_t)sizeof(out->frontmost_title), w->title);
                }
            }
            if (out->mru_count < 3) {
                bool dup = false;
                for (int32_t j = 0; j < out->mru_count; j++) {
                    if (out->mru_windows[j].window_id == w->window_id) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) {
                    CuaMruWindow *dst = &out->mru_windows[out->mru_count++];
                    dst->window_id = w->window_id;
                    dst->pid = w->pid;
                    copy_lit(dst->app_name, (int32_t)sizeof(dst->app_name), w->app_name);
                    copy_lit(dst->title, (int32_t)sizeof(dst->title), w->title);
                    copy_lit(dst->bundle_id, (int32_t)sizeof(dst->bundle_id), w->bundle_id);
                }
            }
            if (out->frontmost_window_id != 0 && out->mru_count >= 3) break;
        }

        // Read active AXFocusedUIElement -> role, label, AXSelectedText, AXSelectedTextRange.
        // Skip security prompts and keep AX messaging timeout tight (80ms) for <5ms typical latency.
        if (out->frontmost_pid > 0 && !cua_hal_is_security_prompt_pid(out->frontmost_pid)) {
            AXUIElementRef app_el = AXUIElementCreateApplication(out->frontmost_pid);
            if (app_el) {
                AXUIElementSetMessagingTimeout(app_el, 0.08f);
                CFTypeRef focused_ref = NULL;
                if (AXUIElementCopyAttributeValue(app_el, kAXFocusedUIElementAttribute, &focused_ref) == kAXErrorSuccess && focused_ref) {
                    if (CFGetTypeID(focused_ref) == AXUIElementGetTypeID()) {
                        AXUIElementRef fel = (AXUIElementRef)focused_ref;
                        AXUIElementSetMessagingTimeout(fel, 0.08f);

                        NSString *role = ax_copy_string_single(fel, kAXRoleAttribute);
                        if (role.length > 0) {
                            copy_cstr(out->focused_role, (int32_t)sizeof(out->focused_role), role);
                        }
                        NSString *lbl = ax_copy_string_single(fel, kAXTitleAttribute);
                        if (lbl.length == 0) lbl = ax_copy_string_single(fel, kAXDescriptionAttribute);
                        if (lbl.length == 0) lbl = ax_copy_string_single(fel, kAXPlaceholderValueAttribute);
                        if (lbl.length > 0) {
                            copy_cstr(out->focused_label, (int32_t)sizeof(out->focused_label), lbl);
                        }
                        // Never expose selected text from password/secure fields.
                        bool is_secure = (role && [role isEqualToString:@"AXSecureTextField"]);
                        if (!is_secure) {
                            NSString *sel = ax_copy_string_single(fel, kAXSelectedTextAttribute);
                            if (sel.length > 0) {
                                copy_cstr(out->selected_text, (int32_t)sizeof(out->selected_text), sel);
                            }
                        }
                        CFTypeRef range_ref = NULL;
                        if (AXUIElementCopyAttributeValue(fel, kAXSelectedTextRangeAttribute, &range_ref) == kAXErrorSuccess && range_ref) {
                            if (CFGetTypeID(range_ref) == AXValueGetTypeID() && AXValueGetType((AXValueRef)range_ref) == kAXValueTypeCFRange) {
                                CFRange cr = CFRangeMake(0, 0);
                                if (AXValueGetValue((AXValueRef)range_ref, kAXValueTypeCFRange, &cr)) {
                                    out->caret_location = (int32_t)cr.location;
                                    out->caret_length = (int32_t)cr.length;
                                }
                            }
                            CFRelease(range_ref);
                        }
                    }
                    CFRelease(focused_ref);
                }
                CFRelease(app_el);
            }
        }

        out->ok = (out->frontmost_pid > 0 || out->mru_count > 0);
        return out->ok;
    }
}

// ── Per-Process Audio Muting (macOS 14.2+ CoreAudio Process Tap CATapMuted) ──
// Mutes a single PID at coreaudiod's mixer without affecting any other app or
// system volume, using a private CATapMuted process tap attached to a lightweight
// tap-only private aggregate device with a silent no-op IOProc (~0.0% CPU, 0 wakeups
// while the target process is silent).

#define CUA_MAX_MUTED_PIDS 32

typedef struct {
    bool                active;
    bool                attached;
    int32_t             pid;
    AudioObjectID       proc_obj;
    AudioObjectID       tap_id;
    AudioObjectID       agg_id;
    AudioDeviceIOProcID io_proc_id;
} CuaAudioMuteSlot;

static pthread_mutex_t  g_cua_audio_mute_mu = PTHREAD_MUTEX_INITIALIZER;
static CuaAudioMuteSlot g_cua_audio_mute_slots[CUA_MAX_MUTED_PIDS];
static dispatch_queue_t g_cua_audio_mute_io_q = nil;
static dispatch_queue_t g_cua_audio_mute_watch_q = nil;
static AudioObjectPropertyListenerBlock g_cua_audio_mute_listener = nil;
static bool             g_cua_audio_mute_listener_on = false;

static bool cua_audio_pid_alive(int32_t pid) {
    if (pid <= 0) return false;
    return kill((pid_t)pid, 0) == 0 || errno == EPERM;
}

static AudioObjectID cua_audio_find_proc_obj_for_pid(int32_t pid) {
    if (pid <= 0) return kAudioObjectUnknown;
    if (@available(macOS 14.2, *)) {
        pid_t p = (pid_t)pid;
        AudioObjectID procObj = kAudioObjectUnknown;
        UInt32 outSize = (UInt32)sizeof(procObj);
        AudioObjectPropertyAddress taddr = {
            kAudioHardwarePropertyTranslatePIDToProcessObject,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &taddr, (UInt32)sizeof(p), &p, &outSize, &procObj) == noErr &&
            procObj != kAudioObjectUnknown) {
            return procObj;
        }
        // Fallback scan over the process object list.
        AudioObjectPropertyAddress laddr = {
            kAudioHardwarePropertyProcessObjectList,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        UInt32 listSize = 0;
        if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &laddr, 0, NULL, &listSize) != noErr || listSize == 0) {
            return kAudioObjectUnknown;
        }
        UInt32 count = listSize / (UInt32)sizeof(AudioObjectID);
        AudioObjectID *objs = (AudioObjectID *)calloc(count, sizeof(AudioObjectID));
        if (!objs) return kAudioObjectUnknown;
        if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &laddr, 0, NULL, &listSize, objs) == noErr) {
            count = listSize / (UInt32)sizeof(AudioObjectID);
            AudioObjectPropertyAddress paddr = {
                kAudioProcessPropertyPID,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            for (UInt32 i = 0; i < count; i++) {
                pid_t opid = 0;
                UInt32 psz = (UInt32)sizeof(opid);
                if (AudioObjectGetPropertyData(objs[i], &paddr, 0, NULL, &psz, &opid) == noErr && opid == p) {
                    procObj = objs[i];
                    break;
                }
            }
        }
        free(objs);
        return procObj;
    }
    return kAudioObjectUnknown;
}

static void cua_audio_teardown_hal_locked(CuaAudioMuteSlot *slot) {
    if (!slot) return;
    if (@available(macOS 14.2, *)) {
        if (slot->io_proc_id != NULL && slot->agg_id != kAudioObjectUnknown) {
            AudioDeviceStop(slot->agg_id, slot->io_proc_id);
            AudioDeviceDestroyIOProcID(slot->agg_id, slot->io_proc_id);
        }
        if (slot->agg_id != kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(slot->agg_id);
        }
        if (slot->tap_id != kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(slot->tap_id);
        }
    }
    slot->attached = false;
    slot->proc_obj = kAudioObjectUnknown;
    slot->tap_id = kAudioObjectUnknown;
    slot->agg_id = kAudioObjectUnknown;
    slot->io_proc_id = NULL;
}

static bool cua_audio_attach_slot_locked(CuaAudioMuteSlot *slot, AudioObjectID procObj, char *err_buf, int32_t err_cap) {
    if (!slot || procObj == kAudioObjectUnknown) return false;
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            static dispatch_once_t qOnce;
            dispatch_once(&qOnce, ^{
                g_cua_audio_mute_io_q = dispatch_queue_create("com.diri.cua.audio_mute_io", DISPATCH_QUEUE_SERIAL);
            });

            CATapDescription *desc = [[CATapDescription alloc] initStereoMixdownOfProcesses:@[@(procObj)]];
            NSUUID *tapUUID = [NSUUID UUID];
            desc.UUID = tapUUID;
            desc.name = @"DiriCuaAudioMute";
            desc.muteBehavior = CATapMuted;
            desc.privateTap = YES;

            AudioObjectID tapID = kAudioObjectUnknown;
            OSStatus err = AudioHardwareCreateProcessTap(desc, &tapID);
            if (err != noErr || tapID == kAudioObjectUnknown) {
                if (err_buf && err_cap > 0) {
                    if (err == kAudioHardwareNotReadyError || err == kAudioHardwareIllegalOperationError || err == -66748) {
                        snprintf(err_buf, (size_t)err_cap,
                                 "macOS denied system audio access (OSStatus %d); allow Screen & System Audio Recording in System Settings",
                                 (int)err);
                    } else {
                        snprintf(err_buf, (size_t)err_cap, "AudioHardwareCreateProcessTap failed (OSStatus %d)", (int)err);
                    }
                }
                return false;
            }

            NSString *aggUID = [NSString stringWithFormat:@"com.diri.cua.mute.%d.%@", (int)slot->pid, [NSUUID UUID].UUIDString];
            NSDictionary *aggDesc = @{
                @kAudioAggregateDeviceNameKey: @"DiriCuaMuteAgg",
                @kAudioAggregateDeviceUIDKey: aggUID,
                @kAudioAggregateDeviceIsPrivateKey: @YES,
                @kAudioAggregateDeviceIsStackedKey: @NO,
                @kAudioAggregateDeviceTapAutoStartKey: @YES,
                @kAudioAggregateDeviceTapListKey: @[
                    @{
                        @kAudioSubTapDriftCompensationKey: @NO,
                        @kAudioSubTapUIDKey: tapUUID.UUIDString,
                    }
                ],
            };

            AudioObjectID aggID = kAudioObjectUnknown;
            err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggDesc, &aggID);
            if (err != noErr || aggID == kAudioObjectUnknown) {
                AudioHardwareDestroyProcessTap(tapID);
                if (err_buf && err_cap > 0) {
                    snprintf(err_buf, (size_t)err_cap, "AudioHardwareCreateAggregateDevice failed (OSStatus %d)", (int)err);
                }
                return false;
            }

            AudioDeviceIOProcID ioProcID = NULL;
            err = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggID, g_cua_audio_mute_io_q,
                ^(const AudioTimeStamp *inNow, const AudioBufferList *inInputData, const AudioTimeStamp *inInputTime,
                  AudioBufferList *outOutputData, const AudioTimeStamp *inOutputTime) {
                    (void)inNow; (void)inInputData; (void)inInputTime; (void)outOutputData; (void)inOutputTime;
                });
            if (err != noErr || ioProcID == NULL) {
                AudioHardwareDestroyAggregateDevice(aggID);
                AudioHardwareDestroyProcessTap(tapID);
                if (err_buf && err_cap > 0) {
                    snprintf(err_buf, (size_t)err_cap, "AudioDeviceCreateIOProcIDWithBlock failed (OSStatus %d)", (int)err);
                }
                return false;
            }

            err = AudioDeviceStart(aggID, ioProcID);
            if (err != noErr) {
                AudioDeviceDestroyIOProcID(aggID, ioProcID);
                AudioHardwareDestroyAggregateDevice(aggID);
                AudioHardwareDestroyProcessTap(tapID);
                if (err_buf && err_cap > 0) {
                    snprintf(err_buf, (size_t)err_cap, "AudioDeviceStart failed (OSStatus %d)", (int)err);
                }
                return false;
            }

            slot->attached = true;
            slot->proc_obj = procObj;
            slot->tap_id = tapID;
            slot->agg_id = aggID;
            slot->io_proc_id = ioProcID;
            return true;
        }
    }
    return false;
}

static void cua_audio_update_listener_locked(void);

static void cua_audio_prune_and_refresh_locked(void) {
    for (int i = 0; i < CUA_MAX_MUTED_PIDS; i++) {
        CuaAudioMuteSlot *s = &g_cua_audio_mute_slots[i];
        if (!s->active) continue;
        if (!cua_audio_pid_alive(s->pid)) {
            cua_audio_teardown_hal_locked(s);
            s->active = false;
            s->pid = 0;
            continue;
        }
        AudioObjectID curObj = cua_audio_find_proc_obj_for_pid(s->pid);
        if (curObj == kAudioObjectUnknown) {
            if (s->attached) cua_audio_teardown_hal_locked(s);
        } else if (!s->attached || s->proc_obj != curObj) {
            if (s->attached) cua_audio_teardown_hal_locked(s);
            cua_audio_attach_slot_locked(s, curObj, NULL, 0);
        }
    }
    cua_audio_update_listener_locked();
}

static void cua_audio_mute_cleanup_all(void) {
    pthread_mutex_lock(&g_cua_audio_mute_mu);
    for (int i = 0; i < CUA_MAX_MUTED_PIDS; i++) {
        if (g_cua_audio_mute_slots[i].active) {
            cua_audio_teardown_hal_locked(&g_cua_audio_mute_slots[i]);
            g_cua_audio_mute_slots[i].active = false;
            g_cua_audio_mute_slots[i].pid = 0;
        }
    }
    cua_audio_update_listener_locked();
    pthread_mutex_unlock(&g_cua_audio_mute_mu);
}

static void cua_audio_update_listener_locked(void) {
    if (@available(macOS 14.2, *)) {
        bool any = false;
        for (int i = 0; i < CUA_MAX_MUTED_PIDS; i++) {
            if (g_cua_audio_mute_slots[i].active) { any = true; break; }
        }
        AudioObjectPropertyAddress addr = {
            kAudioHardwarePropertyProcessObjectList,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (any && !g_cua_audio_mute_listener_on) {
            if (!g_cua_audio_mute_watch_q) {
                g_cua_audio_mute_watch_q = dispatch_queue_create("com.diri.cua.audio_mute_watch", DISPATCH_QUEUE_SERIAL);
            }
            if (!g_cua_audio_mute_listener) {
                g_cua_audio_mute_listener = ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
                    (void)inNumberAddresses; (void)inAddresses;
                    dispatch_async(g_cua_audio_mute_watch_q, ^{
                        pthread_mutex_lock(&g_cua_audio_mute_mu);
                        cua_audio_prune_and_refresh_locked();
                        pthread_mutex_unlock(&g_cua_audio_mute_mu);
                    });
                };
            }
            if (AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &addr, g_cua_audio_mute_watch_q, g_cua_audio_mute_listener) == noErr) {
                g_cua_audio_mute_listener_on = true;
            }
        } else if (!any && g_cua_audio_mute_listener_on && g_cua_audio_mute_listener) {
            AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &addr, g_cua_audio_mute_watch_q, g_cua_audio_mute_listener);
            g_cua_audio_mute_listener_on = false;
        }
    }
}

bool cua_hal_set_pid_audio_muted(int32_t pid, bool muted, char *err_buf, int32_t err_cap) {
    if (err_buf && err_cap > 0) err_buf[0] = '\0';
    if (pid <= 0) {
        copy_lit(err_buf, err_cap, "invalid process id");
        return false;
    }

    static dispatch_once_t exitOnce;
    dispatch_once(&exitOnce, ^{
        atexit(cua_audio_mute_cleanup_all);
    });

    pthread_mutex_lock(&g_cua_audio_mute_mu);

    // Reap dead slots automatically so exited PIDs never leak CoreAudio objects.
    for (int i = 0; i < CUA_MAX_MUTED_PIDS; i++) {
        if (g_cua_audio_mute_slots[i].active && !cua_audio_pid_alive(g_cua_audio_mute_slots[i].pid)) {
            cua_audio_teardown_hal_locked(&g_cua_audio_mute_slots[i]);
            g_cua_audio_mute_slots[i].active = false;
            g_cua_audio_mute_slots[i].pid = 0;
        }
    }

    int existing = -1;
    int free_idx = -1;
    for (int i = 0; i < CUA_MAX_MUTED_PIDS; i++) {
        if (g_cua_audio_mute_slots[i].active) {
            if (g_cua_audio_mute_slots[i].pid == pid) existing = i;
        } else if (free_idx < 0) {
            free_idx = i;
        }
    }

    if (!muted) {
        if (existing >= 0) {
            cua_audio_teardown_hal_locked(&g_cua_audio_mute_slots[existing]);
            g_cua_audio_mute_slots[existing].active = false;
            g_cua_audio_mute_slots[existing].pid = 0;
        }
        cua_audio_update_listener_locked();
        pthread_mutex_unlock(&g_cua_audio_mute_mu);
        return true;
    }

    if (!cua_audio_pid_alive(pid)) {
        cua_audio_update_listener_locked();
        pthread_mutex_unlock(&g_cua_audio_mute_mu);
        copy_lit(err_buf, err_cap, "target process is not running");
        return false;
    }

    if (@available(macOS 14.2, *)) {
        int idx = (existing >= 0) ? existing : free_idx;
        if (idx < 0) {
            pthread_mutex_unlock(&g_cua_audio_mute_mu);
            copy_lit(err_buf, err_cap, "too many muted processes");
            return false;
        }

        CuaAudioMuteSlot *slot = &g_cua_audio_mute_slots[idx];
        AudioObjectID procObj = cua_audio_find_proc_obj_for_pid(pid);
        if (slot->active && slot->attached && procObj != kAudioObjectUnknown && slot->proc_obj == procObj) {
            pthread_mutex_unlock(&g_cua_audio_mute_mu);
            return true;
        }

        if (slot->active && slot->attached) {
            cua_audio_teardown_hal_locked(slot);
        }
        slot->active = true;
        slot->pid = pid;
        slot->proc_obj = kAudioObjectUnknown;
        slot->tap_id = kAudioObjectUnknown;
        slot->agg_id = kAudioObjectUnknown;
        slot->io_proc_id = NULL;
        slot->attached = false;

        if (procObj != kAudioObjectUnknown) {
            if (!cua_audio_attach_slot_locked(slot, procObj, err_buf, err_cap)) {
                slot->active = false;
                slot->pid = 0;
                cua_audio_update_listener_locked();
                pthread_mutex_unlock(&g_cua_audio_mute_mu);
                return false;
            }
        }
        // If procObj == kAudioObjectUnknown, the live process hasn't opened an audio client yet;
        // the ProcessObjectList listener attaches the tap immediately once it starts audio.
        cua_audio_update_listener_locked();
        pthread_mutex_unlock(&g_cua_audio_mute_mu);
        return true;
    } else {
        pthread_mutex_unlock(&g_cua_audio_mute_mu);
        copy_lit(err_buf, err_cap, "per-app audio muting requires macOS 14.2 or newer");
        return false;
    }
}

bool cua_hal_is_pid_audio_muted(int32_t pid) {
    if (pid <= 0) return false;
    pthread_mutex_lock(&g_cua_audio_mute_mu);
    bool res = false;
    for (int i = 0; i < CUA_MAX_MUTED_PIDS; i++) {
        CuaAudioMuteSlot *s = &g_cua_audio_mute_slots[i];
        if (!s->active) continue;
        if (!cua_audio_pid_alive(s->pid)) {
            cua_audio_teardown_hal_locked(s);
            s->active = false;
            s->pid = 0;
            continue;
        }
        if (s->pid == pid) res = true;
    }
    cua_audio_update_listener_locked();
    pthread_mutex_unlock(&g_cua_audio_mute_mu);
    return res;
}

// Fork-free kernel-atomic process spawn safe from multithreaded AppKit/ObjC processes.
// Redirects stdin/stdout/stderr to /dev/null and sets POSIX_SPAWN_CLOEXEC_DEFAULT so
// MCP stdio pipes and flock descriptors never leak into the child process.
int32_t cua_hal_spawn_detached(const char *const *argv) {
    if (!argv || !argv[0]) return -1;
    posix_spawn_file_actions_t fa;
    if (posix_spawn_file_actions_init(&fa) != 0) return -1;
    posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawnattr_t attr;
    if (posix_spawnattr_init(&attr) != 0) {
        posix_spawn_file_actions_destroy(&fa);
        return -1;
    }
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    pid_t pid = -1;
    int rc = posix_spawn(&pid, argv[0], &fa, &attr, (char *const *)argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&fa);
    return (rc == 0 && pid > 0) ? (int32_t)pid : -1;
}

void cua_hal_wait_pid_ms(int32_t pid, int32_t timeout_ms) {
    if (pid <= 0) return;
    double dl = CACurrentMediaTime() + (double)(timeout_ms > 0 ? timeout_ms : 1000) / 1000.0;
    while (true) {
        int status = 0;
        pid_t r = waitpid((pid_t)pid, &status, WNOHANG);
        if (r != 0) return;
        if (CACurrentMediaTime() >= dl) return;
        usleep(10 * 1000);
    }
}

// ── ScreenCaptureKit DamageSignal (First-Repaint Settle) ─────────────────────
//
// Lightweight per-window / per-display SCStream damage watcher:
//   - Downscaled 256px wide, showsCursor = NO, queueDepth = 3, 32BGRA
//   - Excludes our own cursor overlay windows (by construction for window filters,
//     and via owningApplication.processID == getpid() for display filters)
//   - Started lazily in background ONLY when CGPreflightScreenCaptureAccess() is
//     already true (never triggers a macOS TCC Screen Recording prompt)
//   - Auto-stops cleanly after 30s idle (configurable via cua_hal_damage_set_idle_timeout_ms)
//   - Computes quantized 64-bit FNV-1a digest + SCStreamFrameInfoDirtyRects check
//     and wakes pthread_cond waiters immediately on the first repainted frame.

#define CUA_DAMAGE_MAX_WATCHERS 8
#define CUA_DAMAGE_TARGET_WIDTH 256

static int64_t cua_damage_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000LL);
}

static uint64_t cua_damage_hash_bgra_buffer(CVPixelBufferRef px) {
    if (!px) return 0;
    if (CVPixelBufferLockBaseAddress(px, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        return 0;
    }
    const uint8_t *base = (const uint8_t *)CVPixelBufferGetBaseAddress(px);
    size_t w = CVPixelBufferGetWidth(px);
    size_t h = CVPixelBufferGetHeight(px);
    size_t bpr = CVPixelBufferGetBytesPerRow(px);
    uint64_t digest = 14695981039346656037ULL;
    if (base && w > 0 && h > 0 && bpr >= w * 4) {
        for (size_t y = 0; y < h; y++) {
            const uint8_t *row = base + y * bpr;
            for (size_t x = 0; x < w; x++) {
                const uint8_t *p = row + x * 4; // 32BGRA: B, G, R, A
                uint64_t q = ((uint64_t)(p[2] >> 3) << 10) |
                             ((uint64_t)(p[1] >> 3) << 5)  |
                             ((uint64_t)(p[0] >> 3));
                digest = (digest ^ q) * 1099511628211ULL;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(px, kCVPixelBufferLock_ReadOnly);
    return digest ? digest : 1ULL;
}

@interface CuaDamageOutput : NSObject <SCStreamOutput, SCStreamDelegate>
@property (assign) int      slotIndex;
@property (assign) uint64_t generation;
@end

typedef struct {
    bool             active;
    bool             starting;
    bool             stream_ready;
    bool             has_baseline;
    bool             armed;
    bool             triggered;
    uint32_t         window_id;
    uint64_t         generation;
    uint64_t         armed_token;
    uint64_t         triggered_token;
    uint64_t         armed_digest;
    uint64_t         armed_frame_count;
    uint64_t         latest_digest;
    uint64_t         frame_count;
    uint32_t         dirty_rect_count;
    int32_t          waiters;
    int64_t          last_activity_ms;
    int64_t          last_change_ms;
    void            *stream_ref; // retained SCStream*
    void            *output_ref; // retained CuaDamageOutput*
} CuaDamageSlot;

static pthread_mutex_t g_damage_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_damage_cond = PTHREAD_COND_INITIALIZER;
static CuaDamageSlot   g_damage_slots[CUA_DAMAGE_MAX_WATCHERS];
static uint64_t        g_damage_next_gen = 1;
static uint64_t        g_damage_next_token = 1;
static atomic_int      g_damage_idle_timeout_ms = 30000;
static dispatch_queue_t  g_damage_ctrl_q = nil;
static dispatch_queue_t  g_damage_frame_q = nil;
static dispatch_source_t g_damage_idle_timer = nil;

static void cua_damage_ensure_queues(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_damage_ctrl_q = dispatch_queue_create("com.diri.cua.damage.ctrl", DISPATCH_QUEUE_SERIAL);
        g_damage_frame_q = dispatch_queue_create("com.diri.cua.damage.frames", DISPATCH_QUEUE_SERIAL);
    });
}

static void cua_damage_stop_slot_locked(CuaDamageSlot *s, SCStream **out_stream, CuaDamageOutput **out_output) {
    if (out_stream) *out_stream = nil;
    if (out_output) *out_output = nil;
    if (!s) return;
    if (s->stream_ref) {
        SCStream *st = (__bridge_transfer SCStream *)s->stream_ref;
        s->stream_ref = NULL;
        if (out_stream) *out_stream = st;
    }
    if (s->output_ref) {
        CuaDamageOutput *out = (__bridge_transfer CuaDamageOutput *)s->output_ref;
        s->output_ref = NULL;
        if (out_output) *out_output = out;
    }
    s->active = false;
    s->starting = false;
    s->stream_ready = false;
    s->has_baseline = false;
    s->armed = false;
    s->triggered = false;
    s->window_id = 0;
    s->generation = ++g_damage_next_gen;
    pthread_cond_broadcast(&g_damage_cond);
}

static void cua_damage_release_stream_async(SCStream *stream, CuaDamageOutput *output) {
    if (!stream) return;
    (void)output; // kept alive until stop completes
    [stream stopCaptureWithCompletionHandler:^(NSError *err) {
        (void)err;
        (void)output;
    }];
}

static void cua_damage_check_idle_locked_and_stop(void) {
    int32_t idle_ms = atomic_load(&g_damage_idle_timeout_ms);
    if (idle_ms < 50) idle_ms = 50;
    int64_t now_ms = cua_damage_now_ms();

    SCStream *to_stop[CUA_DAMAGE_MAX_WATCHERS];
    CuaDamageOutput *to_rel[CUA_DAMAGE_MAX_WATCHERS];
    int stop_n = 0;
    bool any_active = false;

    pthread_mutex_lock(&g_damage_mu);
    for (int i = 0; i < CUA_DAMAGE_MAX_WATCHERS; i++) {
        CuaDamageSlot *s = &g_damage_slots[i];
        if (!s->active) continue;
        if (!s->starting && s->waiters == 0 && (now_ms - s->last_activity_ms) >= (int64_t)idle_ms) {
            SCStream *st = nil;
            CuaDamageOutput *out = nil;
            cua_damage_stop_slot_locked(s, &st, &out);
            if (st) {
                to_stop[stop_n] = st;
                to_rel[stop_n] = out;
                stop_n++;
            }
        } else {
            any_active = true;
        }
    }
    if (!any_active && g_damage_idle_timer) {
        dispatch_source_cancel(g_damage_idle_timer);
        g_damage_idle_timer = nil;
    }
    pthread_mutex_unlock(&g_damage_mu);

    for (int i = 0; i < stop_n; i++) {
        cua_damage_release_stream_async(to_stop[i], to_rel[i]);
    }
}

static void cua_damage_ensure_idle_timer_locked(void) {
    if (g_damage_idle_timer) return;
    cua_damage_ensure_queues();
    int32_t idle_ms = atomic_load(&g_damage_idle_timeout_ms);
    int64_t tick_ms = idle_ms / 3;
    if (tick_ms < 50) tick_ms = 50;
    if (tick_ms > 5000) tick_ms = 5000;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_damage_ctrl_q);
    dispatch_source_set_timer(
        timer,
        dispatch_time(DISPATCH_TIME_NOW, tick_ms * NSEC_PER_MSEC),
        (uint64_t)tick_ms * NSEC_PER_MSEC,
        (uint64_t)(tick_ms / 4) * NSEC_PER_MSEC
    );
    dispatch_source_set_event_handler(timer, ^{
        cua_damage_check_idle_locked_and_stop();
    });
    g_damage_idle_timer = timer;
    dispatch_resume(timer);
}

@implementation CuaDamageOutput

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type {
    (void)stream;
    if (type != SCStreamOutputTypeScreen || !sampleBuffer || !CMSampleBufferIsValid(sampleBuffer)) {
        return;
    }

    uint32_t dirty_cnt = 0;
    double dirty_area = 0.0;
    bool has_dirty_info = false;

    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        NSDictionary *dict = (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachments, 0);
        if (dict) {
            NSNumber *statusNum = dict[SCStreamFrameInfoStatus];
            if (statusNum) {
                SCFrameStatus st = (SCFrameStatus)statusNum.integerValue;
                if (st != SCFrameStatusComplete) {
                    return;
                }
            }
            NSArray *dirtyRects = dict[SCStreamFrameInfoDirtyRects];
            if (dirtyRects) {
                has_dirty_info = true;
                for (id item in dirtyRects) {
                    CGRect r = CGRectZero;
                    bool parsed = false;
                    if ([item isKindOfClass:[NSDictionary class]]) {
                        parsed = CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)item, &r);
                    } else if ([item isKindOfClass:[NSValue class]]) {
                        r = [item rectValue];
                        parsed = true;
                    }
                    if (parsed && r.size.width > 0.0 && r.size.height > 0.0) {
                        dirty_cnt++;
                        dirty_area += (double)r.size.width * (double)r.size.height;
                    }
                }
            }
        }
    }

    int idx = self.slotIndex;
    uint64_t gen = self.generation;
    if (idx < 0 || idx >= CUA_DAMAGE_MAX_WATCHERS) return;

    // Fast skip when compositor explicitly reports 0 dirty rects after baseline is captured.
    if (has_dirty_info && dirty_cnt == 0) {
        pthread_mutex_lock(&g_damage_mu);
        bool skip = (g_damage_slots[idx].active && g_damage_slots[idx].generation == gen && g_damage_slots[idx].has_baseline);
        pthread_mutex_unlock(&g_damage_mu);
        if (skip) return;
    }

    CVImageBufferRef px = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!px) return;
    uint64_t digest = cua_damage_hash_bgra_buffer(px);
    if (digest == 0) return;

    int64_t now_ms = cua_damage_now_ms();
    pthread_mutex_lock(&g_damage_mu);
    CuaDamageSlot *s = &g_damage_slots[idx];
    if (s->active && s->generation == gen) {
        s->latest_digest = digest;
        s->frame_count += 1;
        s->dirty_rect_count = dirty_cnt;
        s->has_baseline = true;
        s->stream_ready = true;
        if (s->armed && !s->triggered) {
            bool digest_changed = (s->armed_digest != 0 && digest != s->armed_digest);
            bool dirty_changed  = (dirty_cnt > 0 && dirty_area >= 256.0 && s->frame_count > s->armed_frame_count);
            if (digest_changed || dirty_changed) {
                s->triggered = true;
                s->triggered_token = s->armed_token;
                s->last_change_ms = now_ms;
                pthread_cond_broadcast(&g_damage_cond);
            }
        }
    }
    pthread_mutex_unlock(&g_damage_mu);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    (void)stream;
    (void)error;
    int idx = self.slotIndex;
    uint64_t gen = self.generation;
    if (idx < 0 || idx >= CUA_DAMAGE_MAX_WATCHERS) return;
    pthread_mutex_lock(&g_damage_mu);
    CuaDamageSlot *s = &g_damage_slots[idx];
    if (s->active && s->generation == gen) {
        SCStream *st = nil;
        CuaDamageOutput *out = nil;
        cua_damage_stop_slot_locked(s, &st, &out);
        (void)st;
        (void)out;
    }
    pthread_mutex_unlock(&g_damage_mu);
}

@end

// Asking macOS for the Screen Recording permission takes 13 ms until this process has captured
// something, so the step never waits for it: only starting a stream captures, and that asks again
// itself, on the control queue. While streams are in use the answer is refreshed there too, and
// a permission taken away stops them.
#define CUA_DAMAGE_ACCESS_RECHECK_MS 5000
static atomic_int        g_damage_access = -1; // last answer: -1 not asked yet, 0 no, 1 yes
static _Atomic(int64_t)  g_damage_access_ms = 0;

static bool cua_damage_ask_access(void) {
    bool ok = CGPreflightScreenCaptureAccess();
    atomic_store(&g_damage_access_ms, cua_damage_now_ms());
    atomic_store(&g_damage_access, ok ? 1 : 0);
    return ok;
}

// The last known answer. Not asked yet counts as yes: the start path asks before it captures.
static bool cua_damage_access(void) {
    int known = atomic_load(&g_damage_access);
    if (known < 0) return true;
    int64_t now_ms = cua_damage_now_ms();
    int64_t asked_ms = atomic_load(&g_damage_access_ms);
    if (now_ms - asked_ms >= CUA_DAMAGE_ACCESS_RECHECK_MS &&
        atomic_compare_exchange_strong(&g_damage_access_ms, &asked_ms, now_ms)) {
        cua_damage_ensure_queues();
        dispatch_async(g_damage_ctrl_q, ^{
            if (cua_damage_ask_access()) return;
            for (int i = 0; i < CUA_DAMAGE_MAX_WATCHERS; i++) {
                SCStream *st = nil;
                CuaDamageOutput *out = nil;
                pthread_mutex_lock(&g_damage_mu);
                if (g_damage_slots[i].active) cua_damage_stop_slot_locked(&g_damage_slots[i], &st, &out);
                pthread_mutex_unlock(&g_damage_mu);
                if (st) cua_damage_release_stream_async(st, out);
            }
        });
    }
    return known == 1;
}

static void cua_damage_start_bg(int slot_idx, uint32_t window_id, uint64_t gen) {
    cua_damage_ensure_queues();
    pid_t self_pid = getpid();
    dispatch_async(g_damage_ctrl_q, ^{
        if (!cua_damage_ask_access()) {
            pthread_mutex_lock(&g_damage_mu);
            CuaDamageSlot *s = &g_damage_slots[slot_idx];
            if (s->active && s->generation == gen) {
                cua_damage_stop_slot_locked(s, NULL, NULL);
            }
            pthread_mutex_unlock(&g_damage_mu);
            return;
        }
        [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                                   onScreenWindowsOnly:NO
                                                     completionHandler:^(SCShareableContent *content, NSError *error) {
            if (error || !content) {
                pthread_mutex_lock(&g_damage_mu);
                CuaDamageSlot *s = &g_damage_slots[slot_idx];
                if (s->active && s->generation == gen) {
                    cua_damage_stop_slot_locked(s, NULL, NULL);
                }
                pthread_mutex_unlock(&g_damage_mu);
                return;
            }

            SCContentFilter *filter = nil;
            double src_w = 1280.0;
            double src_h = 800.0;

            if (window_id != 0) {
                SCWindow *target = nil;
                for (SCWindow *w in content.windows) {
                    if (w.windowID == window_id) {
                        target = w;
                        break;
                    }
                }
                if (target) {
                    filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target];
                    if (target.frame.size.width > 16.0 && target.frame.size.height > 16.0) {
                        src_w = target.frame.size.width;
                        src_h = target.frame.size.height;
                    }
                }
            } else {
                SCDisplay *disp = content.displays.firstObject;
                if (disp) {
                    NSMutableArray<SCWindow *> *excluded = [NSMutableArray array];
                    for (SCWindow *w in content.windows) {
                        if (w.owningApplication && w.owningApplication.processID == self_pid) {
                            [excluded addObject:w];
                        }
                    }
                    filter = [[SCContentFilter alloc] initWithDisplay:disp excludingWindows:excluded];
                    if (disp.width > 16 && disp.height > 16) {
                        src_w = (double)disp.width;
                        src_h = (double)disp.height;
                    }
                }
            }

            if (!filter) {
                pthread_mutex_lock(&g_damage_mu);
                CuaDamageSlot *s = &g_damage_slots[slot_idx];
                if (s->active && s->generation == gen) {
                    cua_damage_stop_slot_locked(s, NULL, NULL);
                }
                pthread_mutex_unlock(&g_damage_mu);
                return;
            }

            SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
            size_t dst_w = CUA_DAMAGE_TARGET_WIDTH;
            size_t dst_h = (size_t)fmax(64.0, fmin(512.0, round((double)dst_w * src_h / fmax(src_w, 1.0))));
            dst_h &= ~(size_t)1;
            if (dst_h < 64) dst_h = 64;
            cfg.width = dst_w;
            cfg.height = dst_h;
            cfg.showsCursor = NO;
            cfg.queueDepth = 3;
            cfg.pixelFormat = kCVPixelFormatType_32BGRA;
            cfg.minimumFrameInterval = CMTimeMake(1, 60);
            cfg.scalesToFit = YES;
            cfg.capturesAudio = NO;

            CuaDamageOutput *output = [[CuaDamageOutput alloc] init];
            output.slotIndex = slot_idx;
            output.generation = gen;

            SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:output];
            NSError *addErr = nil;
            BOOL added = [stream addStreamOutput:output
                                            type:SCStreamOutputTypeScreen
                              sampleHandlerQueue:g_damage_frame_q
                                           error:&addErr];
            if (!added || addErr) {
                pthread_mutex_lock(&g_damage_mu);
                CuaDamageSlot *s = &g_damage_slots[slot_idx];
                if (s->active && s->generation == gen) {
                    cua_damage_stop_slot_locked(s, NULL, NULL);
                }
                pthread_mutex_unlock(&g_damage_mu);
                return;
            }

            // Publish stream/output references before startCapture so shutdown/eviction can always stop cleanly.
            bool still_valid = false;
            pthread_mutex_lock(&g_damage_mu);
            CuaDamageSlot *s = &g_damage_slots[slot_idx];
            if (s->active && s->generation == gen) {
                s->stream_ref = (__bridge_retained void *)stream;
                s->output_ref = (__bridge_retained void *)output;
                still_valid = true;
            }
            pthread_mutex_unlock(&g_damage_mu);

            if (!still_valid) return;

            [stream startCaptureWithCompletionHandler:^(NSError *startErr) {
                pthread_mutex_lock(&g_damage_mu);
                CuaDamageSlot *sl = &g_damage_slots[slot_idx];
                SCStream *stop_st = nil;
                CuaDamageOutput *stop_out = nil;
                if (sl->active && sl->generation == gen) {
                    sl->starting = false;
                    if (startErr) {
                        cua_damage_stop_slot_locked(sl, &stop_st, &stop_out);
                    } else {
                        sl->stream_ready = true;
                        sl->last_activity_ms = cua_damage_now_ms();
                    }
                }
                pthread_mutex_unlock(&g_damage_mu);
                if (stop_st) {
                    cua_damage_release_stream_async(stop_st, stop_out);
                }
            }];
        }];
    });
}

static int cua_damage_find_or_alloc_slot_locked(uint32_t window_id, int64_t now_ms, SCStream **evict_st, CuaDamageOutput **evict_out, bool *need_start, uint64_t *out_gen) {
    *evict_st = nil;
    *evict_out = nil;
    *need_start = false;
    *out_gen = 0;

    int free_idx = -1;
    int lru_idx = -1;
    int64_t lru_ms = INT64_MAX;
    for (int i = 0; i < CUA_DAMAGE_MAX_WATCHERS; i++) {
        CuaDamageSlot *s = &g_damage_slots[i];
        if (s->active && s->window_id == window_id) {
            s->last_activity_ms = now_ms;
            *out_gen = s->generation;
            return i;
        }
        if (!s->active && free_idx < 0) free_idx = i;
        if (s->active && s->waiters == 0 && s->last_activity_ms < lru_ms) {
            lru_ms = s->last_activity_ms;
            lru_idx = i;
        }
    }

    int idx = (free_idx >= 0) ? free_idx : lru_idx;
    if (idx < 0) return -1;

    CuaDamageSlot *s = &g_damage_slots[idx];
    if (s->active) {
        cua_damage_stop_slot_locked(s, evict_st, evict_out);
    }
    memset(s, 0, sizeof(*s));
    s->active = true;
    s->starting = true;
    s->window_id = window_id;
    s->generation = ++g_damage_next_gen;
    s->last_activity_ms = now_ms;
    cua_damage_ensure_idle_timer_locked();
    *need_start = true;
    *out_gen = s->generation;
    return idx;
}

bool cua_hal_damage_warm(uint32_t window_id) {
    // Never prompt Screen Recording TCC if not already granted.
    if (!cua_damage_access()) return false;

    int64_t now_ms = cua_damage_now_ms();
    SCStream *evict_st = nil;
    CuaDamageOutput *evict_out = nil;
    bool need_start = false;
    uint64_t gen = 0;

    pthread_mutex_lock(&g_damage_mu);
    int idx = cua_damage_find_or_alloc_slot_locked(window_id, now_ms, &evict_st, &evict_out, &need_start, &gen);
    pthread_mutex_unlock(&g_damage_mu);

    if (evict_st) cua_damage_release_stream_async(evict_st, evict_out);
    if (idx < 0) return false;
    if (need_start) cua_damage_start_bg(idx, window_id, gen);
    return true;
}

uint64_t cua_hal_damage_arm(uint32_t window_id) {
    // Strictly never trigger a Screen Recording TCC prompt.
    if (!cua_damage_access()) return 0;

    int64_t now_ms = cua_damage_now_ms();
    SCStream *evict_st = nil;
    CuaDamageOutput *evict_out = nil;
    bool need_start = false;
    uint64_t gen = 0;
    uint64_t token = 0;

    pthread_mutex_lock(&g_damage_mu);
    int idx = cua_damage_find_or_alloc_slot_locked(window_id, now_ms, &evict_st, &evict_out, &need_start, &gen);
    if (idx >= 0) {
        CuaDamageSlot *s = &g_damage_slots[idx];
        if (s->stream_ready && s->has_baseline) {
            token = ++g_damage_next_token;
            s->armed = true;
            s->triggered = false;
            s->armed_token = token;
            s->triggered_token = 0;
            s->armed_digest = s->latest_digest;
            s->armed_frame_count = s->frame_count;
            s->last_activity_ms = now_ms;
        }
    }
    pthread_mutex_unlock(&g_damage_mu);

    if (evict_st) cua_damage_release_stream_async(evict_st, evict_out);
    if (need_start && idx >= 0) cua_damage_start_bg(idx, window_id, gen);
    return token;
}

int32_t cua_hal_damage_wait(uint32_t window_id, uint64_t token, int32_t timeout_ms) {
    if (token == 0 || !cua_damage_access()) return CUA_DAMAGE_UNAVAILABLE;
    if (timeout_ms <= 0) timeout_ms = 1;

    int64_t start_ms = cua_damage_now_ms();
    int64_t deadline_ms = start_ms + (int64_t)timeout_ms;

    pthread_mutex_lock(&g_damage_mu);
    int idx = -1;
    for (int i = 0; i < CUA_DAMAGE_MAX_WATCHERS; i++) {
        if (g_damage_slots[i].active && g_damage_slots[i].window_id == window_id) {
            idx = i;
            break;
        }
    }
    if (idx < 0) {
        pthread_mutex_unlock(&g_damage_mu);
        return CUA_DAMAGE_UNAVAILABLE;
    }

    CuaDamageSlot *s = &g_damage_slots[idx];
    uint64_t gen = s->generation;
    if (s->armed_token != token && s->triggered_token != token) {
        pthread_mutex_unlock(&g_damage_mu);
        return CUA_DAMAGE_UNAVAILABLE;
    }

    s->waiters += 1;
    int32_t result = CUA_DAMAGE_TIMEOUT;
    for (;;) {
        if (!s->active || s->generation != gen) {
            result = CUA_DAMAGE_UNAVAILABLE;
            break;
        }
        if (s->triggered && s->triggered_token == token) {
            result = CUA_DAMAGE_CHANGED;
            break;
        }
        int64_t rem_ms = deadline_ms - cua_damage_now_ms();
        if (rem_ms <= 0) {
            result = CUA_DAMAGE_TIMEOUT;
            break;
        }
        struct timespec rel;
        rel.tv_sec = (time_t)(rem_ms / 1000LL);
        rel.tv_nsec = (long)((rem_ms % 1000LL) * 1000000LL);
        (void)pthread_cond_timedwait_relative_np(&g_damage_cond, &g_damage_mu, &rel);
    }

    if (s->waiters > 0) s->waiters -= 1;
    if (s->active && s->generation == gen) {
        s->last_activity_ms = cua_damage_now_ms();
        if (s->armed_token == token) {
            s->armed = false;
        }
    }
    pthread_mutex_unlock(&g_damage_mu);
    return result;
}

bool cua_hal_damage_stats(uint32_t window_id, CuaDamageStats *out) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    out->permission_granted = CGPreflightScreenCaptureAccess();
    out->window_id = window_id;

    pthread_mutex_lock(&g_damage_mu);
    for (int i = 0; i < CUA_DAMAGE_MAX_WATCHERS; i++) {
        CuaDamageSlot *s = &g_damage_slots[i];
        if (!s->active || s->window_id != window_id) continue;
        out->active = s->active;
        out->stream_ready = s->stream_ready && s->has_baseline;
        out->armed = s->armed;
        out->armed_token = s->armed_token;
        out->latest_digest = s->latest_digest;
        out->frame_count = s->frame_count;
        out->dirty_rect_count = s->dirty_rect_count;
        out->last_activity_ms = s->last_activity_ms;
        out->last_change_ms = s->last_change_ms;
        pthread_mutex_unlock(&g_damage_mu);
        return true;
    }
    pthread_mutex_unlock(&g_damage_mu);
    return false;
}

void cua_hal_damage_shutdown(void) {
    SCStream *to_stop[CUA_DAMAGE_MAX_WATCHERS];
    CuaDamageOutput *to_rel[CUA_DAMAGE_MAX_WATCHERS];
    int stop_n = 0;

    pthread_mutex_lock(&g_damage_mu);
    if (g_damage_idle_timer) {
        dispatch_source_cancel(g_damage_idle_timer);
        g_damage_idle_timer = nil;
    }
    for (int i = 0; i < CUA_DAMAGE_MAX_WATCHERS; i++) {
        CuaDamageSlot *s = &g_damage_slots[i];
        if (!s->active) continue;
        SCStream *st = nil;
        CuaDamageOutput *out = nil;
        cua_damage_stop_slot_locked(s, &st, &out);
        if (st) {
            to_stop[stop_n] = st;
            to_rel[stop_n] = out;
            stop_n++;
        }
    }
    pthread_mutex_unlock(&g_damage_mu);

    for (int i = 0; i < stop_n; i++) {
        cua_damage_release_stream_async(to_stop[i], to_rel[i]);
    }
}

void cua_hal_damage_set_idle_timeout_ms(int32_t idle_ms) {
    if (idle_ms < 50) idle_ms = 50;
    atomic_store(&g_damage_idle_timeout_ms, idle_ms);
    pthread_mutex_lock(&g_damage_mu);
    if (g_damage_idle_timer) {
        dispatch_source_cancel(g_damage_idle_timer);
        g_damage_idle_timer = nil;
        cua_damage_ensure_idle_timer_locked();
    }
    pthread_mutex_unlock(&g_damage_mu);
}

// ── Session-Owned macOS Virtual Displays (Dynamic CGVirtualDisplay SPI) ──────
// Looks up private CoreGraphics classes and selectors strictly at runtime via
// NSClassFromString + instancesRespondToSelector:/respondsToSelector:, wrapped
// in @try/@catch so future macOS builds degrade cleanly to structured errors.

#define CUA_MAX_VIRTUAL_DISPLAYS 8

typedef struct {
    bool  ready;
    char  unavail_reason[160];
    Class cls_desc;
    Class cls_settings;
    Class cls_mode;
    Class cls_display;

    SEL sel_set_name;
    SEL sel_set_vendor_id;
    SEL sel_set_product_id;
    SEL sel_set_serial_number;
    SEL sel_set_max_pixels_wide;
    SEL sel_set_max_pixels_high;
    SEL sel_set_size_mm;
    SEL sel_set_red_primary;
    SEL sel_set_green_primary;
    SEL sel_set_blue_primary;
    SEL sel_set_white_point;
    SEL sel_set_dispatch_queue;
    SEL sel_set_termination_handler;

    SEL sel_mode_init;
    SEL sel_settings_set_hidpi;
    SEL sel_settings_set_modes;
    SEL sel_display_init;
    SEL sel_display_apply_settings;
    SEL sel_display_id;
} CuaVirtualDisplayApi;

typedef struct {
    bool             active;
    uint32_t         display_id;
    uint32_t         serial;
    int32_t          width;
    int32_t          height;
    bool             hi_dpi;
    char             name[128];
    __strong id      display_obj;
    dispatch_queue_t queue;
} CuaVirtualDisplaySlot;

static CuaVirtualDisplayApi  g_vdisp_api;
static dispatch_once_t       g_vdisp_api_once;
static pthread_mutex_t       g_vdisp_mu = PTHREAD_MUTEX_INITIALIZER;
static CuaVirtualDisplaySlot g_vdisp_slots[CUA_MAX_VIRTUAL_DISPLAYS];
static uint32_t              g_vdisp_next_serial = 1;

static SEL cua_vdisp_opt_sel(Class cls, const char *name) {
    if (!cls || !name) return NULL;
    SEL s = NSSelectorFromString([NSString stringWithUTF8String:name]);
    return (s && [cls instancesRespondToSelector:s]) ? s : NULL;
}

static bool cua_vdisp_req_sel(Class cls, const char *cls_name, const char *sel_name, SEL *out_sel, char *err, size_t err_cap) {
    SEL s = cua_vdisp_opt_sel(cls, sel_name);
    if (!s) {
        snprintf(err, err_cap, "CGVirtualDisplay unavailable: %s missing selector %s", cls_name, sel_name);
        return false;
    }
    *out_sel = s;
    return true;
}

static void cua_vdisp_resolve_api(void) {
    dispatch_once(&g_vdisp_api_once, ^{
        @autoreleasepool {
            memset(&g_vdisp_api, 0, sizeof(g_vdisp_api));
            g_vdisp_api.cls_desc     = NSClassFromString(@"CGVirtualDisplayDescriptor");
            g_vdisp_api.cls_settings = NSClassFromString(@"CGVirtualDisplaySettings");
            g_vdisp_api.cls_mode     = NSClassFromString(@"CGVirtualDisplayMode");
            g_vdisp_api.cls_display  = NSClassFromString(@"CGVirtualDisplay");

            if (!g_vdisp_api.cls_desc || !g_vdisp_api.cls_settings ||
                !g_vdisp_api.cls_mode || !g_vdisp_api.cls_display) {
                strlcpy(g_vdisp_api.unavail_reason,
                        "CGVirtualDisplay private CoreGraphics classes are unavailable on this macOS build",
                        sizeof(g_vdisp_api.unavail_reason));
                return;
            }

            char *err = g_vdisp_api.unavail_reason;
            size_t ecap = sizeof(g_vdisp_api.unavail_reason);

            if (!cua_vdisp_req_sel(g_vdisp_api.cls_desc, "CGVirtualDisplayDescriptor", "setName:", &g_vdisp_api.sel_set_name, err, ecap)) return;
            if (!cua_vdisp_req_sel(g_vdisp_api.cls_desc, "CGVirtualDisplayDescriptor", "setMaxPixelsWide:", &g_vdisp_api.sel_set_max_pixels_wide, err, ecap)) return;
            if (!cua_vdisp_req_sel(g_vdisp_api.cls_desc, "CGVirtualDisplayDescriptor", "setMaxPixelsHigh:", &g_vdisp_api.sel_set_max_pixels_high, err, ecap)) return;
            if (!cua_vdisp_req_sel(g_vdisp_api.cls_desc, "CGVirtualDisplayDescriptor", "setSizeInMillimeters:", &g_vdisp_api.sel_set_size_mm, err, ecap)) return;

            g_vdisp_api.sel_set_dispatch_queue = cua_vdisp_opt_sel(g_vdisp_api.cls_desc, "setDispatchQueue:");
            if (!g_vdisp_api.sel_set_dispatch_queue) {
                g_vdisp_api.sel_set_dispatch_queue = cua_vdisp_opt_sel(g_vdisp_api.cls_desc, "setQueue:");
            }
            if (!g_vdisp_api.sel_set_dispatch_queue) {
                strlcpy(err, "CGVirtualDisplay unavailable: CGVirtualDisplayDescriptor missing setDispatchQueue:/setQueue:", ecap);
                return;
            }

            if (!cua_vdisp_req_sel(g_vdisp_api.cls_mode, "CGVirtualDisplayMode", "initWithWidth:height:refreshRate:", &g_vdisp_api.sel_mode_init, err, ecap)) return;
            if (!cua_vdisp_req_sel(g_vdisp_api.cls_settings, "CGVirtualDisplaySettings", "setModes:", &g_vdisp_api.sel_settings_set_modes, err, ecap)) return;
            if (!cua_vdisp_req_sel(g_vdisp_api.cls_display, "CGVirtualDisplay", "initWithDescriptor:", &g_vdisp_api.sel_display_init, err, ecap)) return;
            if (!cua_vdisp_req_sel(g_vdisp_api.cls_display, "CGVirtualDisplay", "applySettings:", &g_vdisp_api.sel_display_apply_settings, err, ecap)) return;
            if (!cua_vdisp_req_sel(g_vdisp_api.cls_display, "CGVirtualDisplay", "displayID", &g_vdisp_api.sel_display_id, err, ecap)) return;

            g_vdisp_api.sel_set_vendor_id           = cua_vdisp_opt_sel(g_vdisp_api.cls_desc, "setVendorID:");
            g_vdisp_api.sel_set_product_id          = cua_vdisp_opt_sel(g_vdisp_api.cls_desc, "setProductID:");
            g_vdisp_api.sel_set_serial_number       = cua_vdisp_opt_sel(g_vdisp_api.cls_desc, "setSerialNumber:");
            if (!g_vdisp_api.sel_set_serial_number) {
                g_vdisp_api.sel_set_serial_number   = cua_vdisp_opt_sel(g_vdisp_api.cls_desc, "setSerialNum:");
            }
            g_vdisp_api.sel_set_red_primary         = cua_vdisp_opt_sel(g_vdisp_api.cls_desc, "setRedPrimary:");
            g_vdisp_api.sel_set_green_primary       = cua_vdisp_opt_sel(g_vdisp_api.cls_desc, "setGreenPrimary:");
            g_vdisp_api.sel_set_blue_primary        = cua_vdisp_opt_sel(g_vdisp_api.cls_desc, "setBluePrimary:");
            g_vdisp_api.sel_set_white_point         = cua_vdisp_opt_sel(g_vdisp_api.cls_desc, "setWhitePoint:");
            g_vdisp_api.sel_set_termination_handler = cua_vdisp_opt_sel(g_vdisp_api.cls_desc, "setTerminationHandler:");
            g_vdisp_api.sel_settings_set_hidpi      = cua_vdisp_opt_sel(g_vdisp_api.cls_settings, "setHiDPI:");

            g_vdisp_api.ready = true;
        }
    });
}

static bool cua_vdisp_display_online(CGDirectDisplayID target, CGRect *out_bounds) {
    if (target == 0) return false;
    CGDirectDisplayID ids[32];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(32, ids, &count) != kCGErrorSuccess) return false;
    for (uint32_t i = 0; i < count; i++) {
        if (ids[i] == target) {
            if (out_bounds) *out_bounds = CGDisplayBounds(target);
            return true;
        }
    }
    return false;
}

static void cua_vdisp_cleanup_all(void) {
    id to_release[CUA_MAX_VIRTUAL_DISPLAYS];
    dispatch_queue_t q_release[CUA_MAX_VIRTUAL_DISPLAYS];
    int n = 0;

    pthread_mutex_lock(&g_vdisp_mu);
    for (int i = 0; i < CUA_MAX_VIRTUAL_DISPLAYS; i++) {
        if (g_vdisp_slots[i].active || g_vdisp_slots[i].display_obj != nil) {
            to_release[n] = g_vdisp_slots[i].display_obj;
            q_release[n] = g_vdisp_slots[i].queue;
            n++;
            g_vdisp_slots[i].active = false;
            g_vdisp_slots[i].display_id = 0;
            g_vdisp_slots[i].serial = 0;
            g_vdisp_slots[i].display_obj = nil;
            g_vdisp_slots[i].queue = nil;
            g_vdisp_slots[i].name[0] = '\0';
        }
    }
    pthread_mutex_unlock(&g_vdisp_mu);

    // Drop strong references outside g_vdisp_mu so CGVirtualDisplay -dealloc / terminationHandler
    // can never deadlock against our lock.
    @autoreleasepool {
        for (int i = 0; i < n; i++) {
            to_release[i] = nil;
            q_release[i] = nil;
        }
    }
}

bool cua_hal_virtual_display_available(void) {
    cua_vdisp_resolve_api();
    return g_vdisp_api.ready;
}

bool cua_hal_virtual_display_create(
    int32_t width,
    int32_t height,
    const char *name,
    CuaVirtualDisplayInfo *out_info,
    char *err_buf,
    int32_t err_cap
) {
    if (err_buf && err_cap > 0) err_buf[0] = '\0';
    if (out_info) memset(out_info, 0, sizeof(*out_info));

    cua_vdisp_resolve_api();
    if (!g_vdisp_api.ready) {
        copy_lit(err_buf, err_cap, g_vdisp_api.unavail_reason[0] ? g_vdisp_api.unavail_reason : "CGVirtualDisplay unavailable");
        return false;
    }

    int32_t eff_w = (width == 0) ? 1280 : width;
    int32_t eff_h = (height == 0) ? 800 : height;
    if (eff_w < 320 || eff_w > 7680 || eff_h < 240 || eff_h > 4320) {
        copy_lit(err_buf, err_cap, "virtual display dimensions must be between 320x240 and 7680x4320");
        return false;
    }

    const char *eff_name = (name && name[0]) ? name : "Diri Agent Display";

    static dispatch_once_t exitOnce;
    dispatch_once(&exitOnce, ^{
        atexit(cua_vdisp_cleanup_all);
    });

    int slot_idx = -1;
    uint32_t serial = 0;
    pthread_mutex_lock(&g_vdisp_mu);
    for (int i = 0; i < CUA_MAX_VIRTUAL_DISPLAYS; i++) {
        if (!g_vdisp_slots[i].active) {
            slot_idx = i;
            serial = g_vdisp_next_serial++;
            g_vdisp_slots[i].active = true;
            g_vdisp_slots[i].serial = serial;
            g_vdisp_slots[i].display_id = 0;
            g_vdisp_slots[i].width = eff_w;
            g_vdisp_slots[i].height = eff_h;
            g_vdisp_slots[i].hi_dpi = false;
            strlcpy(g_vdisp_slots[i].name, eff_name, sizeof(g_vdisp_slots[i].name));
            break;
        }
    }
    pthread_mutex_unlock(&g_vdisp_mu);

    if (slot_idx < 0) {
        copy_lit(err_buf, err_cap, "maximum concurrent virtual displays (8) already active");
        return false;
    }

    id disp = nil;
    dispatch_queue_t q = nil;
    uint32_t did = 0;
    bool ok_created = false;
    char local_err[160] = {0};

    @autoreleasepool {
        @try {
            id desc = [[g_vdisp_api.cls_desc alloc] init];
            if (!desc) {
                strlcpy(local_err, "failed to allocate CGVirtualDisplayDescriptor", sizeof(local_err));
            } else {
                NSString *ns_name = [NSString stringWithUTF8String:eff_name] ?: @"Diri Agent Display";
                if ([desc respondsToSelector:g_vdisp_api.sel_set_name]) {
                    ((void (*)(id, SEL, NSString *))objc_msgSend)(desc, g_vdisp_api.sel_set_name, ns_name);
                }
                if (g_vdisp_api.sel_set_vendor_id && [desc respondsToSelector:g_vdisp_api.sel_set_vendor_id]) {
                    ((void (*)(id, SEL, uint32_t))objc_msgSend)(desc, g_vdisp_api.sel_set_vendor_id, 0x4449u); // 'DI'
                }
                if (g_vdisp_api.sel_set_product_id && [desc respondsToSelector:g_vdisp_api.sel_set_product_id]) {
                    ((void (*)(id, SEL, uint32_t))objc_msgSend)(desc, g_vdisp_api.sel_set_product_id, 0x0001u);
                }
                if (g_vdisp_api.sel_set_serial_number && [desc respondsToSelector:g_vdisp_api.sel_set_serial_number]) {
                    ((void (*)(id, SEL, uint32_t))objc_msgSend)(desc, g_vdisp_api.sel_set_serial_number, serial);
                }
                if ([desc respondsToSelector:g_vdisp_api.sel_set_max_pixels_wide]) {
                    ((void (*)(id, SEL, uint32_t))objc_msgSend)(desc, g_vdisp_api.sel_set_max_pixels_wide, (uint32_t)eff_w);
                }
                if ([desc respondsToSelector:g_vdisp_api.sel_set_max_pixels_high]) {
                    ((void (*)(id, SEL, uint32_t))objc_msgSend)(desc, g_vdisp_api.sel_set_max_pixels_high, (uint32_t)eff_h);
                }
                if ([desc respondsToSelector:g_vdisp_api.sel_set_size_mm]) {
                    CGSize mm = CGSizeMake((double)eff_w * 25.4 / 96.0, (double)eff_h * 25.4 / 96.0);
                    ((void (*)(id, SEL, CGSize))objc_msgSend)(desc, g_vdisp_api.sel_set_size_mm, mm);
                }
                if (g_vdisp_api.sel_set_red_primary && [desc respondsToSelector:g_vdisp_api.sel_set_red_primary]) {
                    ((void (*)(id, SEL, CGPoint))objc_msgSend)(desc, g_vdisp_api.sel_set_red_primary, CGPointMake(0.64, 0.33));
                }
                if (g_vdisp_api.sel_set_green_primary && [desc respondsToSelector:g_vdisp_api.sel_set_green_primary]) {
                    ((void (*)(id, SEL, CGPoint))objc_msgSend)(desc, g_vdisp_api.sel_set_green_primary, CGPointMake(0.30, 0.60));
                }
                if (g_vdisp_api.sel_set_blue_primary && [desc respondsToSelector:g_vdisp_api.sel_set_blue_primary]) {
                    ((void (*)(id, SEL, CGPoint))objc_msgSend)(desc, g_vdisp_api.sel_set_blue_primary, CGPointMake(0.15, 0.06));
                }
                if (g_vdisp_api.sel_set_white_point && [desc respondsToSelector:g_vdisp_api.sel_set_white_point]) {
                    ((void (*)(id, SEL, CGPoint))objc_msgSend)(desc, g_vdisp_api.sel_set_white_point, CGPointMake(0.3127, 0.3290));
                }

                char qname[64];
                snprintf(qname, sizeof(qname), "dev.diri.cua.vdisp.%u", serial);
                q = dispatch_queue_create(qname, DISPATCH_QUEUE_SERIAL);
                if ([desc respondsToSelector:g_vdisp_api.sel_set_dispatch_queue]) {
                    ((void (*)(id, SEL, dispatch_queue_t))objc_msgSend)(desc, g_vdisp_api.sel_set_dispatch_queue, q);
                }

                if (g_vdisp_api.sel_set_termination_handler && [desc respondsToSelector:g_vdisp_api.sel_set_termination_handler]) {
                    uint32_t cap_serial = serial;
                    void (^term_block)(id, id) = ^(id d, id errObj) {
                        (void)d; (void)errObj;
                        id drop_disp = nil;
                        dispatch_queue_t drop_q = nil;
                        pthread_mutex_lock(&g_vdisp_mu);
                        for (int i = 0; i < CUA_MAX_VIRTUAL_DISPLAYS; i++) {
                            if (g_vdisp_slots[i].active && g_vdisp_slots[i].serial == cap_serial) {
                                drop_disp = g_vdisp_slots[i].display_obj;
                                drop_q = g_vdisp_slots[i].queue;
                                g_vdisp_slots[i].active = false;
                                g_vdisp_slots[i].display_id = 0;
                                g_vdisp_slots[i].serial = 0;
                                g_vdisp_slots[i].display_obj = nil;
                                g_vdisp_slots[i].queue = nil;
                                g_vdisp_slots[i].name[0] = '\0';
                                break;
                            }
                        }
                        pthread_mutex_unlock(&g_vdisp_mu);
                        (void)drop_disp;
                        (void)drop_q;
                        drop_disp = nil;
                        drop_q = nil;
                    };
                    ((void (*)(id, SEL, id))objc_msgSend)(desc, g_vdisp_api.sel_set_termination_handler, term_block);
                }

                id raw_disp = [g_vdisp_api.cls_display alloc];
                if (!raw_disp || ![raw_disp respondsToSelector:g_vdisp_api.sel_display_init]) {
                    strlcpy(local_err, "CGVirtualDisplay does not respond to initWithDescriptor:", sizeof(local_err));
                } else {
                    disp = ((id (*)(id, SEL, id))objc_msgSend)(raw_disp, g_vdisp_api.sel_display_init, desc);
                }

                if (!disp && local_err[0] == '\0') {
                    strlcpy(local_err, "CGVirtualDisplay initWithDescriptor: returned nil", sizeof(local_err));
                } else if (disp) {
                    id raw_mode = [g_vdisp_api.cls_mode alloc];
                    id mode = nil;
                    if (raw_mode && [raw_mode respondsToSelector:g_vdisp_api.sel_mode_init]) {
                        mode = ((id (*)(id, SEL, uint32_t, uint32_t, double))objc_msgSend)(
                            raw_mode, g_vdisp_api.sel_mode_init, (uint32_t)eff_w, (uint32_t)eff_h, 60.0
                        );
                    }
                    id settings = [[g_vdisp_api.cls_settings alloc] init];
                    if (!mode || !settings) {
                        strlcpy(local_err, "failed to construct CGVirtualDisplayMode/Settings", sizeof(local_err));
                    } else {
                        if (g_vdisp_api.sel_settings_set_hidpi && [settings respondsToSelector:g_vdisp_api.sel_settings_set_hidpi]) {
                            ((void (*)(id, SEL, uint32_t))objc_msgSend)(settings, g_vdisp_api.sel_settings_set_hidpi, 0u);
                        }
                        if ([settings respondsToSelector:g_vdisp_api.sel_settings_set_modes]) {
                            ((void (*)(id, SEL, id))objc_msgSend)(settings, g_vdisp_api.sel_settings_set_modes, @[mode]);
                        }
                        BOOL applied = NO;
                        if ([disp respondsToSelector:g_vdisp_api.sel_display_apply_settings]) {
                            applied = ((BOOL (*)(id, SEL, id))objc_msgSend)(disp, g_vdisp_api.sel_display_apply_settings, settings);
                        }
                        if (!applied) {
                            strlcpy(local_err, "CGVirtualDisplay applySettings: returned NO", sizeof(local_err));
                        } else if ([disp respondsToSelector:g_vdisp_api.sel_display_id]) {
                            did = ((uint32_t (*)(id, SEL))objc_msgSend)(disp, g_vdisp_api.sel_display_id);
                            if (did == 0) {
                                strlcpy(local_err, "CGVirtualDisplay returned displayID 0", sizeof(local_err));
                            } else {
                                ok_created = true;
                            }
                        } else {
                            strlcpy(local_err, "CGVirtualDisplay missing displayID selector", sizeof(local_err));
                        }
                    }
                }
            }
        } @catch (NSException *ex) {
            snprintf(local_err, sizeof(local_err), "CGVirtualDisplay exception: %s",
                     ex.reason ? ex.reason.UTF8String : (ex.name ? ex.name.UTF8String : "unknown"));
            ok_created = false;
        }
    }

    if (!ok_created) {
        pthread_mutex_lock(&g_vdisp_mu);
        if (g_vdisp_slots[slot_idx].serial == serial) {
            g_vdisp_slots[slot_idx].active = false;
            g_vdisp_slots[slot_idx].serial = 0;
            g_vdisp_slots[slot_idx].display_id = 0;
            g_vdisp_slots[slot_idx].display_obj = nil;
            g_vdisp_slots[slot_idx].queue = nil;
            g_vdisp_slots[slot_idx].name[0] = '\0';
        }
        pthread_mutex_unlock(&g_vdisp_mu);
        disp = nil;
        q = nil;
        copy_lit(err_buf, err_cap, local_err[0] ? local_err : "failed to create virtual display");
        return false;
    }

    // Store strong ref before polling online state so the display stays alive.
    pthread_mutex_lock(&g_vdisp_mu);
    if (g_vdisp_slots[slot_idx].active && g_vdisp_slots[slot_idx].serial == serial) {
        g_vdisp_slots[slot_idx].display_id = did;
        g_vdisp_slots[slot_idx].display_obj = disp;
        g_vdisp_slots[slot_idx].queue = q;
    }
    pthread_mutex_unlock(&g_vdisp_mu);

    // Wait briefly until CoreGraphics registers the new display in CGGetOnlineDisplayList
    // with non-empty bounds so immediate window moves never race WindowServer bring-up.
    CGRect bounds = CGRectZero;
    bool online = false;
    for (int i = 0; i < 200; i++) {
        if (cua_vdisp_display_online((CGDirectDisplayID)did, &bounds) &&
            bounds.size.width > 0.0 && bounds.size.height > 0.0) {
            online = true;
            break;
        }
        usleep(5000);
    }

    if (!online) {
        (void)cua_hal_virtual_display_remove(did, NULL, 0);
        copy_lit(err_buf, err_cap, "virtual display did not come online in CGGetOnlineDisplayList");
        return false;
    }

    if (out_info) {
        out_info->display_id = did;
        out_info->width      = (int32_t)lround(bounds.size.width);
        out_info->height     = (int32_t)lround(bounds.size.height);
        out_info->origin_x   = (float)bounds.origin.x;
        out_info->origin_y   = (float)bounds.origin.y;
        out_info->hi_dpi     = false;
        strlcpy(out_info->name, eff_name, sizeof(out_info->name));
    }
    return true;
}

int32_t cua_hal_virtual_display_list(CuaVirtualDisplayInfo *out, int32_t cap) {
    id stale_objs[CUA_MAX_VIRTUAL_DISPLAYS];
    dispatch_queue_t stale_qs[CUA_MAX_VIRTUAL_DISPLAYS];
    int stale_n = 0;
    int32_t count = 0;

    pthread_mutex_lock(&g_vdisp_mu);
    for (int i = 0; i < CUA_MAX_VIRTUAL_DISPLAYS; i++) {
        CuaVirtualDisplaySlot *s = &g_vdisp_slots[i];
        if (!s->active || s->display_id == 0) continue;
        CGRect bounds = CGRectZero;
        if (!cua_vdisp_display_online((CGDirectDisplayID)s->display_id, &bounds)) {
            stale_objs[stale_n] = s->display_obj;
            stale_qs[stale_n] = s->queue;
            stale_n++;
            s->active = false;
            s->display_id = 0;
            s->serial = 0;
            s->display_obj = nil;
            s->queue = nil;
            s->name[0] = '\0';
            continue;
        }
        if (out && count < cap) {
            CuaVirtualDisplayInfo *dst = &out[count];
            memset(dst, 0, sizeof(*dst));
            dst->display_id = s->display_id;
            dst->width      = (bounds.size.width > 0.0) ? (int32_t)lround(bounds.size.width) : s->width;
            dst->height     = (bounds.size.height > 0.0) ? (int32_t)lround(bounds.size.height) : s->height;
            dst->origin_x   = (float)bounds.origin.x;
            dst->origin_y   = (float)bounds.origin.y;
            dst->hi_dpi     = s->hi_dpi;
            strlcpy(dst->name, s->name, sizeof(dst->name));
        }
        count++;
    }
    pthread_mutex_unlock(&g_vdisp_mu);

    @autoreleasepool {
        for (int i = 0; i < stale_n; i++) {
            stale_objs[i] = nil;
            stale_qs[i] = nil;
        }
    }
    return (out && cap > 0 && count > cap) ? cap : count;
}

bool cua_hal_virtual_display_remove(uint32_t display_id, char *err_buf, int32_t err_cap) {
    if (err_buf && err_cap > 0) err_buf[0] = '\0';
    if (display_id == 0) {
        copy_lit(err_buf, err_cap, "display_id must be non-zero");
        return false;
    }

    id drop_obj = nil;
    dispatch_queue_t drop_q = nil;
    bool found = false;

    pthread_mutex_lock(&g_vdisp_mu);
    for (int i = 0; i < CUA_MAX_VIRTUAL_DISPLAYS; i++) {
        if (g_vdisp_slots[i].active && g_vdisp_slots[i].display_id == display_id) {
            drop_obj = g_vdisp_slots[i].display_obj;
            drop_q = g_vdisp_slots[i].queue;
            g_vdisp_slots[i].active = false;
            g_vdisp_slots[i].display_id = 0;
            g_vdisp_slots[i].serial = 0;
            g_vdisp_slots[i].display_obj = nil;
            g_vdisp_slots[i].queue = nil;
            g_vdisp_slots[i].name[0] = '\0';
            found = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_vdisp_mu);

    if (!found) {
        copy_lit(err_buf, err_cap, "virtual display not found");
        return false;
    }

    // Releasing the CGVirtualDisplay instance tears down the virtual display in WindowServer.
    @autoreleasepool {
        (void)drop_obj;
        (void)drop_q;
        drop_obj = nil;
        drop_q = nil;
    }

    for (int i = 0; i < 120; i++) {
        if (!cua_vdisp_display_online((CGDirectDisplayID)display_id, NULL)) break;
        usleep(5000);
    }
    return true;
}

void cua_hal_virtual_display_remove_all(void) {
    cua_vdisp_cleanup_all();
}

static bool cua_rect_center_in_display(CGRect win_rect, CGRect disp_rect) {
    CGPoint c = CGPointMake(
        win_rect.origin.x + win_rect.size.width * 0.5,
        win_rect.origin.y + win_rect.size.height * 0.5
    );
    return CGRectContainsPoint(disp_rect, c);
}

static bool cua_vdisp_window_bounds_fast(uint32_t window_id, CGRect *out_rect) {
    if (cua_sl_get_window_bounds(window_id, out_rect)) return true;
    return cua_window_bounds(window_id, out_rect);
}

bool cua_hal_move_window_to_display(
    int32_t pid,
    uint32_t window_id,
    uint32_t display_id,
    char *err_buf,
    int32_t err_cap
) {
    if (err_buf && err_cap > 0) err_buf[0] = '\0';
    if (window_id == 0) {
        copy_lit(err_buf, err_cap, "window_id must be non-zero");
        return false;
    }
    if (display_id == 0) {
        copy_lit(err_buf, err_cap, "display_id must be non-zero");
        return false;
    }

    CGRect db = CGRectZero;
    if (!cua_vdisp_display_online((CGDirectDisplayID)display_id, &db) ||
        db.size.width <= 0.0 || db.size.height <= 0.0) {
        copy_lit(err_buf, err_cap, "target display is not online");
        return false;
    }

    CuaWindowInfo wi;
    memset(&wi, 0, sizeof(wi));
    if (!cua_hal_get_window_info(window_id, &wi)) {
        copy_lit(err_buf, err_cap, "target window not found");
        return false;
    }
    int32_t target_pid = (pid > 0) ? pid : wi.pid;
    if (target_pid <= 0) {
        copy_lit(err_buf, err_cap, "could not resolve target window pid");
        return false;
    }

    double target_w = (wi.w > 0.0 && (double)wi.w <= db.size.width) ? (double)wi.w : db.size.width;
    double target_h = (wi.h > 0.0 && (double)wi.h <= db.size.height) ? (double)wi.h : db.size.height;
    double pad_x = fmax(0.0, fmin(24.0, (db.size.width - target_w) * 0.5));
    double pad_y = fmax(0.0, fmin(24.0, (db.size.height - target_h) * 0.5));
    CGPoint target_pt = CGPointMake(floor(db.origin.x + pad_x), floor(db.origin.y + pad_y));
    CGSize target_sz = CGSizeMake(floor(target_w), floor(target_h));
    bool need_resize = (wi.w > 0.0 && (double)wi.w > db.size.width) ||
                       (wi.h > 0.0 && (double)wi.h > db.size.height);

    // 1. Primary path: Accessibility kAXPositionAttribute (+ optional kAXSizeAttribute clamp).
    // Updates AppKit's frame cleanly without activating the app or moving the physical cursor.
    if (AXIsProcessTrusted()) {
        bool ax_set_ok = false;
        @autoreleasepool {
            AXUIElementRef app = AXUIElementCreateApplication(target_pid);
            if (app) {
                AXUIElementRef win = ax_window_for_id(app, target_pid, window_id);
                if (win) {
                    AXUIElementSetMessagingTimeout(win, 0.5f);
                    if (need_resize) {
                        AXValueRef sz_val = AXValueCreate(kAXValueTypeCGSize, &target_sz);
                        if (sz_val) {
                            (void)AXUIElementSetAttributeValue(win, kAXSizeAttribute, sz_val);
                            CFRelease(sz_val);
                        }
                    }
                    AXValueRef pt_val = AXValueCreate(kAXValueTypeCGPoint, &target_pt);
                    if (pt_val) {
                        ax_set_ok = (AXUIElementSetAttributeValue(win, kAXPositionAttribute, pt_val) == kAXErrorSuccess);
                        CFRelease(pt_val);
                    }
                    CFRelease(win);
                }
                CFRelease(app);
            }
        }
        if (ax_set_ok) {
            for (int i = 0; i < 16; i++) {
                CGRect actual = CGRectZero;
                if (cua_vdisp_window_bounds_fast(window_id, &actual) && cua_rect_center_in_display(actual, db)) {
                    return true;
                }
                usleep(2500);
            }
        }
    }

    // 2. Fallback: SkyLight SLSMoveWindow for non-AX / borderless panels.
    if (cua_sl_move_window(window_id, target_pt)) {
        for (int i = 0; i < 16; i++) {
            CGRect actual = CGRectZero;
            if (cua_vdisp_window_bounds_fast(window_id, &actual) && cua_rect_center_in_display(actual, db)) {
                return true;
            }
            usleep(2500);
        }
    }

    copy_lit(err_buf, err_cap, "could not move window onto virtual display (check Accessibility permission)");
    return false;
}
